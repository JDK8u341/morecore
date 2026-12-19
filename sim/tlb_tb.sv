`timescale 1ns/1ps
module tlb_tb #(parameter PA=28);
    reg clk=0,reset=1,start=0;
    reg [4:0] h=0;
    reg fetch_hint=0;
    reg [4:0] hint_h=0;
    reg [31:0] hint_pc=0;
    wire hinted;
    wire [PA-1:0] hint_addr;
    reg [31:0] flush_mask=0;
    reg [31:0] va=32'h40403234,satp=32'h80080001;
    reg supervisor=0,sum=0,mxr=0;
    reg [1:0] access_type=0;
    wire done,fault,access_fault,writable,mem_start;
    wire [PA-1:0] pa,mem_addr;
    wire [2:0] mem_op;
    wire [31:0] mem_data;
    reg [31:0] mem_result;
    reg mem_done=0;
    always #3 clk=~clk;
    mc_tlb #(.N(32),.PA(PA)) dut(.*);
    reg [31:0] root=32'h20000801,leaf=32'h2000a81f;
    integer calls=0,checks=0;
    always @(posedge clk) begin
        mem_done<=mem_start;
        if(mem_start) begin
            calls<=calls+1;
            case(mem_addr)
              29'h1404,29'h10001404,30'h30001404: begin
                  mem_result<=root;
                  if(mem_op==5) root<=mem_data;
              end
              29'h200c,29'h1000200c,30'h3000200c: begin
                  mem_result<=leaf;
                  if(mem_op==5) leaf<=mem_data;
              end
              default: $fatal(1,"unexpected PTE address %x",mem_addr);
            endcase
        end
    end
    task automatic check_page(input [1:0] kind,input [PA-1:0] address,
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
    task automatic try_hint(input [4:0] hh, input [31:0] addr,
                             input good, input [PA-1:0] expected);
        integer count;
        begin
            count=calls;
            @(negedge clk); hint_h=hh; hint_pc=addr; fetch_hint=1;
            @(negedge clk); fetch_hint=0;
            repeat(2) @(negedge clk);
            if(calls!=count || hinted!==(good && PA>28) || (hinted && hint_addr!==expected))
                $fatal(1,"bad X hint expected %x actual %x hinted %b", expected,hint_addr,hinted);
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
        try_hint(0,va,1,28'h2a734);
        try_hint(0,va+32'h40000,0,0);
        try_hint(1,va,0,0);
        try_hint(0,va+8,1,28'h2a73c);
        h=1; @(negedge clk); if(hinted) $fatal(1,"wrong owner");
        h=0;
        supervisor=1;
        @(negedge clk); if(hinted) $fatal(1,"supervisor X on U page");
        try_hint(0,va,0,0);
        supervisor=0; try_hint(0,va,1,28'h2a734);
        flush(2); if(hinted) $fatal(1,"stale retained hint");
        try_hint(0,va,1,28'h2a734);
        flush(1); try_hint(0,va,0,0);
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
        // Two selected harts must see the new PTE. A third hart keeps
        // its old cached value even across consecutive unrelated fences.
        leaf=32'h2000acdb;
        flush(32'h80020000);
        flush(32'h00000005);
        h=1; check_page(0,28'h2a734,0,0);
        h=17; check_page(0,28'h2b734,0,2);
        h=31; check_page(0,28'h2b734,0,2);
        flush(32'h80000004);
        h=17; check_page(0,28'h2b734,0,0);
        h=31; check_page(0,28'h2b734,0,2);
        flush(0);
        check_page(0,28'h2b734,0,0);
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
        va=32'h9ffffffc;
        if(PA>=29) begin
            check_page(0,29'h1ffffffc,0,0);
            va=32'h40403234; supervisor=0;
            satp=32'h80090001;
            root=32'h24000801; leaf=32'h2400a81f;
            flush('1);
            check_page(0,29'h1002a234,0,4);
            check_page(0,29'h1002a234,0,0);
            check_page(1,29'h1002a234,0,4);
            check_page(1,29'h1002a234,0,0);
            root=32'h240000db; flush('1);
            check_page(2,29'h10003234,0,1);
            root=32'h280000db; flush('1);
            if(PA==29) check_page(2,0,2,1);
            else begin
                check_page(2,30'h20003234,0,1);
                satp=32'h800b0001;
                root=32'h2c000801; leaf=32'h2cfffc1f;
                flush('1);
                check_page(0,30'h33fff234,0,4);
                check_page(0,30'h33fff234,0,0);
                root=32'h300000db; flush('1);
                check_page(2,0,2,1);
            end
        end else check_page(0,0,2,0);
        $display("Sv32 TLB PASS, %0d checks including generation wrap",checks);
        $finish;
    end
    initial #3000000 $fatal(1,"TLB timeout");
endmodule
