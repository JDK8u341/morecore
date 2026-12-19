`timescale 1ns/1ps
// Exercise the single-word PS aperture, independently of the DDR master.
module gp0_tb #(parameter [31:0] BASE=32'h40000000);
    reg clk=0,reset=1;
    reg [31:0] awaddr=0,araddr=0,wdata=0;
    reg [11:0] awid=0,arid=0;
    reg [3:0] awlen=0,arlen=0,wstrb=15;
    reg [2:0] awsize=2,arsize=2;
    reg awvalid=0,wvalid=0,wlast=1,arvalid=0,bready=0,rready=0;
    wire awready,wready,arready,rlast,bvalid,rvalid;
    wire [11:0] bid,rid;
    wire [1:0] bresp,rresp;
    wire [31:0] rdata;
    wire commit,read;
    wire [12:0] wa,ra;
    wire [31:0] wd;
    wire [31:0] rd=32'h65200000 | ra;
    integer writes=0,reads=0;
    always #5 clk=~clk;
    mc_gp0 #(.BASE(BASE)) dut(.*);
    always @(posedge clk) begin
        if(commit) begin
            if(wa!=awaddr[12:0] || wd!=wdata) $fatal(1,"misdirected write");
            writes<=writes+1;
        end
        if(read) reads<=reads+1;
    end
    task automatic send_write(input integer index);
        integer first,delay_a,delay_w,k;
        reg ok;
        begin
            @(negedge clk);
            first=writes;
            awaddr=BASE+((index*4)&8191);
            awid=$urandom; awlen=0; awsize=2;
            wdata=$urandom; wstrb=15;
            case(index%13)
                2: awaddr=awaddr+1;
                3: awaddr=awaddr+8192;
                4: awlen=5;
                5: wstrb=4'b0110;
                6: awsize=1;
            endcase
            ok=index%13<2 || index%13>6;
            delay_a=$urandom_range(0,4);
            delay_w=$urandom_range(0,4);
            fork
                begin
                    repeat(delay_a) @(negedge clk);
                    awvalid=1;
                    do @(posedge clk); while(!awready);
                    @(negedge clk); awvalid=0;
                end
                begin
                    repeat(delay_w) @(negedge clk);
                    for(k=0;k<=awlen;k=k+1) begin
                        wvalid=1; wlast=(k==awlen);
                        do @(posedge clk); while(!wready);
                        @(negedge clk); wvalid=0;
                    end
                end
            join
            while(!bvalid) @(negedge clk);
            if(writes!==first+ok) $fatal(1,"write side effects");
            repeat($urandom_range(1,6)) begin
                if(!bvalid || bid!==awid || bresp!==(ok ? 0 : 2)) $fatal(1,"B channel");
                @(negedge clk);
            end
            bready=1;
            @(negedge clk); bready=0;
        end
    endtask
    task automatic send_read(input integer index);
        integer first,k;
        reg ok;
        reg [31:0] expect_data;
        begin
            @(negedge clk); first=reads;
            araddr=BASE+((index*4)&4095);
            arid=$urandom; arlen=0; arsize=2;
            case(index%11)
                2: araddr=araddr+1;
                3: araddr=araddr+4096;
                4: arlen=15;
                5: arsize=1;
            endcase
            ok=index%11<2 || index%11>5;
            expect_data=ok ? 32'h65200000 | araddr[12:0] : 0;
            arvalid=1;
            do @(posedge clk); while(!arready);
            @(negedge clk); arvalid=0; araddr='1;
            for(k=0;k<=arlen;k=k+1) begin
                repeat($urandom_range(1,5)) begin
                    if(!rvalid || rlast!==(k==arlen) || rid!==arid || rdata!==expect_data ||
                       rresp!==(ok ? 0 : 2)) $fatal(1,"R channel");
                    @(negedge clk);
                end
                rready=1;
                @(negedge clk); rready=0;
            end
            if(rvalid || reads!==first+ok) $fatal(1,"read side effects");
        end
    endtask
    integer w,r;
    initial begin
        repeat(5) @(negedge clk); reset=0;
        fork
            for(w=0;w<4096;w=w+1) send_write(w);
            for(r=0;r<4096;r=r+1) send_read(r);
        join
        $display("GP0 PASS 4096 reads and 4096 writes. MMIO accesses R=%d W=%d",reads,writes);
        $finish;
    end
    initial #3000000 $fatal(1,"timeout");
endmodule
