// SPDX-License-Identifier: Apache-2.0
// Split each signed operand into an unsigned 17-bit low digit and
// a signed 16-bit high digit. The cascade passes full partial sums or
// arithmetic right shifts by 17. The final two product bits are unused.
`ifdef SYNTHESIS
module mc_mul_digit #(
    parameter [2:0] Z=0, parameter integer MR=0,PR=0,XW=18
)(
    input wire clk,enable,
    input wire signed [XW-1:0] x,
    input wire signed [17:0] y,
    input wire [47:0] from_prev,
    output wire [47:0] result,to_next
);
    DSP48E1 #(.AREG(1),.BREG(1),.ACASCREG(1),.BCASCREG(1),.CREG(0),
        .PREG(PR),.MREG(MR),.DREG(0),.ADREG(0),.USE_MULT("MULTIPLY"),
        .USE_DPORT("FALSE"),.INMODEREG(0),.ALUMODEREG(0),.OPMODEREG(0),
        .CARRYINREG(0),.CARRYINSELREG(0)) dsp(
        .CLK(clk),.A({{(30-XW){x[XW-1]}},x}),.B(y),.C(48'b0),.D(25'b0),
        .ALUMODE(4'd0),.OPMODE({Z,4'b0101}),.INMODE(5'd0),
        .P(result),.PCIN(from_prev),.PCOUT(to_next),
        .CEA1(1'b0),.CEA2(enable),.CEB1(1'b0),.CEB2(enable),.CEC(1'b0),
        .CECTRL(1'b0),.CEINMODE(1'b0),.CEALUMODE(1'b0),.CEM(1'b1),
        .CEAD(1'b0),.CED(1'b0),.CECARRYIN(1'b0),.CEP(1'b1),
        .RSTA(1'b0),.RSTB(1'b0),.RSTC(1'b0),.RSTD(1'b0),.RSTM(1'b0),
        .RSTCTRL(1'b0),.RSTINMODE(1'b0),.RSTALUMODE(1'b0),.RSTP(1'b0),
        .RSTALLCARRYIN(1'b0),.CARRYIN(1'b0),.CARRYINSEL(3'b0),
        .ACIN(30'd0),.BCIN(18'd0),.CARRYCASCIN(1'b0),.MULTSIGNIN(1'b0));
endmodule
`endif

module mc_mul(
    input wire clk,enable,
    input wire signed [32:0] a,b,
    output wire [63:0] prod
);
`ifdef SYNTHESIS
    wire [47:0] p0,p2,p3,c0,c1,c2;
    wire [17:0] al={1'b0,a[16:0]},bl={1'b0,b[16:0]};
    wire [17:0] ah={{2{a[32]}},a[32:17]},bh={{2{b[32]}},b[32:17]};
    reg [16:0] low;
    // First pair computes (AH:AL) * BL. Only its low digit leaves the DSP chain.
    mc_mul_digit m0(clk,enable,al,bl,48'd0,p0,c0);
    mc_mul_digit #(.Z(5),.PR(1)) m1(clk,enable,ah,bl,c0,,c1);
    always @(posedge clk) low<=p0[16:0];
    // The product registers align these two partials with the first pair.
    mc_mul_digit #(.Z(1),.MR(1)) m2(clk,enable,al,bh,c1,p2,c2);
    mc_mul_digit #(.Z(5),.MR(1)) m3(clk,enable,ah,bh,c2,p3,);
    assign prod={p3[29:0],p2[16:0],low};
`else
    reg signed [32:0] mx,my;
    reg signed [65:0] product;
    always @(posedge clk) begin
        if(enable) begin mx<=a; my<=b; end
        product<=mx*my;
    end
    assign prod=product[63:0];
`endif
endmodule
