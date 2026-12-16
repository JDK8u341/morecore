// The DSP48E1 second-stage ALU can subtract or compute AND/OR/XOR.
// No multiply ports are taken from the independent RV32M datapath.
// Inputs are already forwarded in X. A single register delivers the
// chosen result to M, maintaining both latency and issue rate.
module mc_logic(
    input wire clk,
    input wire [31:0] a,b,
    input wire [2:0] op,
    output wire [31:0] value,
    output wire lt
);
    // RV32 ALU funct3. Core maps branches to 010 or 011.
    wire [32:0] x={b[31] && !op[0],b};
    wire [32:0] z={a[31] && !op[0],a};
    wire [47:0] p;
`ifdef SYNTHESIS
    // UG479 tables 2-7 through 2-10 and 2-13. Z=C, X=A:B, Y=0 or -1.
    wire [3:0] alu=op[2] ? (op[1] ? 4'b1100 : 4'b0100) : 4'b0011;
    wire [6:0] mode={3'b011,op==3'b110,3'b011};
    DSP48E1 #(.AREG(0),.BREG(0),.ACASCREG(0),.BCASCREG(0),.CREG(0),
        .PREG(1),.MREG(0),.DREG(0),.ADREG(0),.USE_MULT("NONE"),
        .USE_DPORT("FALSE"),.INMODEREG(0),.ALUMODEREG(0),.OPMODEREG(0),
        .CARRYINREG(0),.CARRYINSELREG(0)) dsp(
        .CLK(clk),.A({15'b0,x[32:18]}),.B(x[17:0]),.C({15'b0,z}),.D(25'b0),
        .ALUMODE(alu),.OPMODE(mode),.INMODE(5'd0),.P(p),
        .CEA1(1'b0),.CEA2(1'b0),.CEB1(1'b0),.CEB2(1'b0),.CEC(1'b0),
        .CECTRL(1'b0),.CEINMODE(1'b0),.CEALUMODE(1'b0),.CEM(1'b0),
        .CEAD(1'b0),.CED(1'b0),.CECARRYIN(1'b0),.CEP(1'b1),
        .RSTA(1'b0),.RSTB(1'b0),.RSTC(1'b0),.RSTD(1'b0),.RSTM(1'b0),
        .RSTCTRL(1'b0),.RSTINMODE(1'b0),.RSTALUMODE(1'b0),.RSTP(1'b0),
        .RSTALLCARRYIN(1'b0),.CARRYIN(1'b0),.CARRYINSEL(3'b0),
        .ACIN(30'd0),.BCIN(18'd0),.PCIN(48'd0),.CARRYCASCIN(1'b0),.MULTSIGNIN(1'b0));
`else
    reg [32:0] q;
    always @(posedge clk) begin
        case(op)
            4,5: q<=x^z;
            6: q<=x|z;
            7: q<=x&z;
            default: q<=z-x;
        endcase
    end
    assign p={15'd0,q};
`endif
    assign value=p[31:0];
    assign lt=p[32];
endmodule
