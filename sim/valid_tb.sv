// SPDX-License-Identifier: Apache-2.0
`timescale 1ns/1ps
module valid_tb;
    reg clk=0,clear=1,set=0;
    reg [5:0] read_index=0,write_index=0;
    wire hit0,hit1,second,unused;
    mc_valid64 single_port(.hit1(unused),.*);
    mc_valid64 #(.DUAL(1)) both(.hit0(second),.read_index({read_index[5:1],1'b0}),.*);
    always #2 clk=~clk;
    reg [63:0] model;
    integer i,k,delay=0,installs=0,flushes=0,restarts=0;
    always @(posedge clk)
        if(clear) model<=0;
        else if(set) model[write_index]<=1;
    initial begin
        for(i=0;i<250000;i=i+1) begin
            @(negedge clk);
            if(clear) begin
                if(delay>0) restarts=restarts+1;
                delay=16;flushes=flushes+1;
            end else if(delay>0) delay=delay-1;
            else if(set) installs=installs+1;
            // Include the most recently written index, both translation
            // ways and three other asynchronous reads on the same edge.
            for(k=0;k<4;k=k+1) begin
                read_index=k==0 ? write_index : $random;
                #0.1;
                if({unused,hit0,second,hit1}!=={1'b0,model[read_index],
                   model[{read_index[5:1],1'b0}],model[{read_index[5:1],1'b1}]})
                    $fatal(1,"valid map at %d",i);
            end
            write_index=$random;
            clear=($urandom%47)==0;
            set=!clear && !delay && ($random&1);
            if(i<1024) begin
                read_index=i;
                write_index=i;
                clear=(i%160)==0;
                set=!clear && !delay;
            end
        end
        if(installs<60000 || flushes<4000 || restarts<1000) $fatal(1,"coverage");
        $display("VALID PASS 1000000 comparisons, cycles %d fills %d clears %d overlaps %d",i,installs,flushes,restarts);
        $finish;
    end
endmodule
