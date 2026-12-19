// SPDX-License-Identifier: Apache-2.0
`timescale 1ns/1ps
module mul_tb;
    reg clk=0,enable=0;
    reg signed [32:0] a,b,held_a=0,held_b=0;
    wire [63:0] prod;
    reg signed [65:0] expected;
    reg dot=0,held_dot=0;
    reg signed [31:0] lo,hi;
    mc_mul unit(clk,enable,a,b,prod,dot);
    reg [32:0] edges[0:13];
    integer i,j,n=0,loops=30000;
    task advance(input [32:0] x,input [32:0] y,input en,input pair);
        begin
            a=x;b=y;enable=en;expected=held_a*held_b;
            dot=pair;
            lo=$signed(held_a[15:0])*$signed(held_b[15:0]);
            hi=$signed(held_a[31:16])*$signed(held_b[31:16]);
            #3;clk=1;#3;
            if(n>0 && held_dot && prod[31:0]!==lo+hi)
                $fatal(1,"dot16 n=%0d a=%h b=%h got=%h need=%h",n,held_a,held_b,prod[31:0],lo+hi);
            if(n>0 && !held_dot && prod!==expected[63:0])
                $fatal(1,"mul n=%0d a=%h b=%h got=%h need=%h",n,held_a,held_b,prod,expected[63:0]);
            if(en) begin held_a=x;held_b=y;held_dot=pair;end
            n=n+1;clk=0;
        end
    endtask
    initial begin
        if(!$value$plusargs("count=%d",loops)) loops=30000;
        #200;
        edges[0]=0;edges[1]=1;edges[2]=-1;edges[3]=33'h100000000;
        edges[4]=33'h0ffffffff;edges[5]=33'h080000000;edges[6]=33'h180000000;
        edges[7]=33'h00001ffff;edges[8]=33'h000020000;edges[9]=33'h1fffe0000;
        edges[10]=33'h07fffffff;edges[11]=33'h0aaaa5555;edges[12]=33'h15555aaaa;edges[13]=33'h1fffdffff;
        for(i=0;i<14;i=i+1) for(j=0;j<14;j=j+1) begin
            advance(edges[i],edges[j],1,0);
            advance(edges[i],edges[j],1,1);
        end
        advance(33'h080008000,33'h080008000,1,1);
        advance(33'h07fff8000,33'h080007fff,1,1);
        for(i=0;i<loops;i=i+1) advance({$urandom,$urandom},{$urandom,$urandom},$urandom_range(7)!=0,$urandom_range(3)==0);
        advance(0,0,0,0);
        $display("DSP multiply and dot16 PASS %0d comparisons",n-1);
        $finish;
    end
endmodule
