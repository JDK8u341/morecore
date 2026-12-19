`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0
// Check full-width SBI selectors, hart startup and distinct CSR banks.
module priv_tb;
    localparam N=26,BASE='h10,RFENCE='h52464e43,HSM='h48534d;
    reg clk=0,reset=1,start=0,fp_write=0;
`ifdef MC_HP0
    reg host_event=0;
`endif
    reg [4:0] h=0,fp_flags=0;
    reg [63:0] ticks=0;
    reg [31:0] pc='h80000000,ins=0,rs=0,instret=0;
    reg [31:0] a0=0,a1=0,a2=0,a6=0,a7=0,cause=0,tval=0;
    reg [2:0] action=0;
    wire [N-1:0] irq,wakeup,fence_harts;
    wire supervisor,allow_user,mxr,fp_on,done,illegal,pair,boot,halt,tx_valid,rx_take;
    wire [2:0] frm,fence;
    wire [31:0] satp,ret,nextpc,second,online;
    wire [7:0] tx_data;
    wire [10:0] tx_dropped;
    integer tx_cycles=0,tx_accepted=0;
    always @(posedge clk) if(!reset && tx_valid) begin
        if(tx_data!==a0[7:0]) $fatal(1,"TX data changed while waiting");
        tx_cycles<=tx_cycles+1;
        if(tx_ready) tx_accepted<=tx_accepted+1;
    end
    reg tx_ready=1,rx_valid=0;
    reg [7:0] rx_data='ha6;
    integer checks=0,i;
    always #3 clk=~clk;
    always @(posedge clk) ticks<=ticks+1;
    wire [4:0] peek_h=h;
    wire peek_fp_on;
`ifdef MC_PL_I2C
    wire [1:0] i2c_in,i2c_float;
    tri1 pl_scl,pl_sda;
    reg hold_scl=0,hold_sda=0;
    assign pl_scl=hold_scl ? 1'b0 : 1'bz;
    assign pl_sda=hold_sda ? 1'b0 : 1'bz;
    mc_i2c_pads pads(.clk(clk), .float_bus(i2c_float), .pins(i2c_in),
                     .pl_scl(pl_scl), .pl_sda(pl_sda));
