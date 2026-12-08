// -----------------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------------
class pcie_base_test extends uvm_test;
  `uvm_component_utils(pcie_base_test)
  pcie_env env;
  pcie_cfg cfg;
  virtual pcie_if vif;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  virtual function void configure(); endfunction

  function void build_phase(uvm_phase phase);
    cfg = pcie_cfg::type_id::create("cfg");
    configure();
    cfg.apply_plusargs();
    uvm_config_db#(pcie_cfg)::set(this, "*", "cfg", cfg);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif)) `uvm_fatal("TEST", "no vif")
    env = pcie_env::type_id::create("env", this);
  endfunction

  function void prep(pcie_base_seq s);
    s.cfg = cfg; s.vif = vif;
  endfunction

  virtual task stimulus(); endtask

  task run_phase(uvm_phase phase);
    pcie_enum_seq e = pcie_enum_seq::type_id::create("enum");
    phase.raise_objection(this);
    @(posedge vif.rst_n);
    prep(e);
    e.start(env.rx.sqr);
    stimulus();
    // drain: every predicted outbound TLP must appear
    cfg.credit_hold = 0;
    fork
      wait (env.sb.model.exp_p.size() == 0 && env.sb.model.exp_c.size() == 0);
      repeat (200000) @(posedge vif.clk);
    join_any
    disable fork;
    repeat (50) @(posedge vif.clk);
    phase.drop_objection(this);
  endtask

  function void report_phase(uvm_phase phase);
    uvm_report_server rs = uvm_report_server::get_server();
    int errors = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);
    if (errors == 0) `uvm_info("TEST", "*** TEST PASSED ***", UVM_NONE)
    else `uvm_info("TEST", $sformatf("*** TEST FAILED (%0d errors) ***", errors), UVM_NONE)
  endfunction
endclass

// legal random traffic: reads/writes/config/messages/doorbells
class pcie_random_test extends pcie_base_test;
  `uvm_component_utils(pcie_random_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task stimulus();
    pcie_random_seq s = pcie_random_seq::type_id::create("rnd");
    prep(s); s.n = cfg.n_tlps;
    s.start(env.rx.sqr);
  endtask
endclass

// malformed TLP injection mixed with legal traffic
class pcie_malformed_test extends pcie_base_test;
  `uvm_component_utils(pcie_malformed_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task stimulus();
    pcie_random_seq s = pcie_random_seq::type_id::create("mal");
    prep(s); s.n = cfg.n_tlps; s.pct_malformed = 35;
    s.start(env.rx.sqr);
  endtask
endclass

// unsupported requests, poisoned writes, unexpected completions, MSE/BME
class pcie_ur_test extends pcie_base_test;
  `uvm_component_utils(pcie_ur_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task stimulus();
    pcie_random_seq s = pcie_random_seq::type_id::create("ur");
    pcie_mse_seq    m = pcie_mse_seq::type_id::create("mse");
    prep(s); prep(m); s.n = cfg.n_tlps; s.pct_ur = 25; s.pct_poison = 10;
    s.start(env.rx.sqr);
    m.start(env.rx.sqr);
  endtask
endclass

// posted/completion ordering with credit starvation and Relaxed Ordering
class pcie_ordering_test extends pcie_base_test;
  `uvm_component_utils(pcie_ordering_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void configure(); cfg.tx_ready_pct = 95; endfunction
  task stimulus();
    pcie_ordering_seq s = pcie_ordering_seq::type_id::create("ord");
    prep(s);
    s.start(env.rx.sqr);
  endtask
endclass

// completion splitting / Byte Count / Lower Address at every alignment
class pcie_split_test extends pcie_base_test;
  `uvm_component_utils(pcie_split_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task stimulus();
    pcie_random_seq w = pcie_random_seq::type_id::create("fill");
    pcie_split_seq  s = pcie_split_seq::type_id::create("split");
    prep(w); prep(s);
    w.n = 150; w.pct_read = 0; w.pct_cfg = 0; w.pct_msg = 0; w.pct_doorbell = 0;   // fill memory
    w.start(env.rx.sqr);
    s.start(env.rx.sqr);
  endtask
endclass

// everything at once under heavy backpressure and credit starvation
class pcie_stress_test extends pcie_base_test;
  `uvm_component_utils(pcie_stress_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void configure();
    cfg.rx_idle_pct = 30; cfg.tx_ready_pct = 40; cfg.credit_pct = 50;
  endfunction
  task stimulus();
    pcie_random_seq s = pcie_random_seq::type_id::create("stress");
    prep(s); s.n = cfg.n_tlps;
    s.pct_malformed = 10; s.pct_ur = 10; s.pct_poison = 5; s.pct_doorbell = 10;
    s.start(env.rx.sqr);
  endtask
endclass

// every sequence back to back: one run that closes all coverage groups
class pcie_full_test extends pcie_base_test;
  `uvm_component_utils(pcie_full_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void configure(); cfg.rx_idle_pct = 20; cfg.tx_ready_pct = 60; cfg.credit_pct = 70; endfunction
  task stimulus();
    pcie_random_seq   r = pcie_random_seq::type_id::create("mix");
    pcie_split_seq    s = pcie_split_seq::type_id::create("split");
    pcie_ordering_seq o = pcie_ordering_seq::type_id::create("ord");
    pcie_mse_seq      m = pcie_mse_seq::type_id::create("mse");
    prep(r); prep(s); prep(o); prep(m);
    r.n = cfg.n_tlps; r.pct_malformed = 10; r.pct_ur = 10; r.pct_poison = 5;
    o.rounds = 20;
    r.start(env.rx.sqr);
    s.start(env.rx.sqr);
    o.start(env.rx.sqr);
    m.start(env.rx.sqr);
  endtask
endclass
