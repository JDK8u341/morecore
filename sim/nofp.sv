// Integer-only simulation harness. Never included in hardware builds.
module mc_fpu(
    input wire clk,reset,start,preview,preview_dbl,
    input wire [31:0] ins,integer_in,
    input wire [63:0] a,b,c,
    input wire [2:0] frm,
    output wire done,illegal,to_int,
    output wire [63:0] value,
    output wire [4:0] flags
);
    assign done=start;
    assign illegal=1;
    assign to_int=0;
    assign value=0;
    assign flags=0;
endmodule
