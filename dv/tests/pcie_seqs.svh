// -----------------------------------------------------------------------------
// Sequences. Randomisation is procedural ($urandom, seeded by
// +verilator+seed) so the testbench needs no constraint solver.
// -----------------------------------------------------------------------------
class pcie_base_seq extends uvm_sequence #(pcie_tlp);
  `uvm_object_utils(pcie_base_seq)
  pcie_cfg        cfg;
  virtual pcie_if vif;
  bit [7:0]       next_tag;
  function new(string name = "pcie_base_seq"); super.new(name); endfunction

  function int rnd(int lo, int hi); return $urandom_range(hi, lo); endfunction
  function bit chance(int pct); return $urandom_range(99) < pct; endfunction

  task send(pcie_tlp t);
    t.tag = next_tag++;
    t.pack();
    start_item(t);
    finish_item(t);
  endtask

  task idle(int n); repeat (n) @(vif.drv); endtask

  // ---------------------------------------------------------------- builders
  function pcie_tlp cfg_tlp(bit wr, bit [5:0] r, bit [31:0] d = 0, bit [3:0] be = 4'hF, bit type1 = 0);
    pcie_tlp t = pcie_tlp::type_id::create("cfg");
    t.fmt = wr ? pcie_pkg::FMT_3DW_D : pcie_pkg::FMT_3DW_ND;
    t.typ = type1 ? pcie_pkg::TYP_CFG1 : pcie_pkg::TYP_CFG0;
    t.len = 1; t.fbe = be; t.lbe = 0; t.cfg_reg = r; t.cfg_bdf = cfg.bdf;
    if (wr) t.data.push_back(d);
    return t;
  endfunction

  function pcie_tlp mem_tlp(bit wr, bit [63:0] a, int len, bit [3:0] fbe, bit [3:0] lbe, bit is64 = 0);
    pcie_tlp t = pcie_tlp::type_id::create(wr ? "mwr" : "mrd");
    t.fmt = {1'b0, wr, is64};
    t.typ = pcie_pkg::TYP_MEM;
    t.len = len; t.fbe = fbe; t.lbe = lbe; t.addr = a;
    if (wr) for (int i = 0; i < len; i++) t.data.push_back($urandom);
    return t;
  endfunction

  // random legal byte enables for a len-DW request
  function void legal_be(int len, output bit [3:0] fbe, output bit [3:0] lbe, input bit allow_zero = 1);
    if (len == 1) begin
      fbe = (allow_zero && chance(5)) ? 4'h0 : chance(60) ? 4'hF : 4'(rnd(1, 15));
      lbe = 0;
    end else begin
      fbe = chance(60) ? 4'hF : 4'(rnd(1, 15));
      lbe = chance(60) ? 4'hF : 4'(rnd(1, 15));
    end
  endfunction

  function bit [63:0] bar_addr(int dw); return {32'h0, cfg.bar_base[31:12], 12'(dw * 4)}; endfunction

  // random well-formed memory request inside BAR0
  function pcie_tlp rand_mem(bit wr, int max_len);
    int len = wr ? rnd(1, 32) : (chance(70) ? rnd(1, 32) : rnd(33, max_len));
    int dw  = rnd(0, 1024 - len);
    bit [3:0] fbe, lbe;
    pcie_tlp t;
    legal_be(len, fbe, lbe);
    t = mem_tlp(wr, bar_addr(dw), len, fbe, lbe, chance(30));
    t.attr = {chance(30), chance(50)};
    t.tc   = 3'(rnd(0, 7));
    t.td   = chance(10);
    return t;
  endfunction

  // ---------------------------------------------------- endpoint enumeration
  task enumerate();
    send(cfg_tlp(1, 6'd4, cfg.bar_base));               // BAR0
    send(cfg_tlp(1, 6'd1, 32'h0000_0006));              // Memory Space + Bus Master
    send(cfg_tlp(0, 6'd0));                             // Vendor/Device ID
    send(cfg_tlp(0, 6'd4));                             // read back BAR0
    // MSI target address / data
    begin
      pcie_tlp t = mem_tlp(1, bar_addr(1020), 2, 4'hF, 4'hF);
      t.data[0] = 32'hFEE0_1000; t.data[1] = 32'h0000_4021;
      send(t);
    end
  endtask
endclass

// enumerate only
class pcie_enum_seq extends pcie_base_seq;
  `uvm_object_utils(pcie_enum_seq)
  function new(string name = "pcie_enum_seq"); super.new(name); endfunction
  task body(); enumerate(); endtask
endclass

