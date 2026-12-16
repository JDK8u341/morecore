`timescale 1ns/1ps
// An eight-hart group writing results into idle service slots. Saturate
// it with independent operations, including long periods of backpressure.
module div_tb;
    localparam COUNT=4096;
    reg clk=0,reset=1,grant=0;
    reg [7:0] pending=0;
    reg [527:0] operands=0;
    wire [7:0] reply;
    wire [31:0] result;
    reg [31:0] want[0:7];
    reg [7:0] releasing,hold_mask,bubble;
    reg [31:0] hold_data;
    integer issued[0:7],done[0:7],age[0:7];
    integer i,cycles=0,n=0,blocked=0,limit=0,max_wait=0;
    reg [31:0] a,b;
    reg [1:0] mode;
    always #3 clk=~clk;
    mc_cluster_div dut(.*);
    function automatic [31:0] calc(input [1:0] op,input [31:0] x,y);
        if(y==0) calc=op[1] ? x : '1;
        else case(op)
            0: calc=$signed(x)/$signed(y);
            1: calc=x/y;
            2: calc=$signed(x)%$signed(y);
            3: calc=x%y;
        endcase
    endfunction
    initial begin
        releasing=0; hold_mask=0;
        for(i=0;i<8;i=i+1) begin issued[i]=0; done[i]=0; age[i]=0; end
        // Keep reset asserted through the UNISIM global startup interval.
        repeat(32) @(negedge clk);
        reset=0;
        while(n<8*COUNT) begin
            @(negedge clk);
            cycles=cycles+1;
            if(cycles>3000000) $fatal(1,"no progress");
            // A locally registered ack takes an extra edge to release the request.
            bubble=releasing;
            pending=pending & ~releasing;
            releasing=0;
            grant=cycles%137>=47 && $urandom_range(0,2)==0;
            if(hold_mask!=0 && (reply!==hold_mask || result!==hold_data))
                $fatal(1,"result changed while blocked");
            if((reply & (reply-1'b1))!=0 || (reply & ~pending)!=0)
                $fatal(1,"invalid reply %h with requests %h",reply,pending);
            hold_mask=grant ? 0 : reply;
            hold_data=result;
            if(reply!=0 && !grant) blocked=blocked+1;
            for(i=0;i<8;i=i+1) begin
                if(reply[i] && grant) begin
                    if(result!==want[i]) $fatal(1,"lane=%0d got=%h expected=%h",i,result,want[i]);
                    if(age[i]>max_wait) max_wait=age[i];
                    done[i]=done[i]+1;
                    n=n+1;
                    releasing[i]=1;
                end
                if(pending[i]) begin
                    age[i]=age[i]+1;
                    if(age[i]>1500) $fatal(1,"starvation on lane %0d",i);
                end else if(!bubble[i] && issued[i]<COUNT && ($urandom_range(0,1) || issued[i]<32)) begin
                    a=$urandom;
                    b=$urandom;
                    mode=issued[i]%4;
                    case(issued[i]%32)
                        0,1,2,3: b=0;
                        4,5,6,7: begin a=32'h80000000; b=32'hffffffff; end
                        8,9,10,11: begin a=a & 15; b=b & 7; end
                        12,13,14,15: begin a=(a & 16'hffff); b=3; end
                        16,17,18,19: begin a=a & 8'hff; b=1; end
                        20,21,22,23: begin a=0; b=32'h80000000; end
                        default: ;
                    endcase
                    operands[66*i+:66]={mode,b,a};
                    want[i]=calc(mode,a,b);
                    age[i]=0;
                    issued[i]=issued[i]+1;
                    pending[i]=1;
                end
            end
        end
        for(i=0;i<8;i=i+1) if(done[i]!=COUNT) $fatal(1,"incomplete lane");
        if(blocked<1000) $fatal(1,"missing backpressure");
        $display("DIV group PASS operations=%0d blocked=%0d max_wait=%0d cycles=%0d",n,blocked,max_wait,cycles);
        $finish;
    end
endmodule
