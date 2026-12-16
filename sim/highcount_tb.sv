`timescale 1ns/1ps
// Accelerate 2^8-instruction phases. A phase may occur while the
// scanner is elsewhere, exactly at a service read, or on many harts.
module highcount_tb;
    localparam N=32;
    reg clk=0,reset=1,read=0;
    reg [4:0] hart;
    reg [N-1:0] phase=0;
    wire [55:0] hi;
    reg [55:0] gold[0:N-1];
    integer i,n,checks=0;
    always #3 clk=~clk;
    mc_high_counts #(.N(N)) dut(.clk(clk),.reset(reset),.phase_in(phase),
        .read(read),.hart(hart),.hi(hi));
    task automatic sample(input [4:0] id);
        begin
            @(negedge clk);read=1;hart=id;
            @(negedge clk);
            read=0; @(negedge clk);
            if(hi!==gold[id]) $fatal(1,"hart %0d expected %x, got %x",id,gold[id],hi);
            checks=checks+1;
            read=0;
        end
    endtask
    initial begin
        for(i=0;i<N;i=i+1) gold[i]=0;
        repeat(4) @(negedge clk);reset=0;
        repeat(34) @(negedge clk);
        for(i=0;i<N;i=i+1) sample(i);
        // Initialize just short of a bit-32 carry and a complete rollover.
        // Use the same phase in the scanner and the reference.
        for(i=0;i<N;i=i+1) begin
            gold[i]={i[0] ? 32'hffffffff : 32'h83650321,24'hfffffe};
            dut.middle[i]=gold[i][23:0];
            dut.upper[i]=gold[i][55:24];
        end
        for(n=0;n<100;n=n+1) begin
            @(negedge clk);
            for(i=0;i<N;i=i+1) if(n<2 || $urandom_range(0,1)) begin
                gold[i]=gold[i]+1;
                phase[i]=!phase[i];
            end
            for(i=N-1;i>=0;i=i-1) sample(i);
            repeat(37) @(negedge clk);
            for(i=0;i<N;i=i+1) sample(i);
        end
        reset=1;phase=0;
        repeat(4) @(negedge clk);reset=0;
        repeat(36) @(negedge clk);
        for(i=0;i<N;i=i+1) begin gold[i]=0;sample(i);end
        $display("64-bit instret phase scan PASS, %d checks",checks);
        $finish;
    end
endmodule