// -----------------------------------------------------------------------------
// Random traffic with tunable mix
// -----------------------------------------------------------------------------
class pcie_random_seq extends pcie_base_seq;
  `uvm_object_utils(pcie_random_seq)
  int n = 400;
  int pct_read = 40, pct_cfg = 8, pct_msg = 4, pct_doorbell = 4;
  int pct_malformed = 0, pct_ur = 0, pct_poison = 0;
  int max_read = 1024;
  function new(string name = "pcie_random_seq"); super.new(name); endfunction

  function pcie_tlp malformed();
    corrupt_e c = corrupt_e'(rnd(1, 7));
    pcie_tlp t;
    case (c)
      C_OVER_MPS: begin
        int len = rnd(33, 64);
        t = mem_tlp(1, bar_addr(rnd(0, 1024 - len)), len, 4'hF, 4'hF);
      end
      C_CROSS_4K: begin
        int len = rnd(2, 32);
        t = mem_tlp(chance(50), bar_addr(rnd(1024 - len + 1, 1023)), len, 4'hF, 4'hF);
      end
      C_BAD_BE: begin
        int len = rnd(1, 16);
        if (len == 1) t = mem_tlp(chance(50), bar_addr(rnd(0, 1000)), 1, 4'hF, 4'(rnd(1, 15)));
        else t = mem_tlp(chance(50), bar_addr(rnd(0, 1000)), len, chance(50) ? 4'h0 : 4'hF,
                         chance(50) ? 4'h0 : 4'h1);
        if (t.len > 1 && t.fbe != 0 && t.lbe != 0) t.lbe = 0;
      end
      C_CFG_LEN: t = cfg_tlp(0, 6'(rnd(0, 15)));
      default: t = rand_mem(chance(50), 64);           // length errors / bad type
    endcase
    t.corrupt = (c inside {C_OVER_MPS, C_CROSS_4K, C_BAD_BE}) ? C_NONE : c;
    if (c == C_CFG_LEN) t.corrupt = C_CFG_LEN;
    return t;
  endfunction

  function pcie_tlp unsupported();
    pcie_tlp t;
    case (rnd(0, 6))
      0: t = mem_tlp(chance(50), {32'h0, ~cfg.bar_base[31:12], 12'(rnd(0, 255) * 4)}, 1, 4'hF, 4'h0);
      1: t = mem_tlp(0, {32'h1, cfg.bar_base[31:12], 12'h0}, 2, 4'hF, 4'hF, 1);  // above 4 GB
      2: begin t = cfg_tlp(0, 6'(rnd(0, 15)), 0, 4'hF, 1); end                    // CfgRd1
      3: begin t = mem_tlp(0, bar_addr(rnd(0, 1000)), 1, 4'hF, 0); t.typ = pcie_pkg::TYP_IO; end
      4: begin t = mem_tlp(0, bar_addr(rnd(0, 1000)), 1, 4'hF, 0); t.typ = pcie_pkg::TYP_MEMLK; end
      5: begin t = mem_tlp(1, bar_addr(rnd(0, 1000)), 1, 4'hF, 0); t.typ = pcie_pkg::TYP_FADD; end
      default: begin                                                       // unexpected completion
        t = pcie_tlp::type_id::create("ucpl");
        t.fmt = pcie_pkg::FMT_3DW_D; t.typ = pcie_pkg::TYP_CPL; t.len = rnd(1, 8);
        for (int i = 0; i < t.len; i++) t.data.push_back($urandom);
      end
    endcase
    return t;
  endfunction

  task body();
    for (int i = 0; i < n; i++) begin
      int r = rnd(0, 99);
      pcie_tlp t;
      if (r < pct_malformed) t = malformed();
      else if (r < pct_malformed + pct_ur) t = unsupported();
      else if (r < pct_malformed + pct_ur + pct_poison) begin
        if (chance(80)) begin t = rand_mem(1, 32); t.ep = 1; end
        else begin t = cfg_tlp(1, 6'd3, $urandom); t.ep = 1; end
      end else begin
        r = rnd(0, 99);
        if (r < pct_cfg) begin
          // reads anywhere (incl. extended space); writes only to harmless registers
          if (chance(50)) begin
            t = cfg_tlp(0, 6'(rnd(0, 20)));
            if (chance(10)) t.cfg_bdf = cfg.bdf;
          end else t = cfg_tlp(1, 6'(rnd(5, 20)), $urandom, 4'(rnd(1, 15)));
        end else if (r < pct_cfg + pct_msg) begin
          t = pcie_tlp::type_id::create("msg");
          t.fmt = chance(50) ? pcie_pkg::FMT_4DW_D : pcie_pkg::FMT_4DW_ND;
          t.typ = {2'b10, 3'(rnd(0, 4))};
          t.msg_code = chance(50) ? 8'h7E : 8'h7F;
          t.len = rnd(1, 8);
          if (t.fmt[1]) for (int k = 0; k < t.len; k++) t.data.push_back($urandom);
        end else if (r < pct_cfg + pct_msg + pct_doorbell) begin
          t = mem_tlp(1, bar_addr(1023), 1, 4'hF, 4'h0);             // MSI doorbell
        end else if (r < pct_cfg + pct_msg + pct_doorbell + pct_read) begin
          t = rand_mem(0, max_read);
        end else begin
          t = rand_mem(1, 32);
          // keep the MSI address/data registers intact
          if (t.addr[11:2] + t.len > 1019 && t.addr[11:2] < 1022) t.addr[11:2] = 10'(rnd(0, 900));
        end
      end
      send(t);
    end
  endtask
endclass

// -----------------------------------------------------------------------------
// Directed: every read length class at every DW offset in a 64 B block,
// with leading/trailing byte-enable trimming -> completion splitting rules
// -----------------------------------------------------------------------------
class pcie_split_seq extends pcie_base_seq;
  `uvm_object_utils(pcie_split_seq)
  function new(string name = "pcie_split_seq"); super.new(name); endfunction
  task body();
    int lens[] = '{1, 2, 3, 15, 16, 17, 31, 32, 33, 64, 100, 255, 256, 511, 1000, 1024};
    foreach (lens[li]) begin
      for (int off = 0; off < 16; off++) begin
        int len = lens[li];
        int dw  = (len == 1024) ? 0 : (rnd(0, (1024 - len - off) / 16) * 16 + off);
        bit [3:0] fbe, lbe;
        pcie_tlp t;
        if (dw + len > 1024) dw = 1024 - len;
        legal_be(len, fbe, lbe);
        t = mem_tlp(0, bar_addr(dw), len, fbe, lbe, chance(30));
        t.attr[1] = chance(30);
        send(t);
        if (len == 1024) break;
      end
    end
  endtask
