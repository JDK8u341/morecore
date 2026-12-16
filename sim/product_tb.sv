// SPDX-License-Identifier: Apache-2.0
`timescale 1ns/1ps
module product_tb;
    reg clk=0;
    reg [52:0] a,b;
    wire [105:0] p;
    mc_product dut(clk,a,b,p);
    reg [105:0] expected[0:5];
    reg [52:0] edges[0:27];
    integer i,j,k,n=0,loops;
    task advance(input [52:0] x,input [52:0] y);
        begin
            a=x; b=y;
            for(k=5;k>0;k=k-1) expected[k]=expected[k-1];
            expected[0]=x*y;
            #3;clk=1;#3;
            if(n>=5 && p!==expected[5])
                $fatal(1,"product cycle=%0d got=%h expected=%h",n,p,expected[5]);
            n=n+1;clk=0;
        end
    endtask
    initial begin
        if(!$value$plusargs("count=%d",loops)) loops=30000;
        #200;
        edges[0]=0; edges[1]=1; edges[2]=-1; edges[3]=53'h15555555555555;
        for(i=0;i<8;i=i+1) begin
            case(i)
                0:k=17; 1:k=18; 2:k=23; 3:k=29;
                4:k=34; 5:k=36; 6:k=51; default:k=52;
            endcase
            edges[4+i*3]=(53'd1<<k)-1;
            edges[5+i*3]=53'd1<<k;
            edges[6+i*3]=(53'd1<<k)+1;
        end
        for(i=0;i<28;i=i+1) for(j=0;j<28;j=j+1) advance(edges[i],edges[j]);
        for(i=0;i<loops;i=i+1) advance({$urandom,$urandom},{$urandom,$urandom});
        repeat(5) advance(0,0);
        $display("Exact significand product PASS %0d comparisons",n-5);
        $finish;
    end
endmodule
