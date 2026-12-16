// SPDX-License-Identifier: Apache-2.0
// Radix-two restoring division. Skip leading zero quotient bits even
// when the dividend is large. The radix and the worst-case latency
// remain unchanged. A prepared comparison handles quotients 0 and 1.
module mc_div(
    input wire clk,reset,start,
    input wire [31:0] a,b,a_hi,b_hi,
    input wire upper,
    input wire [1:0] op,
    output reg done,
    output wire finishing,
    output wire [31:0] result
);
    reg [31:0] quot,rem;
    reg negative,want_rem,prepare;
    reg [5:0] steps;
    wire [31:0] dividend,divisor;
    // Accept the two half-cluster operand buses directly. Separate
    // the sign controls from the full data muxes.
    wire a_negative=!op[0] && (upper ? a_hi[31] : a[31]);
    wire b_negative=!op[0] && (upper ? b_hi[31] : b[31]);
    assign finishing=steps==1;
    mc_signed_select right(.clk(clk),.en(start),.a(b),.b(b_hi),
        .pick_b(upper),.negate(b_negative),.value(divisor));
    mc_signed_select left(.clk(clk),.en(start),.a(a),.b(a_hi),
        .pick_b(upper),.negate(a_negative),.value(dividend));
    mc_signed_select finish(.clk(clk),.en(finishing),.a(quot),.b(rem),
        .pick_b(want_rem),.negate(negative),.value(result));
    wire [32:0] trial=(prepare ? {1'b0,dividend} : {rem,quot[31]})-{1'b0,divisor};
    // Quotient < 2^k whenever dividend < 2^k, or divisor >= 2^(32-k).
    // The skipped prefix is the initial remainder, not generally zero.
    wire take4=!(|dividend[31:4]) || |divisor[31:28];
    wire take8=!(|dividend[31:8]) || |divisor[31:24];
    wire take16=!(|dividend[31:16]) || |divisor[31:16];
    wire take24=!(|dividend[31:24]) || |divisor[31:8];
    always @(posedge clk) begin
        done<=0;
        if(reset) begin steps<=0; prepare<=0; end
        else if(start) begin
            want_rem<=op[1];
            negative<=a_negative ^ (b_negative && !op[1]);
            prepare<=1;
        end else if(prepare) begin
            prepare<=0;
            // Covers the signed minimum divided by -1 modulo 2^32.
            if(divisor==1) begin rem<=0; quot<=dividend; steps<=1; end
            else if(divisor==0) begin
                rem<=dividend; quot<='1; steps<=1;
                if(!want_rem) negative<=0;
            end
            // A < 2*B covers both quotient 0 and quotient 1. Only
            // the low quotient bit depends on the subtractor carry.
            else if({1'b0,dividend[31:1]}<divisor) begin
                rem<=trial[32] ? dividend : trial[31:0];
                quot<={31'b0,!trial[32]}; steps<=1;
            end
            else if(take4) begin rem<=dividend>>4; quot<=dividend<<28; steps<=5; end
            else if(take8) begin rem<=dividend>>8; quot<=dividend<<24; steps<=9; end
            else if(take16) begin rem<=dividend>>16; quot<=dividend<<16; steps<=17; end
            else if(take24) begin rem<=dividend>>24; quot<=dividend<<8; steps<=25; end
            else begin rem<=0; quot<=dividend; steps<=33; end
        end else if(steps!=0) begin
            steps<=steps-1;
            if(steps==1) done<=1;
            else begin
                rem<=trial[32] ? {rem[30:0],quot[31]} : trial[31:0];
                quot<={quot[30:0],!trial[32]};
            end
        end
    end
endmodule

module mc_signed_select(
    input wire clk,en,
    input wire [31:0] a,b,
    input wire pick_b,negate,
    output wire [31:0] value
);
`ifdef SYNTHESIS
    wire [47:0] p;
    // UG479 tables 2-7 to 2-10. X=A:B contains a. Z=C contains b.
    // -X uses Z-X with Z=0, and -Z uses -Z+X+CIN-1, X=0 and CIN=1.
    wire [6:0] mode=pick_b ? 7'b0110000 : 7'b0000011;
    wire [3:0] alu={2'b0,negate && !pick_b,negate};
    DSP48E1 #(.AREG(0),.BREG(0),.ACASCREG(0),.BCASCREG(0),.CREG(0),
        .PREG(1),.MREG(0),.DREG(0),.ADREG(0),.USE_MULT("NONE"),
        .USE_DPORT("FALSE"),.INMODEREG(0),.ALUMODEREG(0),.OPMODEREG(0),
        .CARRYINREG(0),.CARRYINSELREG(0)) dsp(
        .CLK(clk),.A({16'b0,a[31:18]}),.B(a[17:0]),.C({16'b0,b}),.D(25'b0),
        .ALUMODE(alu),.OPMODE(mode),.INMODE(5'd0),.P(p),
        .CEA1(1'b0),.CEA2(1'b0),.CEB1(1'b0),.CEB2(1'b0),.CEC(1'b0),
        .CECTRL(1'b0),.CEINMODE(1'b0),.CEALUMODE(1'b0),.CEM(1'b0),
        .CEAD(1'b0),.CED(1'b0),.CECARRYIN(1'b0),.CEP(en),
        .RSTA(1'b0),.RSTB(1'b0),.RSTC(1'b0),.RSTD(1'b0),.RSTM(1'b0),
        .RSTCTRL(1'b0),.RSTINMODE(1'b0),.RSTALUMODE(1'b0),.RSTP(1'b0),
        .RSTALLCARRYIN(1'b0),.CARRYIN(negate && pick_b),.CARRYINSEL(3'b0),
        .ACIN(30'd0),.BCIN(18'd0),.PCIN(48'd0),.CARRYCASCIN(1'b0),.MULTSIGNIN(1'b0));
    assign value=p[31:0];
`else
    reg [31:0] q;
    wire [31:0] selected=pick_b ? b : a;
    always @(posedge clk) if(en) q<=negate ? -selected : selected;
    assign value=q;
`endif
endmodule