endclass

// -----------------------------------------------------------------------------
// Directed ordering: posted MSI stuck on credit, then completions with and
// without Relaxed Ordering
// -----------------------------------------------------------------------------
class pcie_ordering_seq extends pcie_base_seq;
  `uvm_object_utils(pcie_ordering_seq)
  int rounds = 40;
  function new(string name = "pcie_ordering_seq"); super.new(name); endfunction
  task body();
    for (int r = 0; r < rounds; r++) begin
      pcie_tlp t;
      int hold = rnd(30, 300);
      cfg.credit_hold = 1;
      // the link partner returns posted credit after a while, independent of
      // what we send (the DUT may back-pressure RX while completions queue up)
      fork begin idle(hold); cfg.credit_hold = 0; end join_none
      // a read that is older than the MSI: may complete at any time
      if (chance(50)) send(rand_mem(0, 64));
      send(mem_tlp(1, bar_addr(1023), 1, 4'hF, 4'h0));     // doorbell -> MSI (posted, blocked)
      repeat (rnd(1, 3)) begin
        t = rand_mem(0, 64);
        t.attr[1] = chance(50);                            // RO completions may bypass the MSI
        send(t);
      end
      if (chance(50)) begin                                // a config read completes too
        t = cfg_tlp(0, 6'd0);
        send(t);
      end
      wait (cfg.credit_hold == 0);
      idle(rnd(0, 40));
    end
  endtask
endclass

// -----------------------------------------------------------------------------
// Directed: Memory Space Enable off -> every memory request is UR; on again
// -----------------------------------------------------------------------------
class pcie_mse_seq extends pcie_base_seq;
  `uvm_object_utils(pcie_mse_seq)
  function new(string name = "pcie_mse_seq"); super.new(name); endfunction
  task body();
    send(cfg_tlp(1, 6'd1, 32'h0000_0000));                 // disable decode + bus master
    repeat (10) send(rand_mem(chance(50), 64));
    send(mem_tlp(1, bar_addr(1023), 1, 4'hF, 4'h0));       // doorbell: UR, no MSI
    send(cfg_tlp(1, 6'd1, 32'h0000_0002));                 // memory on, bus master off
    send(mem_tlp(1, bar_addr(1023), 1, 4'hF, 4'h0));       // doorbell accepted, still no MSI
    send(cfg_tlp(1, 6'd1, 32'hFFFF_FFFF, 4'h3));           // only the writable bits stick
    send(cfg_tlp(0, 6'd1));
    send(cfg_tlp(1, 6'd4, 32'hFFFF_FFFF));                 // BAR sizing: reads back FFFFF000
    send(cfg_tlp(0, 6'd4));
    send(cfg_tlp(1, 6'd4, cfg.bar_base));
    repeat (10) send(rand_mem(chance(50), 64));
  endtask
endclass