`endif
    mc_priv #(.N(N),.PA(30)) dut(.*);
    always @(negedge clk)
        if(!reset && peek_fp_on!==fp_on) $fatal(1,"FS read port mismatch");
    task automatic launch(input [2:0] op);
        integer timeout;
        begin
            action=op; start=1;
            @(negedge clk); start=0;
            timeout=0;
            while(!done && timeout<((op==3 && a7==1) ? 8200 : 12)) begin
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
        sbi(1,0,'h47,0,0,0,0,0);
        if(tx_cycles!=1 || tx_accepted!=1 || tx_dropped!==0) $fatal(1,"normal TX");
        tx_ready=0;
        fork
            sbi(1,0,'h41,0,0,0,0,0);
            begin
                wait(tx_valid);
                repeat(8192) @(negedge clk);
                tx_ready=1;
            end
        join
        if(tx_cycles!=8193 || tx_accepted!=2 || tx_dropped!==0) $fatal(1,"last cycle TX");
        tx_ready=0;
        sbi(1,0,'h42,0,0,0,0,0);
        if(tx_cycles!=16385 || tx_accepted!=2 || tx_dropped!==1) $fatal(1,"bounded TX");
        h=25;
        sbi(BASE,0,0,0,0,2,0,0);
        for(i=0;i<2048;i=i+1) sbi(1,0,i,0,0,0,0,0);
        if(tx_cycles!=18433 || tx_dropped!==2047 || tx_accepted!=2) $fatal(1,"full FIFO storm");
        tx_ready=1;
        sbi(1,0,'h43,0,0,0,0,0);
        if(tx_cycles!=18434 || tx_accepted!=3 || tx_dropped!==2047) $fatal(1,"recovery TX");
        tx_ready=0;
        sbi(1,0,'h44,0,0,0,0,0);
        if(tx_cycles!=26626 || tx_dropped!==2047) $fatal(1,"TX budget did not rearm");
        h=0; reset=1; repeat(4) @(negedge clk);
        tx_ready=1; reset=0; repeat(34) @(negedge clk);
        if(tx_dropped!==0) $fatal(1,"TX drops not reset");
        $display("SBI TX PASS last cycle handshake, timeout, saturation, recovery, reset");
        sbi(BASE,0,0,0,0,2,0,0);
        sbi(BASE,1,0,0,0,'h4d43,0,0);
        sbi(BASE,3,HSM,0,0,1,0,0);
        sbi(BASE,3,'h10000010,0,0,0,0,0);
        sbi(2,0,0,0,-1,0,0,0);
        rx_valid=1; sbi(2,0,0,0,'ha6,0,0,0); rx_valid=0;
        sbi(RFENCE,0,0,0,0,0,4,0);
        if(fence_harts!==0) $fatal(1,"empty remote instruction fence");
        sbi(RFENCE,1,0,0,0,0,3,0);
        sbi(RFENCE,2,0,0,0,0,3,0);
        sbi(RFENCE,0,32'h805,14,0,0,4,0);
        if(fence_harts!==(26'h805<<14)) $fatal(1,"RFENCE.I relative mask");
        sbi(RFENCE,1,32'h89,23,0,0,3,0);
        if(fence_harts!==26'h800000) $fatal(1,"SFENCE.VMA truncated mask");
        sbi(RFENCE,2,0,-1,0,0,3,0);
        if(fence_harts!=='1) $fatal(1,"SFENCE.VMA.ASID broadcast");
        sbi(RFENCE,1,-1,32,0,0,3,0);
        if(fence_harts!==0) $fatal(1,"RFENCE base wrapped");
        sbi(HSM,0,N,'h80400000,-3,0,0,0);
        sbi(HSM,0,1,'h80400002,-3,0,0,0);
`ifdef MC_HP0
        sbi('h9004d43,2,0,0,0,4096,0,0);
`ifdef MC_STANDARD
        sbi('h9004d43,3,0,0,0,0,0,0);
`else
        sbi('h9004d43,3,0,0,0,1,0,0);
`endif
        sbi('h9004d43,4,0,0,0,3,0,0);
`ifdef MC_PL_I2C
        if(i2c_float!==3) $fatal(1,"I2C reset");
        sbi('h9004d43,5,0,0,0,3,0,0);
        sbi('h9004d43,5,6,0,0,3,0,0);
        repeat(3) @(negedge clk);
        sbi('h9004d43,5,0,0,0,2,0,0);
        sbi('h9004d43,5,4,0,0,2,0,0);
        repeat(3) @(negedge clk);
        hold_sda=1;
        sbi('h9004d43,5,5,0,0,0,0,0);
        hold_scl=1;
        sbi('h9004d43,5,7,0,0,0,0,0);
        repeat(3) @(negedge clk);
        sbi('h9004d43,5,0,0,0,0,0,0);
        hold_scl=0;
        repeat(3) @(negedge clk);
        sbi('h9004d43,5,0,0,0,2,0,0);
        hold_sda=0;
        sbi('h9004d43,5,1,0,-3,0,0,0);
        sbi('h9004d43,5,4,1,-3,0,0,0);
        sbi('h9004d43,5,'h80000004,0,-3,0,0,0);
        sbi('h9004d43,'h80000005,4,0,-2,0,0,0);
        sbi('h9004d43,5,0,0,0,3,0,0);
        if(i2c_float!==3) $fatal(1,"unexpected I2C drive");
        $display("PL I2C PASS idle, START, ACK, clock stretch, invalid SBI");
`else
        sbi('h9004d43,5,0,0,-2,0,0,0);
`endif
        sbi('h9004d43,'h80000004,0,0,-2,0,0,0);
        sbi('h9004d43,'h80000001,'h80500000,0,-2,0,0,0);
        sbi('h9004d43,1,'h803ff000,0,-3,0,0,0);
        sbi('h9004d43,1,'h80400000,0,0,0,7,0);
        sbi('h9004d43,1,'h90400000,0,0,0,7,0);
        sbi('h9004d43,1,'h90400100,0,-3,0,0,0);
        sbi('h9004d43,1,'h9bfff000,0,0,0,7,0);
        sbi('h9004d43,1,'h9c000000,0,-3,0,0,0);
        sbi('h9004d43,1,'h9ffff000,0,-3,0,0,0);
        sbi('h9004d43,1,'ha0000000,0,0,0,7,0);
        sbi('h9004d43,1,'hb3fff000,0,0,0,7,0);
        sbi('h9004d43,1,'hb4000000,0,-3,0,0,0);
        sbi('h9004d43,1,'hc0400000,0,-3,0,0,0);
        sbi('h9004d43,1,'h80400000,1,-3,0,0,0);
        sbi(HSM,0,1,'hb4000000,-3,0,0,0);
        sbi(HSM,0,1,'h9c000000,-3,0,0,0);
`else
        sbi(HSM,0,1,'h90400000,-3,0,0,0);
`endif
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
        // SUM is part of the DTLB tag. MXR is not, and changes still flush.
        csr('h100,1,'h40000,0);
        if(!allow_user || fence!=0) $fatal(1,"SUM set");
        csr('h100,1,0,'h40000);
        if(allow_user || fence!=0) $fatal(1,"SUM clear");
        csr('h100,1,'hc0000,0);
        if(!allow_user || !mxr || fence!=1) $fatal(1,"SUM+MXR set");
        csr('h100,1,0,'hc0000);
        if(allow_user || mxr || fence!=1) $fatal(1,"SUM+MXR clear");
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
`ifdef MC_HP0
        // GP0 only interrupts hart zero. Test masking, priority over a
        // pending IPI, edge coalescing and an arrival at acknowledge.
        h=0;
        host_event=1;
        @(negedge clk); host_event=0;
        csr('h144,0,0,'h222);
        csr('h104,1,'h222,'h22);
        csr('h104,0,0,'h222);
        host_event=1; launch(0); host_event=0;
        csr('h142,0,0,'h80000009);
        csr('h144,0,0,'h222);
        launch(0);
        csr('h142,0,0,'h80000009);
        csr('h144,0,0,'h22);
        launch(0);
        csr('h142,0,0,'h80000001);
        h=1;
        csr('h104,1,'h222,'h22);
        csr('h104,0,0,'h22);
`endif
        $display("SBI, per-hart FCSR and trap vectors PASS %0d transactions",checks);
        $finish;
    end
endmodule
