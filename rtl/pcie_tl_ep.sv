// -----------------------------------------------------------------------------
// pcie_tl_ep: PCIe transaction-layer completer endpoint (1 DW per beat)
//
//  RX parser ─► executor ─┬─► BAR0 memory (4 KB) + MSI doorbell
//                         ├─► Type-0 configuration space
//                         ├─► completion queue + data FIFO ─┐
//                         └─► posted queue (error msgs, MSI)─┴─► TX ordering arbiter ─► TX
//
//  * Requests: MRd32/64, MWr32/64, CfgRd0/CfgWr0, Msg/MsgD (absorbed).
//    IO, CfgRd1/Wr1, MRdLk and AtomicOps get Unsupported Request completions.
//  * Malformed TLP checks (dropped, ERR_FATAL message sent):
//      length/payload mismatch, payload > MPS, Mem request crossing 4 KB,
//      illegal byte enables, Cfg/IO with Length != 1 / LastBE / TC / Attr,
//      undefined Fmt/Type.
//  * UR (ERR_NONFATAL for posted): memory access with Memory Space disabled
//    or outside BAR0; poisoned (EP) writes are discarded (ERR_NONFATAL);
//    a poisoned CfgWr gets a UR completion.
//  * Completions are split at the 64-byte Read Completion Boundary with the
//    Byte Count / Lower Address rules of 2.3.1.1. Read data is captured when the
//    request executes, so later writes cannot leak into an older read.
//  * TX ordering (Table 2-40): a completion must not pass an earlier posted
//    TLP unless it carries Relaxed Ordering; posted TLPs may pass completions.
//    Posted TLPs wait for posted credit (p_credit).
// -----------------------------------------------------------------------------
module pcie_tl_ep
  import pcie_pkg::*;
