`timescale 1ns/1ps
module valid_tb;
    reg clk=0,clear=1,put=0;
    reg [5:0] wa=0,ra=0;
    wire hit,even_hit,odd_hit;
    reg [63:0] gold;
    integer i,j;
    always #2 clk=~clk;
    mc_valid64 iv(clk,clear,put,wa,ra,hit,);
    mc_valid64 #(.DUAL(1)) dv(clk,clear,put,wa,{ra[5:1],1'b0},even_hit,odd_hit);
    always @(posedge clk)
        if(clear) gold<=0;
        else if(put) gold[wa]<=1;
    initial begin
        for(i=0;i<50000;i=i+1) begin
            @(negedge clk);
            for(j=0;j<4;j=j+1) begin
                ra=j==0 ? wa : $urandom;
                #0.1;
                if(hit!==gold[ra] || even_hit!==gold[{ra[5:1],1'b0}] ||
                   odd_hit!==gold[{ra[5:1],1'b1}]) $fatal(1,"valid vector mismatch");
            end
            wa=$urandom;
            clear=$urandom_range(0,41)==0;
            put=$urandom;
        end
        $display("I-cache/DTLB valid vectors PASS 200000 indexed comparisons");
        $finish;
    end
endmodule
