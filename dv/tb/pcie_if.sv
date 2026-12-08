// -----------------------------------------------------------------------------
// pcie_if: DW-wide TLP streams in both directions + endpoint status, with SVA
// for the valid/ready framing protocol.
// -----------------------------------------------------------------------------
interface pcie_if (input logic clk, input logic rst_n);
  // RX: testbench -> DUT
  logic        rx_valid, rx_ready, rx_sop, rx_eop;
  logic [31:0] rx_data;
  // TX: DUT -> testbench
  logic        tx_valid, tx_ready, tx_sop, tx_eop;
  logic [31:0] tx_data;
  logic        p_credit;
  // status
  logic [15:0] cnt_malformed, cnt_ur, cnt_poisoned, cnt_unexp_cpl, cnt_msg, completer_id;
  logic        cfg_mse, cfg_bme;

  clocking drv @(posedge clk);
    default input #1step output #0.1;
    input  rx_ready, rst_n;
    output rx_valid, rx_sop, rx_eop, rx_data;
  endclocking

  clocking sink @(posedge clk);
    default input #1step output #0.1;
    input  tx_valid, rst_n;
    output tx_ready, p_credit;
  endclocking

  clocking mon @(posedge clk);
    default input #1step;
    input rst_n, rx_valid, rx_ready, rx_sop, rx_eop, rx_data,
          tx_valid, tx_ready, tx_sop, tx_eop, tx_data, p_credit;
  endclocking

  // --------------------------------------------------------------- protocol SVA
  // valid/ready: once valid is up, the beat is held until accepted
  property p_hold(v, r, d);
    @(posedge clk) disable iff (!rst_n) v && !r |=> v && $stable(d);
  endproperty
  a_rx_hold: assert property (p_hold(rx_valid, rx_ready, {rx_sop, rx_eop, rx_data}));
  a_tx_hold: assert property (p_hold(tx_valid, tx_ready, {tx_sop, tx_eop, tx_data}));

  // framing: sop opens a packet, eop closes it, no sop inside a packet
  logic rx_in_pkt, tx_in_pkt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin rx_in_pkt <= 1'b0; tx_in_pkt <= 1'b0; end
    else begin
      if (rx_valid && rx_ready) rx_in_pkt <= !rx_eop;
      if (tx_valid && tx_ready) tx_in_pkt <= !tx_eop;
    end
  end
  a_rx_sop: assert property (@(posedge clk) disable iff (!rst_n) rx_valid |-> (rx_sop == !rx_in_pkt));
  a_tx_sop: assert property (@(posedge clk) disable iff (!rst_n) tx_valid |-> (tx_sop == !tx_in_pkt));
  // DUT drives nothing while in reset and comes out idle
  a_tx_reset: assert property (@(posedge clk) $rose(rst_n) |-> !tx_valid);
  // liveness: with the TX sink always ready and posted credit available, the
  // DUT never leaves a started packet stalled for more than 64 cycles
  a_tx_progress: assert property (@(posedge clk) disable iff (!rst_n)
                                  tx_in_pkt && tx_ready && p_credit |-> ##[0:64] tx_valid);
  // a packet under way on RX is never abandoned by the DUT for > 4096 cycles
  a_rx_progress: assert property (@(posedge clk) disable iff (!rst_n)
                                  rx_valid && !rx_ready |-> ##[1:4096] rx_ready);
endinterface
