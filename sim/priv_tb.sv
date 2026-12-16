`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0
// Check full-width SBI selectors, hart startup and distinct CSR banks.
module priv_tb;
    localparam N=26,BASE='h10,RFENCE='h52464e43,HSM='h48534d;
    reg clk=0,reset=1,start=0,fp_write=0;
    reg [4:0] h=0,fp_flags=0;
    reg [63:0] ticks=0;
    reg [31:0] pc='h80000000,ins=0,rs=0,instret=0;
    reg [31:0] a0=0,a1=0,a2=0,a6=0,a7=0,cause=0,tval=0;
    reg [2:0] action=0;
    wire [N-1:0] irq,wakeup;
    wire supervisor,allow_user,mxr,fp_on,done,illegal,pair,boot,halt,tx_valid,rx_take;
    wire [2:0] frm,fence;
    wire [31:0] satp,ret,nextpc,second,online;
    wire [7:0] tx_data;
    reg tx_ready=1,rx_valid=0;
    reg [7:0] rx_data='ha6;
    integer checks=0,i;
    always #3 clk=~clk;
    always @(posedge clk) ticks<=ticks+1;
    wire [4:0] peek_h=h;
    wire peek_fp_on;
    mc_priv #(.N(N)) dut(.*);
    always @(negedge clk)
        if(!reset && peek_fp_on!==fp_on) $fatal(1,"FS read port mismatch");
    task automatic launch(input [2:0] op);
        integer timeout;
        begin
            action=op; start=1;
            @(negedge clk); start=0;
            timeout=0;
            while(!done && timeout<12) begin
                @(negedge clk); timeout=timeout+1;
            end
            if(done!==1 || illegal!==0 || ((op!=0 && op!=2) && nextpc!==pc+4))
                $fatal(1,"priv timeout or unexpected trap op %d",op);
            checks=checks+1;
        end
    endtask
    task automatic sbi(input [31:0] ext,fn,arg0,arg1,expect_ret,expect_second,
                       input [2:0] expect_fence, input expect_boot);
        begin
            a7=ext; a6=fn; a0=arg0; a1=arg1;
            launch(3);
            if(ret!==expect_ret || second!==expect_second || pair!==(ext>8) ||
               fence!==expect_fence || boot!==expect_boot)
                $fatal(1,"SBI %h.%h arg=%h ret=%h value=%h fence=%d boot=%b",
                        ext,fn,arg0,ret,second,fence,boot);
        end
    endtask
    task automatic csr(input [11:0] addr,input wr,input [31:0] v,input [31:0] expected);
        begin
            rs=v; ins={addr,5'd0,wr ? 3'd1 : 3'd2,5'd1,7'h73}; launch(1);
            if(ret!==expected) $fatal(1,"hart %d CSR %h returned %h, expected %h",h,addr,ret,expected);
        end
    endtask
    initial begin
        repeat(4) @(negedge clk);
        reset=0; repeat(34) @(negedge clk);
        sbi(BASE,0,0,0,0,2,0,0);
        sbi(BASE,1,0,0,0,'h4d43,0,0);
        sbi(BASE,3,HSM,0,0,1,0,0);
        sbi(BASE,3,'h10000010,0,0,0,0,0);
        sbi(2,0,0,0,-1,0,0,0);
        rx_valid=1; sbi(2,0,0,0,'ha6,0,0,0); rx_valid=0;
        sbi(RFENCE,0,0,0,0,0,4,0);
        sbi(RFENCE,1,0,0,0,0,3,0);
        sbi(RFENCE,2,0,0,0,0,3,0);
        sbi(HSM,0,N,'h80400000,-3,0,0,0);
        sbi(HSM,0,1,'h80400002,-3,0,0,0);
        sbi(HSM,0,1,'h90400000,-3,0,0,0);
        for(i=3;i<32;i=i+1) begin
            sbi(BASE,32'd1<<i,0,0,-2,0,0,0);
            sbi(HSM^(32'd1<<i),0,1,'h80400000,-2,0,0,0);
            sbi(RFENCE,(32'd1<<i)|1,0,0,-2,0,0,0);
        end
        for(i=1;i<N;i=i+1) begin
            sbi(HSM,2,i,0,0,1,0,0);
            sbi(HSM,0,i,'h80400000,0,0,0,1);
            sbi(HSM,2,i,0,0,0,0,0);
            sbi(HSM,0,i,'h80400000,-6,0,0,0);
        end
        if(online!==((32'd1<<N)-1)) $fatal(1,"online mask");
        for(i=0;i<N;i=i+1) begin
            h=i;
            csr('h100,1,'h2000,0);
            csr('h003,1,((i%5)<<5),0);
            fp_flags=i; fp_write=1; launch(4);
            fp_flags=1; fp_write=0; launch(4);
        end
        for(i=N-1;i>=0;i=i-1) begin
            h=i;
            csr('h003,0,0,((i%5)<<5)|i|1);
            csr('h100,0,0,'h80006000);
        end
        // Direct and vectored traps, including a carry through the low
        // bits of the base and simultaneous SSIP and timer requests.
        for(i=0;i<N;i=i+1) begin
            h=i;
            pc='h80400000+i*4;
            csr('h105,1,'h80000ffd+i*4096,0);
            csr('h104,1,'h22,0);
            sbi(0,0,0,0,0,0,0,0);
            repeat(38) @(negedge clk);
            if(wakeup[i]!==1) $fatal(1,"timer request not seen");
            cause='hffffffff;
            launch(0);
            if(nextpc!=='h80001010+i*4096) $fatal(1,"timer vector %h",nextpc);
            csr('h142,0,0,'h80000005);
            launch(2);
            if(nextpc!==pc) $fatal(1,"timer SRET");
            csr('h144,1,2,32);
            csr('h144,0,0,34);
            launch(0);
            if(nextpc!=='h80001000+i*4096) $fatal(1,"software vector %h",nextpc);
            csr('h142,0,0,'h80000001);
            launch(2);
            if(nextpc!==pc) $fatal(1,"software SRET");
            cause=13;
            launch(0);
            if(nextpc!=='h80000ffc+i*4096) $fatal(1,"exception vector %h",nextpc);
            csr('h105,1,'h80000ffc+i*4096,'h80000ffd+i*4096);
            cause='hffffffff;
            launch(0);
            if(nextpc!=='h80000ffc+i*4096) $fatal(1,"direct interrupt %h",nextpc);
        end
        $display("SBI, per-hart FCSR and trap vectors PASS %0d transactions",checks);
        $finish;
    end
endmodule
