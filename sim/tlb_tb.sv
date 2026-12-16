`timescale 1ns/1ps
module tlb_tb;
    reg clk=0,reset=1,start=0;
    reg [4:0] h=0;
    reg [31:0] flush_mask=0;
    reg [31:0] va=32'h40403234,satp=32'h80080001;
    reg supervisor=0,sum=0,mxr=0;
    reg [1:0] access_type=0;
    wire done,fault,access_fault,writable,mem_start;
    wire [27:0] pa,mem_addr;
    wire [2:0] mem_op;
    wire [31:0] mem_data;
    reg [31:0] mem_result;
    reg mem_done=0;
    always #3 clk=~clk;
    mc_tlb #(.N(32)) dut(.*);
    reg [31:0] root=32'h20000801,leaf=32'h2000a81f;
    integer calls=0,checks=0;
    always @(posedge clk) begin
        mem_done<=mem_start;
        if(mem_start) begin
            calls<=calls+1;
            case(mem_addr)
              28'h1404: begin
                  mem_result<=root;
                  if(mem_op==5) root<=mem_data;
              end
              28'h200c: begin
                  mem_result<=leaf;
                  if(mem_op==5) leaf<=mem_data;
              end
              default: $fatal(1,"unexpected PTE address %x",mem_addr);
            endcase
        end
    end
    task automatic check_page(input [1:0] kind,input [27:0] address,
                              input [1:0] err,input integer nmem);
        integer old;
        begin
            old=calls;
            @(negedge clk); access_type=kind;start=1;
            @(negedge clk); start=0;
            while(!done) @(negedge clk);
            if(fault!==(err!=0) || (fault && access_fault!==(err==2)) ||
               (!fault && pa!==address) || calls-old!=nmem)
                $fatal(1,"case %0d access %d pa=%x fault=%d access_fault=%d reqs=%d",
                      checks,kind,pa,fault,access_fault,calls-old);
            checks=checks+1;
            @(negedge clk);
            if(done || (!fault && pa!==address)) $fatal(1,"unstable response");
        end
    endtask
    task automatic flush(input [31:0] targets);
        begin
            @(negedge clk); flush_mask=targets;
            @(negedge clk); flush_mask=0;
        end
    endtask
    initial begin
        repeat(5) @(negedge clk); reset=0;
        repeat(4098) @(negedge clk);
        check_page(0,28'h2a234,0,4);
        if(leaf[7:6]!=1 || writable) $fatal(1,"A/D read");
        check_page(0,28'h2a234,0,0);
        check_page(1,28'h2a234,0,4);
        if(leaf[7:6]!=3 || !writable) $fatal(1,"A/D write");
        check_page(1,28'h2a234,0,0);
        check_page(2,28'h2a234,0,2);
        va[11:0]=12'h734;
        check_page(2,28'h2a734,0,0);
        supervisor=1;
        check_page(0,0,1,2); sum=1;
        check_page(0,28'h2a734,0,2);
        check_page(2,0,1,2);
        h=1; check_page(0,28'h2a734,0,2);
        h=17; check_page(0,28'h2a734,0,2);
        check_page(0,28'h2a734,0,0);
        h=31; check_page(0,28'h2a734,0,2);
        check_page(0,28'h2a734,0,0);
        flush(32'h80000000);
        check_page(0,28'h2a734,0,2);
        h=17; check_page(0,28'h2a734,0,0);
        h=1;
        leaf=32'h2000b0db;
        flush(1);
        check_page(0,28'h2a734,0,0);
        h=0; check_page(0,28'h2c734,0,2);
        flush('1); h=1;
        check_page(0,28'h2c734,0,2);
        check_page(1,0,1,2);
        leaf=32'h2000b0d9; flush('1);
        check_page(0,0,1,2);
        mxr=1; check_page(0,28'h2c734,0,2);
        mxr=0; check_page(0,0,1,2);
        supervisor=0;sum=0;
        check_page(2,28'h2c734,0,2);
        // A global generation wrap must not resurrect an entry even if
        // a previously idle hart becomes the first hart to invalidate.
        while(dut.serial!=16'hffff) flush(1);
        flush(1);
        if(!dut.sweeping || dut.current_epoch!==0 || dut.local_epoch!==0) $fatal(1,"wrap");
        leaf=32'h2000b8db;
        check_page(2,28'h2e734,0,2);
        repeat(4096) @(negedge clk);
        check_page(2,28'h2e734,0,2);
        check_page(2,28'h2e734,0,0);
        leaf=32'h2000bcdb; flush(2);
        check_page(2,28'h2f734,0,2);
        root=32'h200000db; flush('1);
        check_page(2,28'h3734,0,1);
        root=32'h200004db; flush('1);
        check_page(2,0,1,1);
        root=32'h100000db; flush('1);
        check_page(2,0,2,1);
        supervisor=1;satp=0;
        check_page(0,0,2,0);
        va=32'h8ffffffc;
        check_page(0,28'hffffffc,0,0);
        $display("Sv32 TLB PASS, %0d checks including generation wrap",checks);
        $finish;
    end
    initial #3000000 $fatal(1,"TLB timeout");
endmodule
