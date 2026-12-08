// -----------------------------------------------------------------------------
// tb_top: PCIe transaction-layer endpoint + UVM environment
// -----------------------------------------------------------------------------
`include "uvm_macros.svh"

package pcie_tb_pkg;
  import uvm_pkg::*;
  `include "pcie_env.svh"
  `include "pcie_seqs.svh"
  `include "pcie_tests.svh"
endpackage : pcie_tb_pkg

module tb_top;
  import uvm_pkg::*;
  import pcie_tb_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;
  initial begin
    repeat (5) @(posedge clk);
    rst_n <= 1'b1;
  end

  pcie_if bus (clk, rst_n);

  pcie_tl_ep dut (
    .clk, .rst_n,
    .rx_valid(bus.rx_valid), .rx_ready(bus.rx_ready), .rx_sop(bus.rx_sop), .rx_eop(bus.rx_eop),
    .rx_data(bus.rx_data),
    .tx_valid(bus.tx_valid), .tx_ready(bus.tx_ready), .tx_sop(bus.tx_sop), .tx_eop(bus.tx_eop),
    .tx_data(bus.tx_data), .p_credit(bus.p_credit),
    .cnt_malformed(bus.cnt_malformed), .cnt_ur(bus.cnt_ur), .cnt_poisoned(bus.cnt_poisoned),
    .cnt_unexp_cpl(bus.cnt_unexp_cpl), .cnt_msg(bus.cnt_msg),
    .cfg_mse(bus.cfg_mse), .cfg_bme(bus.cfg_bme), .completer_id(bus.completer_id)
  );

  initial begin
    uvm_config_db#(virtual pcie_if)::set(null, "*", "vif", bus);
    run_test();
  end
endmodule
