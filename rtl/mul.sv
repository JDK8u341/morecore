// SPDX-License-Identifier: Apache-2.0
// Split each signed operand into an unsigned 17-bit low digit and
// a signed 16-bit high digit. The cascade passes full partial sums or
// arithmetic right shifts by 17. The final two product bits are unused.
`ifdef SYNTHESIS
module mc_mul_digit #(
    parameter [2:0] Z=0, parameter integer MR=0,PR=0,XW=18,PAIR=0,SHIFT_ONLY=0
)(
    input wire clk,enable,
    input wire signed [XW-1:0] x,
    input wire signed [17:0] y,
    input wire [47:0] from_prev,
    output wire [47:0] result,to_next,
    input wire pair,
    input wire [15:0] upper
);
    // The second digit selects B[16:0] or signed B[31:16] inside
    // the DSP. The two pre-adder gates never pass A and D together.
    wire select_d=PAIR!=0 && pair;
    wire [2:0] source_z=select_d ? 3'd1 : Z;
    // The third digit's multiplier register adds one clock. In DOT16
    // mode just shift the previous sum, leaving bits 31:17 on the
    // same output pins as an ordinary multiply.
    wire [6:0] opmode=(SHIFT_ONLY!=0 && pair) ? 7'b1010000 : {source_z,4'b0101};
    localparam CONTROL=PAIR+SHIFT_ONLY;
    DSP48E1 #(.AREG(1),.BREG(1),.ACASCREG(1),.BCASCREG(1),.CREG(0),
        .PREG(PR),.MREG(MR),.DREG(PAIR),.ADREG(0),.USE_MULT("MULTIPLY"),
        .USE_DPORT(PAIR!=0 ? "TRUE" : "FALSE"),.INMODEREG(PAIR),.ALUMODEREG(0),.OPMODEREG(CONTROL),
        .CARRYINREG(0),.CARRYINSELREG(0)) dsp(
        .CLK(clk),.A({{(30-XW){x[XW-1]}},x}),.B(y),.C(48'b0),.D({{9{upper[15]}},upper}),
        .ALUMODE(4'd0),.OPMODE(opmode),.INMODE({2'b00,select_d,select_d,1'b0}),
        .P(result),.PCIN(from_prev),.PCOUT(to_next),
        .CEA1(1'b0),.CEA2(enable),.CEB1(1'b0),.CEB2(enable),.CEC(1'b0),
        .CECTRL(SHIFT_ONLY!=0 || (PAIR!=0 && enable)),.CEINMODE(PAIR!=0 && enable),.CEALUMODE(1'b0),.CEM(1'b1),
        .CEAD(1'b0),.CED(PAIR!=0 && enable),.CECARRYIN(1'b0),.CEP(1'b1),
        .RSTA(1'b0),.RSTB(1'b0),.RSTC(1'b0),.RSTD(1'b0),.RSTM(1'b0),
        .RSTCTRL(1'b0),.RSTINMODE(1'b0),.RSTALUMODE(1'b0),.RSTP(1'b0),
        .RSTALLCARRYIN(1'b0),.CARRYIN(1'b0),.CARRYINSEL(3'b0),
        .ACIN(30'd0),.BCIN(18'd0),.CARRYCASCIN(1'b0),.MULTSIGNIN(1'b0));
endmodule
`endif

module mc_mul #(parameter integer DOT16=1)(
    input wire clk,enable,
    input wire signed [32:0] a,b,
    output wire [63:0] prod,
    input wire dot
);
`ifdef SYNTHESIS
    wire [47:0] p0,p1,p2,p3,c0,c1,c2;
    wire [17:0] al={1'b0,a[16:0]},bl={1'b0,b[16:0]};
    wire [17:0] ah={{2{a[32]}},a[32:17]},bh={{2{b[32]}},b[32:17]};
    // For a two-lane signed dot product, use the same two DSPs
    // without the 17-bit carry shift: lo*lo + hi*hi modulo 2^32.
    // Neither the normal MULH paths nor the FPU change their radix.
    wire [17:0] x0=dot ? {{2{a[15]}},a[15:0]} : al;
    wire [17:0] y0=dot ? {{2{b[15]}},b[15:0]} : bl;
    wire [17:0] x1=dot ? {{2{a[31]}},a[31:16]} : ah;
    reg mdot,tdot;
    reg [16:0] low;
    // First pair computes (AH:AL) * BL. Only its low digit leaves the DSP chain.
    mc_mul_digit m0(clk,enable,x0,y0,48'd0,p0,c0,1'b0,16'd0);
    mc_mul_digit #(.Z(5),.PR(1),.PAIR(DOT16)) m1(clk,enable,bl,x1,c0,p1,c1,dot,b[31:16]);
    always @(posedge clk) begin
        low<=p0[16:0];
        if(enable) mdot<=dot;
        tdot<=mdot;
    end
    // The product registers align these two partials with the first pair.
    mc_mul_digit #(.Z(1),.MR(1),.SHIFT_ONLY(DOT16)) m2(clk,enable,al,bh,c1,p2,c2,mdot,16'd0);
    mc_mul_digit #(.Z(5),.MR(1)) m3(clk,enable,ah,bh,c2,p3,,1'b0,16'd0);
    assign prod[63:32]={p3[29:0],p2[16:15]};
    assign prod[31:0]={p2[14:0],tdot ? p1[16:0] : low};
`else
    reg signed [32:0] mx,my;
    reg mdot;
    reg signed [65:0] product;
    wire signed [31:0] lo=$signed(mx[15:0])*$signed(my[15:0]);
    wire signed [31:0] hi=$signed(mx[31:16])*$signed(my[31:16]);
    always @(posedge clk) begin
        if(enable) begin mx<=a; my<=b; mdot<=dot; end
        product<=mdot ? $signed({34'b0,lo+hi}) : mx*my;
    end
    assign prod=product[63:0];
`endif
endmodule