#(
  parameter int MPS_DW   = 32,   // Max Payload Size 128 B
  parameter int CDATA_DW = 64,   // completion data FIFO (DW)
  parameter int CQ_DEPTH = 8,
  parameter int PQ_DEPTH = 4
) (
  input  logic        clk,
  input  logic        rst_n,
  // receive (from link)
  input  logic        rx_valid,
  output logic        rx_ready,
  input  logic        rx_sop,
  input  logic        rx_eop,
  input  logic [31:0] rx_data,
  // transmit (to link)
  output logic        tx_valid,
  input  logic        tx_ready,
  output logic        tx_sop,
  output logic        tx_eop,
  output logic [31:0] tx_data,
  input  logic        p_credit,      // link partner has posted credit
  // status
  output logic [15:0] cnt_malformed,
  output logic [15:0] cnt_ur,
  output logic [15:0] cnt_poisoned,
  output logic [15:0] cnt_unexp_cpl,
  output logic [15:0] cnt_msg,
  output logic        cfg_mse,
  output logic        cfg_bme,
  output logic [15:0] completer_id
);

  localparam int MEM_DW = 1024;

  // ===================================================================== RX
  typedef enum logic [1:0] {R_TLP, R_DROP, R_EXEC} rx_st_e;
  rx_st_e        rst;
  logic [31:0]   hdr [4];
  logic [31:0]   pbuf[MPS_DW];
  logic [11:0]   beat;
  logic [11:0]   exp_total_q;
  logic [2:0]    hdr_dws_q;
  logic          malf_len;
  logic          exec_done;

  // header size / expected beats, from DW0 on the first beat
  function automatic logic [11:0] tlp_beats(logic [31:0] dw0);
    logic [10:0] len;
    len = (dw0[9:0] == 0) ? 11'd1024 : {1'b0, dw0[9:0]};
    return (dw0[29] ? 12'd4 : 12'd3) + (dw0[30] ? {1'b0, len} : 12'd0) + {11'd0, dw0[15]};
  endfunction

  logic [11:0] cur_exp;
  logic [2:0]  cur_hdw;
  assign cur_exp = (beat == 0) ? tlp_beats(rx_data) : exp_total_q;
  assign cur_hdw = (beat == 0) ? (rx_data[29] ? 3'd4 : 3'd3) : hdr_dws_q;
  assign rx_ready = (rst != R_EXEC);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rst <= R_TLP; beat <= '0; malf_len <= 1'b0; exp_total_q <= '0; hdr_dws_q <= '0;
      for (int i = 0; i < 4; i++) hdr[i] <= '0;
    end else begin
      case (rst)
        R_TLP: if (rx_valid) begin
          if (beat == 0) begin
            exp_total_q <= cur_exp;
            hdr_dws_q   <= cur_hdw;
            malf_len    <= 1'b0;
          end
          if (beat < 4) hdr[beat[1:0]] <= rx_data;
          if (beat >= {9'd0, cur_hdw} && (beat - {9'd0, cur_hdw}) < MPS_DW)
            pbuf[beat - {9'd0, cur_hdw}] <= rx_data;
          beat <= beat + 1'b1;
          if (rx_eop) begin
            malf_len <= (beat + 1'b1 != cur_exp);
            rst      <= R_EXEC;
          end else if (beat + 1'b1 == cur_exp) begin
            malf_len <= 1'b1;          // too long: swallow the rest
            rst      <= R_DROP;
          end
        end
        R_DROP: if (rx_valid && rx_eop) rst <= R_EXEC;
        R_EXEC: if (exec_done) begin
          rst  <= R_TLP;
          beat <= '0;
        end
        default: rst <= R_TLP;
      endcase
    end
  end

  // ================================================================ decode
  logic [2:0]  fmt;   logic [4:0] typ;  logic [2:0] tc;
  logic        td, ep;  logic [1:0] attr;
  logic [10:0] len_dw;
  logic [15:0] req_id;  logic [7:0] tag;  logic [3:0] fbe, lbe;
  logic [63:0] addr;
  logic [9:0]  addr_dw;            // DW index inside the 4 KB BAR
  tlp_kind_e   kind;
  logic        bar_hit, malformed, ur;

  assign fmt    = hdr[0][31:29];
  assign typ    = hdr[0][28:24];
  assign tc     = hdr[0][22:20];
  assign td     = hdr[0][15];
  assign ep     = hdr[0][14];
  assign attr   = hdr[0][13:12];
  assign len_dw = (hdr[0][9:0] == 0) ? 11'd1024 : {1'b0, hdr[0][9:0]};
  assign req_id = hdr[1][31:16];
  assign tag    = hdr[1][15:8];
  assign lbe    = hdr[1][7:4];
  assign fbe    = hdr[1][3:0];
  assign addr   = fmt[0] ? {hdr[2], hdr[3][31:2], 2'b00} : {32'd0, hdr[2][31:2], 2'b00};
  assign addr_dw = addr[11:2];
  assign kind   = decode_kind(fmt, typ);

  logic [31:0] bar0;
  logic [15:0] command;
  assign cfg_mse = command[1];
  assign cfg_bme = command[2];
  assign bar_hit = cfg_mse && addr[63:32] == 0 && addr[31:12] == bar0[31:12];

  logic is_mem, is_cfgio, bad_be, cross4k, too_big;
  assign is_mem   = kind inside {K_MRD, K_MWR, K_MRDLK};
  assign is_cfgio = kind inside {K_CFGRD0, K_CFGWR0, K_CFG1, K_IO};
  assign bad_be   = (len_dw == 1) ? (lbe != 0) : (fbe == 0 || lbe == 0);
  assign cross4k  = ({2'b0, addr_dw} + {1'b0, len_dw}) > 12'd1024;
  assign too_big  = fmt[1] && len_dw > MPS_DW;

  always_comb begin
    malformed = malf_len || kind == K_BAD || too_big ||
                (is_mem && (cross4k || bad_be)) ||
                (is_cfgio && (hdr[0][9:0] != 10'd1 || lbe != 0 || tc != 0 || attr != 0));
    ur = 1'b0;
    case (kind)
      K_MRD, K_MWR:                  ur = !bar_hit;
      K_CFG1, K_IO, K_MRDLK, K_ATOMIC: ur = 1'b1;
      default:                       ur = 1'b0;
    endcase
  end

  // ================================================================ storage
  logic [31:0] mem [MEM_DW];

  // ====================================================== queues + data FIFO
  typedef struct packed {
    logic        has_data;
    logic [2:0]  status;
    logic [15:0] req_id;
    logic [7:0]  tag;
    logic [2:0]  tc;
    logic [1:0]  attr;
    logic [10:0] len_dw;
    logic [12:0] bytes;      // byte count (4096 encodes as 0 on the wire)
    logic [6:0]  lower_addr;
    logic [15:0] cid;        // completer ID when the completion was created
    logic [15:0] seq;
  } cpl_desc_t;

  typedef struct packed {
    logic        is_msi;     // 1: MSI MWr32, 0: error message
    logic [7:0]  code;
    logic [31:0] maddr;
    logic [31:0] mdata;
    logic [15:0] cid;
    logic [15:0] seq;
  } p_desc_t;

  cpl_desc_t cq [CQ_DEPTH];
  p_desc_t   pq [PQ_DEPTH];
  logic [31:0] cdata [CDATA_DW];
  logic [$clog2(CQ_DEPTH):0]   cq_cnt;
  logic [$clog2(CQ_DEPTH)-1:0] cq_wp, cq_rp;
  logic [$clog2(PQ_DEPTH):0]   pq_cnt;
  logic [$clog2(PQ_DEPTH)-1:0] pq_wp, pq_rp;
  logic [$clog2(CDATA_DW):0]   cd_cnt;
  logic [$clog2(CDATA_DW)-1:0] cd_wp, cd_rp;
  logic [15:0] seq_ctr;

  logic        cq_push, pq_push, cd_push, cq_pop, pq_pop, cd_pop;
  cpl_desc_t   cq_in;
  p_desc_t     pq_in;
  logic [31:0] cd_in;

  // ============================================================== executor
  typedef enum logic [3:0] {
    X_IDLE, X_DECIDE, X_MWR, X_MSI, X_CPL_WAIT, X_CPL_COPY, X_CPL_PUSH, X_FINISH
  } x_st_e;
  x_st_e xst;

  logic [10:0] xi;                  // loop index
  logic [9:0]  cur_dw;              // MRd: current DW address
  logic [10:0] rem_dw;              // MRd: DWs still to complete
  logic [12:0] rem_bytes;
  logic [4:0]  chunk_dw;            // DWs in the current completion (<= 16)
  logic        first_chunk;
  logic        pend_p, pend_c, pend_cdata;
  p_desc_t     pend_p_d;
  cpl_desc_t   pend_c_d;
  logic [31:0] pend_cdata_v;
  logic        doorbell;

  function automatic logic [31:0] be_merge(logic [31:0] old, logic [31:0] nw, logic [3:0] be);
    for (int b = 0; b < 4; b++) if (be[b]) old[b*8 +: 8] = nw[b*8 +: 8];
    return old;
  endfunction

  function automatic logic [31:0] cfg_read(logic [5:0] r);
    case (r)
      6'd0:    return {DEVICE_ID, VENDOR_ID};
      6'd1:    return {16'h0000, command};
      6'd2:    return CLASS_REV;
      6'd4:    return {bar0[31:12], 12'h000};    // 32-bit, non-prefetchable memory BAR
      6'd11:   return {DEVICE_ID, VENDOR_ID};    // subsystem IDs
      default: return 32'h0;
    endcase
  endfunction

  // DWs from addr to the next RCB boundary
  function automatic logic [4:0] to_rcb(logic [9:0] dw);
    return 5'd16 - {1'b0, dw[3:0]};
  endfunction

  logic [4:0] next_chunk;
  assign next_chunk = ({6'd0, to_rcb(cur_dw)} < rem_dw) ? to_rcb(cur_dw) : rem_dw[4:0];

  assign exec_done = (xst == X_FINISH) && !pend_p && !pend_c;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      xst <= X_IDLE; xi <= '0; cur_dw <= '0; rem_dw <= '0; rem_bytes <= '0; chunk_dw <= '0;
      first_chunk <= 1'b0; doorbell <= 1'b0;
      pend_p <= 1'b0; pend_c <= 1'b0; pend_cdata <= 1'b0;
      pend_p_d <= '0; pend_c_d <= '0; pend_cdata_v <= '0;
      cnt_malformed <= '0; cnt_ur <= '0; cnt_poisoned <= '0; cnt_unexp_cpl <= '0; cnt_msg <= '0;
      bar0 <= '0; command <= '0; completer_id <= '0;
      for (int i = 0; i < MEM_DW; i++) mem[i] <= '0;
    end else begin
      // pending pushes are drained by the queue logic below
      if (pq_push) pend_p <= 1'b0;
      if (cq_push) begin pend_c <= 1'b0; pend_cdata <= 1'b0; end

      case (xst)
        X_IDLE: if (rst == R_EXEC) xst <= X_DECIDE;

        X_DECIDE: begin
          xst <= X_FINISH;
          if (malformed) begin
            cnt_malformed <= cnt_malformed + 1'b1;
            pend_p   <= 1'b1;
            pend_p_d <= '{is_msi: 1'b0, code: MSG_ERR_FATAL, maddr: '0, mdata: '0, cid: '0, seq: '0};
          end else begin
            case (kind)
              K_MWR: begin
                if (ep) begin
                  cnt_poisoned <= cnt_poisoned + 1'b1;
                  pend_p   <= 1'b1;
                  pend_p_d <= '{is_msi: 1'b0, code: MSG_ERR_NONFATAL, maddr: '0, mdata: '0, cid: '0, seq: '0};
                end else if (ur) begin
                  cnt_ur   <= cnt_ur + 1'b1;
                  pend_p   <= 1'b1;
                  pend_p_d <= '{is_msi: 1'b0, code: MSG_ERR_NONFATAL, maddr: '0, mdata: '0, cid: '0, seq: '0};
                end else begin
                  xi       <= '0;
                  doorbell <= ({1'b0, addr_dw} + len_dw - 1'b1) == 11'(REG_DOORBELL >> 2) &&
                              ((len_dw == 1) ? (fbe != 0) : (lbe != 0));
                  xst      <= X_MWR;
                end
              end
              K_MRD: begin
                if (ur) begin
                  cnt_ur   <= cnt_ur + 1'b1;
                  pend_c   <= 1'b1;
                  pend_c_d <= '{has_data: 1'b0, status: CPL_UR, req_id: req_id, tag: tag, tc: tc,
                                attr: attr, len_dw: '0,
                                bytes: 13'(req_bytes(len_dw, fbe, lbe)),
                                lower_addr: {addr[6:2], first_byte(fbe)}, cid: '0, seq: '0};
                end else begin
                  cur_dw      <= addr_dw;
                  rem_dw      <= len_dw;
                  rem_bytes   <= 13'(req_bytes(len_dw, fbe, lbe));
                  first_chunk <= 1'b1;
                  xst         <= X_CPL_WAIT;
                end
              end
              K_CFGRD0: begin
                pend_c       <= 1'b1;
                pend_cdata   <= 1'b1;
                pend_cdata_v <= (hdr[2][11:8] == 0) ? cfg_read(hdr[2][7:2]) : 32'h0;
                pend_c_d     <= '{has_data: 1'b1, status: CPL_SC, req_id: req_id, tag: tag, tc: tc,
                                  attr: attr, len_dw: 11'd1, bytes: 13'd4, lower_addr: '0, cid: '0, seq: '0};
              end
              K_CFGWR0: begin
                completer_id <= hdr[2][31:16];
                if (ep) begin
                  cnt_poisoned <= cnt_poisoned + 1'b1;
                  pend_p   <= 1'b1;
                  pend_p_d <= '{is_msi: 1'b0, code: MSG_ERR_NONFATAL, maddr: '0, mdata: '0, cid: '0, seq: '0};
                end else if (hdr[2][11:8] == 0) begin
                  case (hdr[2][7:2])
                    6'd1: command <= be_merge({16'h0, command}, pbuf[0], fbe)[15:0] & 16'h0106;
                    6'd4: bar0    <= be_merge(bar0, pbuf[0], fbe) & 32'hFFFF_F000;
                    default: ;
                  endcase
                end
                pend_c   <= 1'b1;
                pend_c_d <= '{has_data: 1'b0, status: ep ? CPL_UR : CPL_SC, req_id: req_id, tag: tag,
                              tc: tc, attr: attr, len_dw: '0, bytes: 13'd4, lower_addr: '0, cid: '0, seq: '0};
              end
              K_CFG1, K_IO, K_MRDLK, K_ATOMIC: begin
                cnt_ur   <= cnt_ur + 1'b1;
                pend_c   <= 1'b1;
                pend_c_d <= '{has_data: 1'b0, status: CPL_UR, req_id: req_id, tag: tag, tc: tc,
                              attr: attr, len_dw: '0, bytes: 13'd4, lower_addr: '0, cid: '0, seq: '0};
              end
              K_CPL: cnt_unexp_cpl <= cnt_unexp_cpl + 1'b1;
              K_MSG: cnt_msg       <= cnt_msg + 1'b1;
              default: ;
            endcase
          end
        end

        // ---- memory write, one DW per cycle, byte-enable merge
        X_MWR: begin
          mem[addr_dw + xi[9:0]] <= be_merge(mem[addr_dw + xi[9:0]], pbuf[xi[4:0]],
                                             (xi == 0) ? fbe : (xi == len_dw - 1) ? lbe : 4'hF);
          xi <= xi + 1'b1;
          if (xi == len_dw - 1) xst <= doorbell ? X_MSI : X_FINISH;
        end

        X_MSI: begin
          if (cfg_bme) begin
            pend_p   <= 1'b1;
            pend_p_d <= '{is_msi: 1'b1, code: '0, maddr: mem[REG_MSI_ADDR >> 2],
                          mdata: mem[REG_MSI_DATA >> 2], cid: '0, seq: '0};
          end
          xst <= X_FINISH;
        end

        // ---- memory read: one completion per RCB-bounded chunk
        X_CPL_WAIT: begin
          chunk_dw <= next_chunk;
          xi       <= '0;
          if ((CDATA_DW - cd_cnt) >= next_chunk && !pend_c) xst <= X_CPL_COPY;
        end
        X_CPL_COPY: begin
          xi <= xi + 1'b1;
          if (xi == {6'd0, chunk_dw} - 1) xst <= X_CPL_PUSH;
        end
        X_CPL_PUSH: begin
          logic [12:0] this_bytes;
          this_bytes = (rem_dw == {6'd0, chunk_dw}) ? rem_bytes
                     : ({6'd0, chunk_dw, 2'b00} - (first_chunk ? {11'd0, first_byte(fbe)} : 13'd0));
          pend_c   <= 1'b1;
          pend_c_d <= '{has_data: 1'b1, status: CPL_SC, req_id: req_id, tag: tag, tc: tc, attr: attr,
                        len_dw: {6'd0, chunk_dw}, bytes: rem_bytes,
                        lower_addr: first_chunk ? {cur_dw[4:0], first_byte(fbe)} : {cur_dw[4:0], 2'b00},
                        cid: '0, seq: '0};
          rem_bytes   <= rem_bytes - this_bytes;
          rem_dw      <= rem_dw - {6'd0, chunk_dw};
          cur_dw      <= cur_dw + {5'd0, chunk_dw};
          first_chunk <= 1'b0;
          xst         <= (rem_dw == {6'd0, chunk_dw}) ? X_FINISH : X_CPL_WAIT;
        end

        X_FINISH: if (!pend_p && !pend_c) xst <= X_IDLE;
        default: xst <= X_IDLE;
      endcase
    end
  end

  // posted first, then completion, so a TLP that needs both (poisoned CfgWr)
  // orders its error message ahead of its completion
  assign pq_push = pend_p && pq_cnt < PQ_DEPTH;
  assign cq_push = pend_c && !pend_p && cq_cnt < CQ_DEPTH && (!pend_cdata || cd_cnt < CDATA_DW);
  always_comb begin
    pq_in     = pend_p_d;
    pq_in.seq = seq_ctr;
    pq_in.cid = completer_id;
    cq_in     = pend_c_d;
    cq_in.seq = seq_ctr;
    cq_in.cid = completer_id;
  end
  assign cd_push = (xst == X_CPL_COPY) || (cq_push && pend_cdata);
  assign cd_in   = (xst == X_CPL_COPY) ? mem[cur_dw + {5'd0, xi[4:0]}] : pend_cdata_v;

  // ============================================================ TX engine
  typedef enum logic [1:0] {T_IDLE, T_SEND} tx_st_e;
  tx_st_e      tst;
  logic [31:0] th [4];
  logic [2:0]  th_n;            // header DWs
  logic [10:0] t_len;           // data DWs
  logic        t_fifo;          // data comes from the completion FIFO
  logic [31:0] t_msi_data;
  logic [11:0] t_idx;
  logic        sel_p, sel_c;

  function automatic logic older(logic [15:0] a, logic [15:0] b);
    return $signed(a - b) < 0;
  endfunction

  assign sel_p = (tst == T_IDLE) && pq_cnt != 0 && p_credit;
  assign sel_c = (tst == T_IDLE) && !sel_p && cq_cnt != 0 &&
                 (pq_cnt == 0 || older(cq[cq_rp].seq, pq[pq_rp].seq) || cq[cq_rp].attr[1]);
  assign pq_pop = sel_p;
  assign cq_pop = sel_c;

  logic        tx_adv;
  logic [31:0] t_dw;
  assign tx_adv = (tst == T_SEND) && (!tx_valid || tx_ready);
  assign t_dw   = (t_idx < {9'd0, th_n}) ? th[t_idx[1:0]] : (t_fifo ? cdata[cd_rp] : t_msi_data);
  assign cd_pop = tx_adv && t_fifo && t_idx >= {9'd0, th_n};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tst <= T_IDLE; tx_valid <= 1'b0; tx_sop <= 1'b0; tx_eop <= 1'b0; tx_data <= '0;
      t_idx <= '0; th_n <= '0; t_len <= '0; t_fifo <= 1'b0; t_msi_data <= '0;
      for (int i = 0; i < 4; i++) th[i] <= '0;
    end else begin
      if (tx_valid && tx_ready && tst != T_SEND) tx_valid <= 1'b0;
      if (sel_p) begin
        p_desc_t p;
        p = pq[pq_rp];
        tst <= T_SEND; t_idx <= '0; t_fifo <= 1'b0;
        if (p.is_msi) begin   // MWr32, 1 DW, FBE=1111
          th[0] <= {FMT_3DW_D, TYP_MEM, 1'b0, 3'd0, 4'd0, 1'b0, 1'b0, 2'b00, 2'b00, 10'd1};
          th[1] <= {p.cid, 8'h00, 4'h0, 4'hF};
          th[2] <= {p.maddr[31:2], 2'b00};
          th_n  <= 3'd3; t_len <= 11'd1; t_msi_data <= p.mdata;
        end else begin        // Msg, routed to RC, no data
          th[0] <= {FMT_4DW_ND, TYP_MSG_RC, 1'b0, 3'd0, 4'd0, 1'b0, 1'b0, 2'b00, 2'b00, 10'd0};
          th[1] <= {p.cid, 8'h00, p.code};
          th[2] <= '0; th[3] <= '0;
          th_n  <= 3'd4; t_len <= '0;
        end
      end else if (sel_c) begin
        cpl_desc_t c;
        c = cq[cq_rp];
        tst <= T_SEND; t_idx <= '0; t_fifo <= c.has_data;
        th[0] <= {c.has_data ? FMT_3DW_D : FMT_3DW_ND, TYP_CPL, 1'b0, c.tc, 4'd0, 1'b0, 1'b0, c.attr,
                  2'b00, c.has_data ? c.len_dw[9:0] : 10'd0};
        th[1] <= {c.cid, c.status, 1'b0, c.bytes[11:0]};
        th[2] <= {c.req_id, c.tag, 1'b0, c.lower_addr};
        th_n  <= 3'd3; t_len <= c.has_data ? c.len_dw : 11'd0;
      end
      if (tx_adv) begin
        tx_valid <= 1'b1;
        tx_data  <= t_dw;
        tx_sop   <= (t_idx == 0);
        tx_eop   <= (t_idx == {9'd0, th_n} + {1'b0, t_len} - 1);
        t_idx    <= t_idx + 1'b1;
        if (t_idx == {9'd0, th_n} + {1'b0, t_len} - 1) tst <= T_IDLE;
      end
    end
  end

  // ============================================================ queue state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cq_cnt <= '0; cq_wp <= '0; cq_rp <= '0;
      pq_cnt <= '0; pq_wp <= '0; pq_rp <= '0;
      cd_cnt <= '0; cd_wp <= '0; cd_rp <= '0;
      seq_ctr <= '0;
    end else begin
      if (cq_push) begin cq[cq_wp] <= cq_in; cq_wp <= cq_wp + 1'b1; end
      if (cq_pop)  cq_rp <= cq_rp + 1'b1;
      cq_cnt <= cq_cnt + cq_push - cq_pop;
      if (pq_push) begin pq[pq_wp] <= pq_in; pq_wp <= pq_wp + 1'b1; end
      if (pq_pop)  pq_rp <= pq_rp + 1'b1;
      pq_cnt <= pq_cnt + pq_push - pq_pop;
      if (cd_push) begin cdata[cd_wp] <= cd_in; cd_wp <= cd_wp + 1'b1; end
      if (cd_pop)  cd_rp <= cd_rp + 1'b1;
      cd_cnt <= cd_cnt + cd_push - cd_pop;
      if (pq_push || cq_push) seq_ctr <= seq_ctr + 1'b1;
    end
  end

`ifndef SYNTHESIS
  // structural invariants (simulation)
  always @(posedge clk) if (rst_n) begin
    a_cq_bound: assert (cq_cnt <= CQ_DEPTH);
    a_pq_bound: assert (pq_cnt <= PQ_DEPTH);
    a_cd_bound: assert (cd_cnt <= CDATA_DW);
    a_no_dual_push: assert (!(pq_push && cq_push));
    a_cd_underflow: assert (!(cd_pop && cd_cnt == 0));
  end
`endif

endmodule
