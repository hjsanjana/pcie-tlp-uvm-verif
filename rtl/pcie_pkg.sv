// -----------------------------------------------------------------------------
// pcie_pkg: TLP header encodings (PCIe Base Spec, section 2.2) shared by the
// RTL and the testbench.
// -----------------------------------------------------------------------------
package pcie_pkg;

  // Fmt[2:0]
  localparam logic [2:0] FMT_3DW_ND = 3'b000;
  localparam logic [2:0] FMT_4DW_ND = 3'b001;
  localparam logic [2:0] FMT_3DW_D  = 3'b010;
  localparam logic [2:0] FMT_4DW_D  = 3'b011;

  // Type[4:0]
  localparam logic [4:0] TYP_MEM    = 5'b00000;  // MRd / MWr
  localparam logic [4:0] TYP_MEMLK  = 5'b00001;  // MRdLk
  localparam logic [4:0] TYP_IO     = 5'b00010;
  localparam logic [4:0] TYP_CFG0   = 5'b00100;
  localparam logic [4:0] TYP_CFG1   = 5'b00101;
  localparam logic [4:0] TYP_CPL    = 5'b01010;
  localparam logic [4:0] TYP_CPLLK  = 5'b01011;
  localparam logic [4:0] TYP_FADD   = 5'b01100;  // AtomicOp FetchAdd
  localparam logic [4:0] TYP_SWAP   = 5'b01101;
  localparam logic [4:0] TYP_CAS    = 5'b01110;
  localparam logic [4:0] TYP_MSG_RC = 5'b10000;  // Msg routed to Root Complex
  // Msg types are 10rrr (any routing)

  // Completion status
  localparam logic [2:0] CPL_SC = 3'b000;
  localparam logic [2:0] CPL_UR = 3'b001;
  localparam logic [2:0] CPL_CA = 3'b100;

  // Error message codes
  localparam logic [7:0] MSG_ERR_COR      = 8'h30;
  localparam logic [7:0] MSG_ERR_NONFATAL = 8'h31;
  localparam logic [7:0] MSG_ERR_FATAL    = 8'h33;

  // Endpoint memory map inside BAR0 (4 KB)
  localparam logic [11:0] REG_MSI_ADDR = 12'hFF0;
  localparam logic [11:0] REG_MSI_DATA = 12'hFF4;
  localparam logic [11:0] REG_DOORBELL = 12'hFFC;   // write -> MSI (if BME)

  localparam logic [15:0] VENDOR_ID = 16'h1234;
  localparam logic [15:0] DEVICE_ID = 16'hAB01;
  localparam logic [31:0] CLASS_REV = 32'h0580_0001;  // memory controller, rev 1

  localparam int RCB_BYTES = 64;   // read completion boundary

  // Decoded request kinds
  typedef enum logic [3:0] {
    K_MRD, K_MWR, K_CFGRD0, K_CFGWR0, K_CFG1, K_IO, K_MRDLK, K_ATOMIC,
    K_CPL, K_MSG, K_BAD
  } tlp_kind_e;

  function automatic tlp_kind_e decode_kind(logic [2:0] fmt, logic [4:0] typ);
    if (fmt[2]) return K_BAD;                       // TLP prefixes not supported
    if (typ[4:3] == 2'b10) return fmt[0] ? K_MSG : K_BAD;   // Msg/MsgD are 4DW
    case (typ)
      TYP_MEM:   return fmt[1] ? K_MWR : K_MRD;
      TYP_MEMLK: return fmt[1] ? K_BAD : K_MRDLK;
      TYP_IO:    return fmt[0] ? K_BAD : K_IO;
      TYP_CFG0:  return fmt[0] ? K_BAD : (fmt[1] ? K_CFGWR0 : K_CFGRD0);
      TYP_CFG1:  return fmt[0] ? K_BAD : K_CFG1;
      TYP_CPL, TYP_CPLLK: return fmt[0] ? K_BAD : K_CPL;
      TYP_FADD, TYP_SWAP, TYP_CAS: return fmt[1] ? K_ATOMIC : K_BAD;
      default:   return K_BAD;
    endcase
  endfunction

  // Bytes covered by a memory request (PCIe 2.3.1.1 Byte Count rules)
  function automatic int unsigned req_bytes(int unsigned len_dw, logic [3:0] fbe, logic [3:0] lbe);
    int unsigned lead, trail;
    if (len_dw == 1) begin
      if (fbe == 4'b0000) return 1;          // zero-length read
      lead  = fbe[0] ? 0 : fbe[1] ? 1 : fbe[2] ? 2 : 3;
      trail = fbe[3] ? 0 : fbe[2] ? 1 : fbe[1] ? 2 : 3;
      return 4 - lead - trail;
    end
    lead  = fbe[0] ? 0 : fbe[1] ? 1 : fbe[2] ? 2 : 3;
    trail = lbe[3] ? 0 : lbe[2] ? 1 : lbe[1] ? 2 : 3;
    return len_dw * 4 - lead - trail;
  endfunction

  function automatic logic [1:0] first_byte(logic [3:0] fbe);
    return fbe[0] ? 2'd0 : fbe[1] ? 2'd1 : fbe[2] ? 2'd2 : fbe[3] ? 2'd3 : 2'd0;
  endfunction

endpackage
