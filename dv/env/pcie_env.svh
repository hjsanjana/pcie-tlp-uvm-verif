// -----------------------------------------------------------------------------
// PCIe TL verification environment
//
//   pcie_rx_agent  : sequencer + driver (DW stream, random idle beats) + monitor
//   pcie_tx_agent  : sink (random tx_ready, posted-credit throttling) + monitor
//   pcie_model     : independent reference model of the endpoint (parses raw
//                    DWs, applies the spec rules, predicts every outbound TLP)
//   pcie_scoreboard: exact DW compare per traffic class + ordering checker
//   pcie_coverage  : request kinds/lengths/outcomes, malformed reasons,
//                    completion splitting, ordering events
// -----------------------------------------------------------------------------

typedef enum int {
  C_NONE, C_LEN_SHORT, C_LEN_LONG, C_OVER_MPS, C_CROSS_4K, C_BAD_BE, C_BAD_TYPE, C_CFG_LEN
} corrupt_e;

class pcie_cfg extends uvm_object;
  `uvm_object_utils(pcie_cfg)
  int unsigned n_tlps       = 400;
  int unsigned rx_idle_pct  = 15;   // idle beats inside/between TLPs
  int unsigned tx_ready_pct = 80;   // sink readiness
  int unsigned credit_pct   = 90;   // posted credit availability
  bit          credit_hold  = 0;    // test forces p_credit low while set
  bit [31:0]   bar_base     = 32'hF000_0000;
  bit [15:0]   bdf          = 16'h0300;     // bus 3, dev 0, fn 0
  function new(string name = "pcie_cfg"); super.new(name); endfunction
  function void apply_plusargs();
    void'($value$plusargs("n_tlps=%d", n_tlps));
    void'($value$plusargs("rx_idle=%d", rx_idle_pct));
    void'($value$plusargs("tx_ready=%d", tx_ready_pct));
    void'($value$plusargs("credit=%d", credit_pct));
  endfunction
endclass

// -----------------------------------------------------------------------------
// TLP item: request fields + optional corruption, packed to wire DWs
// -----------------------------------------------------------------------------
class pcie_tlp extends uvm_sequence_item;
  `uvm_object_utils(pcie_tlp)
  bit [2:0]  fmt;
  bit [4:0]  typ;
  bit [2:0]  tc;
  bit [1:0]  attr;           // [1] relaxed ordering, [0] no snoop
  bit        td, ep;
  int        len = 1;        // DWs, 1..1024
  bit [3:0]  fbe = 4'hF, lbe;
  bit [63:0] addr;
  bit [15:0] req_id = 16'h0008;
  bit [7:0]  tag;
  bit [15:0] cfg_bdf;        // Cfg: target bus/dev/fn
  bit [5:0]  cfg_reg;
  bit [7:0]  msg_code;
  bit [31:0] data[$];
  corrupt_e  corrupt = C_NONE;
  bit [31:0] dws[$];         // wire image (set by pack() or by a monitor)

  function new(string name = "pcie_tlp"); super.new(name); endfunction

  function void pack();
    bit [9:0] lenf = (len == 1024) ? 10'd0 : len[9:0];
    bit       is4  = fmt[0];
    dws.delete();
    if (corrupt == C_BAD_TYPE) begin fmt = 3'b010; typ = 5'b11011; end   // undefined type
    if (corrupt == C_CFG_LEN)  lenf = 10'd2;
    dws.push_back({fmt, typ, 1'b0, tc, 4'b0, td, ep, attr, 2'b00, lenf});
    if (typ[4:3] == 2'b10) begin                // message
      dws.push_back({req_id, tag, msg_code});
      dws.push_back(32'h0); dws.push_back(32'h0);
    end else if (typ == pcie_pkg::TYP_CPL) begin  // (unexpected) completion
      dws.push_back({16'h0100, 3'b000, 1'b0, 12'(len * 4)});
      dws.push_back({req_id, tag, 8'h00});
    end else begin
      dws.push_back({req_id, tag, lbe, fbe});
      if (typ inside {pcie_pkg::TYP_CFG0, pcie_pkg::TYP_CFG1})
        dws.push_back({cfg_bdf, 4'b0, 4'b0, cfg_reg, 2'b00});
      else if (is4) begin
        dws.push_back(addr[63:32]); dws.push_back({addr[31:2], 2'b00});
      end else
        dws.push_back({addr[31:2], 2'b00});
    end
    if (fmt[1]) foreach (data[i]) dws.push_back(data[i]);
    if (td) dws.push_back(32'hEC0C_0000 ^ dws.size());   // ECRC placeholder (not checked)
    case (corrupt)
      C_LEN_SHORT: void'(dws.pop_back());
      C_LEN_LONG:  dws.push_back(32'hDEAD_BEEF);
      default: ;
    endcase
  endfunction

  function string convert2string();
    return $sformatf("fmt=%03b typ=%05b len=%0d addr=%h fbe=%h lbe=%h tag=%0d ro=%0b ep=%0b td=%0b %s (%0d DW)",
                     fmt, typ, len, addr, fbe, lbe, tag, attr[1], ep, td, corrupt.name(), dws.size());
  endfunction
endclass

// -----------------------------------------------------------------------------
// RX agent
// -----------------------------------------------------------------------------
typedef uvm_sequencer #(pcie_tlp) pcie_rx_sequencer;

class pcie_rx_driver extends uvm_driver #(pcie_tlp);
  `uvm_component_utils(pcie_rx_driver)
  virtual pcie_if vif;
  pcie_cfg cfg;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  task run_phase(uvm_phase phase);
    vif.drv.rx_valid <= 0; vif.drv.rx_sop <= 0; vif.drv.rx_eop <= 0;
    @(vif.drv iff vif.drv.rst_n);
    forever begin
      pcie_tlp t;
      seq_item_port.get_next_item(t);
      if (t.dws.size() == 0) t.pack();
      foreach (t.dws[i]) begin
        while ($urandom_range(99) < cfg.rx_idle_pct) begin
          vif.drv.rx_valid <= 0;
          @(vif.drv);
        end
        vif.drv.rx_valid <= 1;
        vif.drv.rx_sop   <= (i == 0);
        vif.drv.rx_eop   <= (i == t.dws.size() - 1);
        vif.drv.rx_data  <= t.dws[i];
        @(vif.drv iff vif.drv.rx_ready);
      end
      vif.drv.rx_valid <= 0;
      seq_item_port.item_done();
    end
  endtask
endclass

class pcie_monitor extends uvm_monitor;
  `uvm_component_utils(pcie_monitor)
  virtual pcie_if vif;
  bit is_tx;
  uvm_analysis_port #(pcie_tlp) ap;
  int unsigned n_tlps;
  function new(string name, uvm_component parent); super.new(name, parent); ap = new("ap", this); endfunction

  task run_phase(uvm_phase phase);
    pcie_tlp t;
    forever begin
      @(vif.mon);
      if (!vif.mon.rst_n) continue;
      if (is_tx ? (vif.mon.tx_valid && vif.mon.tx_ready) : (vif.mon.rx_valid && vif.mon.rx_ready)) begin
        bit sop = is_tx ? vif.mon.tx_sop : vif.mon.rx_sop;
        bit eop = is_tx ? vif.mon.tx_eop : vif.mon.rx_eop;
        if (sop) t = pcie_tlp::type_id::create(is_tx ? "tx_tlp" : "rx_tlp");
        t.dws.push_back(is_tx ? vif.mon.tx_data : vif.mon.rx_data);
        if (eop) begin ap.write(t); n_tlps++; end
      end
    end
  endtask
endclass

class pcie_rx_agent extends uvm_agent;
  `uvm_component_utils(pcie_rx_agent)
  pcie_rx_sequencer sqr;
  pcie_rx_driver    drv;
  pcie_monitor      mon;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void build_phase(uvm_phase phase);
    sqr = pcie_rx_sequencer::type_id::create("sqr", this);
    drv = pcie_rx_driver::type_id::create("drv", this);
    mon = pcie_monitor::type_id::create("mon", this);
  endfunction
  function void connect_phase(uvm_phase phase);
    drv.seq_item_port.connect(sqr.seq_item_export);
  endfunction
endclass

// -----------------------------------------------------------------------------
// TX agent: sink (backpressure + posted credit) and monitor
// -----------------------------------------------------------------------------
class pcie_tx_sink extends uvm_component;
  `uvm_component_utils(pcie_tx_sink)
  virtual pcie_if vif;
  pcie_cfg cfg;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task run_phase(uvm_phase phase);
    bit credit = 1;
    vif.sink.tx_ready <= 0; vif.sink.p_credit <= 0;
    forever begin
      @(vif.sink);
      vif.sink.tx_ready <= ($urandom_range(99) < cfg.tx_ready_pct);
      // posted credit changes in bursts (credit updates are not per-cycle)
      if ($urandom_range(15) == 0) credit = ($urandom_range(99) < cfg.credit_pct);
      vif.sink.p_credit <= credit && !cfg.credit_hold;
    end
  endtask
endclass

class pcie_tx_agent extends uvm_agent;
  `uvm_component_utils(pcie_tx_agent)
  pcie_tx_sink sink;
  pcie_monitor mon;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void build_phase(uvm_phase phase);
    sink = pcie_tx_sink::type_id::create("sink", this);
    mon  = pcie_monitor::type_id::create("mon", this);
    mon.is_tx = 1;
  endfunction
endclass

// -----------------------------------------------------------------------------
// Reference model
// -----------------------------------------------------------------------------
typedef struct {
  bit [31:0] dws[$];
  int        seq;
  bit        ro;
  bit        older_p;   // a posted TLP was already queued when this was created
} exp_tlp_t;

typedef enum int {
  O_OK, O_MALFORMED, O_UR, O_POISONED, O_UNEXP_CPL, O_MSG
} outcome_e;

class pcie_model extends uvm_object;
  `uvm_object_utils(pcie_model)
  bit [31:0] mem[1024];
  bit [15:0] command;
  bit [31:0] bar0;
  bit [15:0] cid;
  int        seq;
  exp_tlp_t  exp_p[$], exp_c[$];
  int unsigned n_malformed, n_ur, n_poisoned, n_unexp_cpl, n_msg;
  // facts about the last processed TLP, for coverage
  string     last_kind, last_malf_reason;
  outcome_e  last_outcome;
  int        last_len, last_splits, last_fbe_off;
  bit        last_ro, last_is64;

  function new(string name = "pcie_model"); super.new(name); endfunction

  function void add_p(bit [31:0] d[$]);
    exp_tlp_t e; e.dws = d; e.seq = seq++; e.ro = 0; e.older_p = 0; exp_p.push_back(e);
  endfunction
  function void add_c(bit [31:0] d[$], bit ro);
    exp_tlp_t e; e.dws = d; e.seq = seq++; e.ro = ro; e.older_p = exp_p.size() > 0; exp_c.push_back(e);
  endfunction

  function void err_msg(bit [7:0] code);
    bit [31:0] d[$];
    d.push_back({3'b001, 5'b10000, 24'h0});
    d.push_back({cid, 8'h00, code});
    d.push_back(0); d.push_back(0);
    add_p(d);
  endfunction

  function void cpl(bit [2:0] st, bit [15:0] rid, bit [7:0] tag, bit [2:0] tc, bit [1:0] attr,
                    int bytes, bit [6:0] la, bit [31:0] data[$]);
    bit [31:0] d[$];
    int n = data.size();
    d.push_back({(n ? 3'b010 : 3'b000), 5'b01010, 1'b0, tc, 4'b0, 1'b0, 1'b0, attr, 2'b00, 10'(n)});
    d.push_back({cid, st, 1'b0, 12'(bytes)});
    d.push_back({rid, tag, 1'b0, la});
    foreach (data[i]) d.push_back(data[i]);
    add_c(d, attr[1]);
  endfunction

  static function int lead0(bit [3:0] be);
    for (int i = 0; i < 4; i++) if (be[i]) return i;
    return 0;
  endfunction
  static function int trail0(bit [3:0] be);
    for (int i = 3; i >= 0; i--) if (be[i]) return 3 - i;
    return 0;
  endfunction

  function bit [31:0] cfg_rd(int r);
    case (r)
      0, 11: return {pcie_pkg::DEVICE_ID, pcie_pkg::VENDOR_ID};
      1:     return {16'h0, command};
      2:     return pcie_pkg::CLASS_REV;
      4:     return {bar0[31:12], 12'h0};
      default: return 0;
    endcase
  endfunction

  function bit [31:0] merge(bit [31:0] o, bit [31:0] n, bit [3:0] be);
    for (int b = 0; b < 4; b++) if (be[b]) o[8*b +: 8] = n[8*b +: 8];
    return o;
  endfunction

  // ------------------------------------------------------------------ process
  function void process(bit [31:0] w[$]);
    bit [2:0] fmt; bit [4:0] typ; bit [2:0] tc; bit td, ep; bit [1:0] attr;
    int len, hdr_n, total; bit [15:0] rid; bit [7:0] tag; bit [3:0] fbe, lbe;
    bit [63:0] addr; string kind; bit malf; string why;
    int adw; bit hit;

    last_splits = 0; last_malf_reason = "";
    fmt = w[0][31:29]; typ = w[0][28:24]; tc = w[0][22:20]; td = w[0][15]; ep = w[0][14];
    attr = w[0][13:12];
    len = (w[0][9:0] == 0) ? 1024 : w[0][9:0];
    hdr_n = fmt[0] ? 4 : 3;
    total = hdr_n + (fmt[1] ? len : 0) + td;
    last_len = len; last_ro = attr[1]; last_is64 = fmt[0];
    last_fbe_off = (w.size() < 2) ? 0 : (len == 1 && w[1][3:0] == 0) ? 4 : lead0(w[1][3:0]);

    // Transaction kind (spec Table 2-3)
    if (fmt[2]) kind = "BAD";
    else if (typ[4:3] == 2'b10) kind = fmt[0] ? "MSG" : "BAD";
    else case (typ)
      5'b00000: kind = fmt[1] ? "MWR" : "MRD";
      5'b00001: kind = fmt[1] ? "BAD" : "MRDLK";
      5'b00010: kind = fmt[0] ? "BAD" : "IO";
      5'b00100: kind = fmt[0] ? "BAD" : (fmt[1] ? "CFGWR0" : "CFGRD0");
      5'b00101: kind = fmt[0] ? "BAD" : "CFG1";
      5'b01010, 5'b01011: kind = fmt[0] ? "BAD" : "CPL";
      5'b01100, 5'b01101, 5'b01110: kind = fmt[1] ? "ATOMIC" : "BAD";
      default: kind = "BAD";
    endcase
    last_kind = kind;

    // Malformed rules, in priority order (only the first reason is recorded)
    malf = 0;
    if (w.size() != total)                          begin malf = 1; why = "length/payload mismatch"; end
    else if (kind == "BAD")                         begin malf = 1; why = "undefined Fmt/Type"; end
    else if (fmt[1] && len > 32)                    begin malf = 1; why = "payload > MPS"; end
    if (!malf && w.size() >= 3) begin
      rid = w[1][31:16]; tag = w[1][15:8]; lbe = w[1][7:4]; fbe = w[1][3:0];
      addr = fmt[0] ? {w[2], w[3][31:2], 2'b00} : {32'h0, w[2][31:2], 2'b00};
      adw = addr[11:2];
      if (kind inside {"MRD", "MWR", "MRDLK"}) begin
        if (adw + len > 1024) begin malf = 1; why = "crosses 4 KB"; end
        else if (len == 1 ? lbe != 0 : (fbe == 0 || lbe == 0)) begin malf = 1; why = "illegal byte enables"; end
      end
      if (kind inside {"CFGRD0", "CFGWR0", "CFG1", "IO"} &&
          (w[0][9:0] != 1 || lbe != 0 || tc != 0 || attr != 0)) begin malf = 1; why = "Cfg/IO field rules"; end
    end

    if (malf) begin
      n_malformed++; err_msg(pcie_pkg::MSG_ERR_FATAL);
      last_outcome = O_MALFORMED; last_malf_reason = why;
      return;
    end

    hit = command[1] && addr[63:32] == 0 && addr[31:12] == bar0[31:12];
    last_outcome = O_OK;
    case (kind)
      "MWR": begin
        if (ep)       begin n_poisoned++; err_msg(pcie_pkg::MSG_ERR_NONFATAL); last_outcome = O_POISONED; end
        else if (!hit) begin n_ur++;      err_msg(pcie_pkg::MSG_ERR_NONFATAL); last_outcome = O_UR; end
        else begin
          for (int i = 0; i < len; i++)
            mem[adw + i] = merge(mem[adw + i], w[hdr_n + i], (i == 0) ? fbe : (i == len - 1) ? lbe : 4'hF);
          if (adw + len - 1 == 1023 && (len == 1 ? fbe : lbe) != 0 && command[2]) begin
            bit [31:0] d[$];
            d.push_back({3'b010, 5'b00000, 24'h000001});
            d.push_back({cid, 8'h00, 8'h0F});
            d.push_back({mem[1020][31:2], 2'b00});
            d.push_back(mem[1021]);
            add_p(d);
          end
        end
      end
      "MRD": begin
        int bytes = (len == 1) ? ((fbe == 0) ? 1 : 4 - lead0(fbe) - trail0(fbe))
                               : len * 4 - lead0(fbe) - trail0(lbe);
        if (!hit) begin
          bit [31:0] none[$];
          n_ur++; last_outcome = O_UR;
          cpl(pcie_pkg::CPL_UR, rid, tag, tc, attr, bytes, {addr[6:2], 2'(lead0(fbe))}, none);
        end else begin
          int dw = adw, left = len, rem = bytes;
          bit first = 1;
          while (left > 0) begin
            bit [31:0] d[$];
            int n = 16 - (dw % 16);
            int this_b;
            if (n > left) n = left;
            for (int i = 0; i < n; i++) d.push_back(mem[dw + i]);
            cpl(pcie_pkg::CPL_SC, rid, tag, tc, attr, rem,
                first ? {7'(dw * 4) | 7'(lead0(fbe))} : 7'(dw * 4), d);
            this_b = (n == left) ? rem : n * 4 - (first ? lead0(fbe) : 0);
            rem -= this_b; left -= n; dw += n; first = 0;
            last_splits++;
          end
        end
      end
      "CFGRD0": begin
        bit [31:0] d[$];
        d.push_back(w[2][11:8] == 0 ? cfg_rd(w[2][7:2]) : 32'h0);
        cpl(pcie_pkg::CPL_SC, rid, tag, tc, attr, 4, 0, d);
      end
      "CFGWR0": begin
        bit [31:0] none[$];
        cid = w[2][31:16];
        if (ep) begin
          n_poisoned++; err_msg(pcie_pkg::MSG_ERR_NONFATAL); last_outcome = O_POISONED;
          cpl(pcie_pkg::CPL_UR, rid, tag, tc, attr, 4, 0, none);
        end else begin
          if (w[2][11:8] == 0 && w[2][7:2] == 1) command = merge({16'h0, command}, w[3], fbe) & 16'h0106;
          if (w[2][11:8] == 0 && w[2][7:2] == 4) bar0 = merge(bar0, w[3], fbe) & 32'hFFFF_F000;
          cpl(pcie_pkg::CPL_SC, rid, tag, tc, attr, 4, 0, none);
        end
      end
      "CFG1", "IO", "MRDLK", "ATOMIC": begin
        bit [31:0] none[$];
        n_ur++; last_outcome = O_UR;
        cpl(pcie_pkg::CPL_UR, rid, tag, tc, attr, 4, 0, none);
      end
      "CPL": begin n_unexp_cpl++; last_outcome = O_UNEXP_CPL; end
      "MSG": begin n_msg++; last_outcome = O_MSG; end
      default: ;
    endcase
  endfunction
endclass

// -----------------------------------------------------------------------------
// Coverage
// -----------------------------------------------------------------------------
class pcie_coverage extends uvm_object;
  `uvm_object_utils(pcie_coverage)
  int kind_out;      // kind * 8 + outcome
  int len_bin;
  int malf_bin;
  int split_bin;
  int order_ev;
  int fbe_off;

  covergroup cg_req;
    cp_kind_out: coverpoint kind_out {
      bins mrd_ok      = {0*8 + 0};  bins mrd_ur     = {0*8 + 2};
      bins mwr_ok      = {1*8 + 0};  bins mwr_ur     = {1*8 + 2};  bins mwr_poison = {1*8 + 3};
      bins cfgrd_ok    = {2*8 + 0};  bins cfgwr_ok   = {3*8 + 0};  bins cfgwr_poison = {3*8 + 3};
      bins cfg1_ur     = {4*8 + 2};  bins io_ur      = {5*8 + 2};  bins mrdlk_ur   = {6*8 + 2};
      bins atomic_ur   = {7*8 + 2};  bins unexp_cpl  = {8*8 + 4};  bins msg        = {9*8 + 5};
      bins malformed   = {1, 9, 17, 25, 33, 41, 49, 57, 65, 73, 81};
    }
    cp_len: coverpoint len_bin {
      bins one = {0}; bins two_4 = {1}; bins to16 = {2}; bins to32 = {3}; bins to128 = {4};
      bins to1023 = {5}; bins max1024 = {6};
    }
    cp_fbe_off: coverpoint fbe_off { bins off[4] = {[0:3]}; bins zero_len = {4}; }
  endgroup

  covergroup cg_malf;
    cp_reason: coverpoint malf_bin {
      bins len_mismatch = {0}; bins bad_type = {1}; bins over_mps = {2};
      bins cross_4k = {3}; bins bad_be = {4}; bins cfg_rules = {5};
    }
  endgroup

  covergroup cg_cpl;
    cp_splits: coverpoint split_bin { bins one = {1}; bins two = {2}; bins three_4 = {[3:4]};
                                      bins five_16 = {[5:16]}; bins many = {[17:65]}; }
  endgroup

  covergroup cg_order;
    cp_ev: coverpoint order_ev {
      bins cpl_after_older_posted = {0};   // completion correctly held behind posted
      bins ro_cpl_bypass          = {1};   // relaxed-ordering completion passed posted
      bins posted_passed_cpl      = {2};   // posted overtook an older completion
    }
  endgroup

  function new(string name = "pcie_coverage");
    super.new(name);
    cg_req = new(); cg_malf = new(); cg_cpl = new(); cg_order = new();
  endfunction

  function void sample_req(pcie_model m);
    int k;
    case (m.last_kind)
      "MRD": k = 0; "MWR": k = 1; "CFGRD0": k = 2; "CFGWR0": k = 3; "CFG1": k = 4; "IO": k = 5;
      "MRDLK": k = 6; "ATOMIC": k = 7; "CPL": k = 8; "MSG": k = 9; default: k = 10;
    endcase
    kind_out = k * 8 + int'(m.last_outcome);
    len_bin  = m.last_len == 1 ? 0 : m.last_len <= 4 ? 1 : m.last_len <= 16 ? 2 : m.last_len <= 32 ? 3 :
               m.last_len <= 128 ? 4 : m.last_len < 1024 ? 5 : 6;
    fbe_off  = m.last_fbe_off;
    cg_req.sample();
    if (m.last_outcome == O_MALFORMED) begin
      case (m.last_malf_reason)
        "length/payload mismatch": malf_bin = 0; "undefined Fmt/Type": malf_bin = 1;
        "payload > MPS": malf_bin = 2; "crosses 4 KB": malf_bin = 3;
        "illegal byte enables": malf_bin = 4; default: malf_bin = 5;
      endcase
      cg_malf.sample();
    end
    if (m.last_splits > 0) begin split_bin = m.last_splits; cg_cpl.sample(); end
  endfunction

  function void sample_order(int ev);
    order_ev = ev; cg_order.sample();
  endfunction
endclass

// -----------------------------------------------------------------------------
// Scoreboard
// -----------------------------------------------------------------------------
`uvm_analysis_imp_decl(_rx)
`uvm_analysis_imp_decl(_tx)

class pcie_scoreboard extends uvm_scoreboard;
  `uvm_component_utils(pcie_scoreboard)
  uvm_analysis_imp_rx #(pcie_tlp, pcie_scoreboard) rx_imp;
  uvm_analysis_imp_tx #(pcie_tlp, pcie_scoreboard) tx_imp;
  pcie_model    model;
  pcie_coverage cov;
  virtual pcie_if vif;
  int unsigned n_rx, n_tx_p, n_tx_c, n_mismatch, n_order_viol, n_ro_bypass, n_p_pass, n_held;
  int unsigned n_cpl_dw;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    rx_imp = new("rx_imp", this);
    tx_imp = new("tx_imp", this);
    model  = pcie_model::type_id::create("model");
    cov    = pcie_coverage::type_id::create("cov");
  endfunction

  function void write_rx(pcie_tlp t);
    n_rx++;
    model.process(t.dws);
    cov.sample_req(model);
  endfunction

  function bit same(bit [31:0] a[$], bit [31:0] b[$]);
    if (a.size() != b.size()) return 0;
    foreach (a[i]) if (a[i] !== b[i]) return 0;
    return 1;
  endfunction

  function string dump(bit [31:0] d[$]);
    string s = "";
    foreach (d[i]) begin
      if (i == 6) begin s = {s, " ..."}; break; end
      s = {s, $sformatf(" %08h", d[i])};
    end
    return s;
  endfunction

  function void write_tx(pcie_tlp t);
    bit [4:0] typ = t.dws[0][28:24];
    bit       is_cpl = (typ == pcie_pkg::TYP_CPL);
    exp_tlp_t e;
    if (is_cpl) begin
      n_tx_c++;
      n_cpl_dw += t.dws.size() - 3;
      if (model.exp_c.size() == 0) begin
        `uvm_error("SB", $sformatf("unexpected completion:%s", dump(t.dws))) n_mismatch++; return;
      end
      e = model.exp_c.pop_front();
      // ordering: a completion may only pass an older posted TLP with RO set
      if (model.exp_p.size() > 0 && model.exp_p[0].seq < e.seq) begin
        if (!e.ro) begin
          `uvm_error("ORDER", $sformatf("completion (seq %0d) passed posted TLP (seq %0d) without RO",
                                        e.seq, model.exp_p[0].seq))
          n_order_viol++;
        end else begin
          n_ro_bypass++; cov.sample_order(1);
        end
      end else if (e.older_p) begin
        n_held++; cov.sample_order(0);    // an older posted TLP went first, as required
      end
    end else begin
      n_tx_p++;
      if (model.exp_p.size() == 0) begin
        `uvm_error("SB", $sformatf("unexpected posted TLP:%s", dump(t.dws))) n_mismatch++; return;
      end
      e = model.exp_p.pop_front();
      if (model.exp_c.size() > 0 && model.exp_c[0].seq < e.seq) begin n_p_pass++; cov.sample_order(2); end
    end
    if (!same(t.dws, e.dws)) begin
      `uvm_error("SB", $sformatf("TLP mismatch (seq %0d)\n  exp:%s\n  got:%s", e.seq, dump(e.dws), dump(t.dws)))
      n_mismatch++;
    end
  endfunction

  function void check_phase(uvm_phase phase);
    if (model.exp_p.size() || model.exp_c.size())
      `uvm_error("SB", $sformatf("%0d posted / %0d completions expected but never sent",
                                 model.exp_p.size(), model.exp_c.size()))
    if (vif.cnt_malformed != 16'(model.n_malformed) || vif.cnt_ur != 16'(model.n_ur) ||
        vif.cnt_poisoned != 16'(model.n_poisoned) || vif.cnt_unexp_cpl != 16'(model.n_unexp_cpl) ||
        vif.cnt_msg != 16'(model.n_msg))
      `uvm_error("SB", $sformatf("error counters: DUT mal/ur/poi/cpl/msg %0d/%0d/%0d/%0d/%0d, model %0d/%0d/%0d/%0d/%0d",
                                 vif.cnt_malformed, vif.cnt_ur, vif.cnt_poisoned, vif.cnt_unexp_cpl, vif.cnt_msg,
                                 model.n_malformed, model.n_ur, model.n_poisoned, model.n_unexp_cpl, model.n_msg))
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("SB", $sformatf({"%0d TLPs in, %0d completions (%0d data DW) + %0d posted out checked; ",
                               "malformed %0d, UR %0d, poisoned %0d, unexpected cpl %0d, msg %0d; ",
                               "ordering: %0d held behind posted, %0d RO bypass, %0d posted-passed-cpl, ",
                               "%0d violations; %0d mismatches"},
                              n_rx, n_tx_c, n_cpl_dw, n_tx_p, model.n_malformed, model.n_ur, model.n_poisoned,
                              model.n_unexp_cpl, model.n_msg, n_held, n_ro_bypass, n_p_pass, n_order_viol,
                              n_mismatch), UVM_NONE)
    `uvm_info("COVERAGE", $sformatf("requests %.1f%%, malformed reasons %.1f%%, completion splits %.1f%%, ordering %.1f%%",
                                    cov.cg_req.get_coverage(), cov.cg_malf.get_coverage(),
                                    cov.cg_cpl.get_coverage(), cov.cg_order.get_coverage()), UVM_NONE)
  endfunction
endclass

// -----------------------------------------------------------------------------
// Environment
// -----------------------------------------------------------------------------
class pcie_env extends uvm_env;
  `uvm_component_utils(pcie_env)
  pcie_cfg        cfg;
  pcie_rx_agent   rx;
  pcie_tx_agent   tx;
  pcie_scoreboard sb;
  virtual pcie_if vif;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif)) `uvm_fatal("ENV", "no vif")
    if (!uvm_config_db#(pcie_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("ENV", "no cfg")
    rx = pcie_rx_agent::type_id::create("rx", this);
    tx = pcie_tx_agent::type_id::create("tx", this);
    sb = pcie_scoreboard::type_id::create("sb", this);
  endfunction
  function void connect_phase(uvm_phase phase);
    rx.drv.vif = vif; rx.drv.cfg = cfg; rx.mon.vif = vif;
    tx.sink.vif = vif; tx.sink.cfg = cfg; tx.mon.vif = vif;
    sb.vif = vif;
    rx.mon.ap.connect(sb.rx_imp);
    tx.mon.ap.connect(sb.tx_imp);
  endfunction
endclass
