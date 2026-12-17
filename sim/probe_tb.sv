// SPDX-License-Identifier: Apache-2.0
// Drive real core service cycles while a local lookup samples both ways.
// No other hart has permission to alter a tag between request and reply.
`timescale 1ns/1ps
module probe_tb;
    `include "link.svh"
    reg clk=0,reset=1;
    reg [4:0] cmd=IDLE;
    reg [9:0] idx=0;
    reg [31:0] din=0,lookup=0;
    reg [32:0] translation=0;
    reg writing=0;
    wire dirty;
    always #3 clk=~clk;
    mc_core dut(.clk(clk),.reset(reset),.irq(1'b0),.cmd(cmd),.idx(idx),
        .din(din),.div_ack(1'b0),.dirty(dirty));
    localparam [15:0] A=16'h0001,B=16'h8001,C=16'h0003;
    integer cases=0,retries=0,writebacks=0,kept=0;
    task automatic exercise(input [5:0] s,input [1:0] a,input [1:0] b,
        input [15:0] target,input [4:0] op,input other,input way,input store);
        reg [5:0] local_set;
        reg [1:0] state;
        reg match_a,match_b,drop_a,drop_b,retry,wb,hit;
        begin
            local_set=other ? ~s : s;
            dut.dtag0[s]={a,A};
            dut.dtag1[s]={b,B};
            if(other) begin
                dut.dtag0[local_set]={2'b11,A};
                dut.dtag1[local_set]={2'b11,B};
            end
            lookup={20'd0,local_set,6'd12};
            translation={17'h1,way ? B : A};
            writing=store;
            cmd=op; idx={s,4'd3}; din={16'd0,target};
            match_a=a[1] && target==A;
            match_b=b[1] && target==B;
            drop_a=match_a && (a[0] || op==PROBE_X);
            drop_b=match_b && (b[0] || op==PROBE_X);
            retry=!other && (drop_a || drop_b);
            wb=(drop_a && a[0]) || (drop_b && b[0]);
            state=other ? 2'b11 : way ? b : a;
            hit=state[1] && (!store || state[0]) && !retry;
            @(negedge clk);
            // The shared service port is already presenting unrelated data.
            cmd=IDLE; idx=~idx; din=~din;
            @(negedge clk);
            if(dut.conflict!==retry || dirty!==wb || dut.hit!==hit ||
               dut.dtag0[s][17] !== (a[1] && !drop_a) ||
               dut.dtag1[s][17] !== (b[1] && !drop_b) ||
               (!drop_a && dut.dtag0[s]!=={a,A}) ||
               (!drop_b && dut.dtag1[s]!=={b,B}) ||
               dut.oldpage!==(wb ? target : 16'b0))
                $fatal(1,"set=%d a=%b b=%b target=%h op=%d other=%b way=%b store=%b retry=%b/%b dirty=%b/%b hit=%b/%b",
                       s,a,b,target,op,other,way,store,dut.conflict,retry,dirty,wb,dut.hit,hit);
            if(other && (dut.dtag0[local_set]!=={2'b11,A} || dut.dtag1[local_set]!=={2'b11,B}))
                $fatal(1,"different set changed");
            cases=cases+1;
            if(retry) retries=retries+1;
            if(wb) writebacks=writebacks+1;
            if(hit && !other) kept=kept+1;
            @(negedge clk);
            if(dut.conflict!==0) $fatal(1,"retry persisted after IDLE");
        end
    endtask
    integer s,ab,t,flags;
    initial begin
        force dut.ma=lookup;
        force dut.te0=translation;
        force dut.tm0=1'b1;
        force dut.tm1=1'b0;
        force dut.mstore=writing;
        repeat(4) @(negedge clk);
        reset=0;
        repeat(20) @(negedge clk);
        for(s=0;s<64;s=s+1)
          for(ab=0;ab<16;ab=ab+1)
            for(t=0;t<3;t=t+1)
              for(flags=0;flags<16;flags=flags+1)
                exercise(s[5:0],ab[1:0],ab[3:2],t==0?A:t==1?B:C,
                    flags[0]?PROBE_X:PROBE_S,flags[1],flags[2],flags[3]);
        $display("PROBE PORT PASS %0d cases, %0d retries, %0d writebacks, %0d same-set hits retained",
                 cases,retries,writebacks,kept);
        $finish;
    end
endmodule
