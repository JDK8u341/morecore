// SPDX-License-Identifier: Apache-2.0
// Radix-two restoring division. Skip leading zero quotient bits even
// when the dividend is large. The radix and the worst-case latency
// remain unchanged. A prepared comparison handles quotients 0 and 1.
module mc_div(
    input wire clk,reset,start,
    input wire [31:0] a,b,
    input wire [1:0] op,
    output reg done,
    output wire [31:0] result
);
    reg [31:0] quot,rem;
    reg negative,want_rem,prepare,unity;
    reg [5:0] steps;
    wire [31:0] dividend,divisor;
    mc_add left(.clk(clk),.en(start),.a(32'd0),.b(a),.sub(!op[0] && a[31]),.value(dividend));
    mc_add right(.clk(clk),.en(start),.a(32'd0),.b(b),.sub(!op[0] && b[31]),.value(divisor));
    // A divisor of magnitude one only needs sign restoration. This
    // also handles the signed minimum divided by -1, modulo 2^32.
    wire [31:0] magnitude=unity ? (want_rem ? 32'd0 : dividend) : (want_rem ? rem : quot);
    mc_add finish(.clk(clk),.en(steps==1),.a(32'd0),.b(magnitude),
                  .sub(negative),.value(result));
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
            negative<=!op[0] && (op[1] ? a[31] : ((a[31]^b[31]) && b!=0));
            prepare<=1;
        end else if(prepare) begin
            prepare<=0; unity<=divisor==1;
            if(divisor==1) steps<=1;
            else if(divisor==0) begin rem<=dividend; quot<='1; steps<=1; end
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
