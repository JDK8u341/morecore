// SPDX-License-Identifier: Apache-2.0
// Randomized cache-line transactions. A separate, unbounded reference
// remembers the latest contents even when DDR is stale.
`timescale 1ns/1ps
module l2_tb;
    reg clk=0,reset=1,start=0,modify=0,overwrite=0;
    reg [27:6] addr;
    wire ready,initialized;
    reg [3:0] ridx,widx;
    wire [31:0] rdata;
    reg wen=0;
    reg [31:0] wdata;
    wire dram_start,dram_store,dram_we;
    wire [27:6] dram_addr;
    wire [3:0] dram_widx,dram_ridx;
    wire [31:0] dram_wdata;
    wire [31:0] misses;
    reg [511:0] memory[0:16383],model[0:16383],wrbuf,readbuf;
    reg [15:0] valid=0;
    integer delay=0,reads=0,writes=0,checks=0;
    wire dram_done=delay==1;
    wire [31:0] dram_rdata=readbuf[32*dram_ridx+:32];
    wire [13:0] line_no={dram_addr[27:24],dram_addr[15:6]};
    mc_l2 #(.L(17)) dut(.*);
    always #3 clk=~clk;
    always @(posedge clk) begin
        if(delay>0) delay<=delay-1;
        if(dram_we) begin
            if(valid[dram_widx]) $fatal(1,"duplicate word");
            wrbuf[32*dram_widx+:32]<=dram_wdata;
            valid[dram_widx]<=1;
        end
        if(dram_start) begin
            if(delay || dram_addr[23:16]!==8'h69) $fatal(1,"DDR command %x",dram_addr);
            delay<=$urandom_range(1,29);
            if(dram_store) begin
                if(!(&valid) || wrbuf!==model[line_no])
                    $fatal(1,"writeback %x mask %x",line_no,valid);
                memory[line_no]<=wrbuf;
                valid<=0; writes<=writes+1;
            end else begin
                if(|valid) $fatal(1,"lost write");
                readbuf<=memory[line_no];reads<=reads+1;
            end
        end
    end
    task automatic access_line(input [13:0] id,input [1:0] op);
        integer k;
        reg [31:0] value;
        reg [15:0] changes;
        begin
            @(negedge clk);
            addr={id[13:10],8'h69,id[9:0]};
            start=1;modify=|op;overwrite=op==3;
            @(negedge clk);start=0;
            while(!ready) @(negedge clk);
            if(!overwrite) begin
                for(k=0;k<17;k=k+1) begin
                    ridx=k;
                    @(negedge clk);
                    if(k && rdata!==model[id][32*(k-1)+:32])
                        $fatal(1,"read line %x word %d got %x expected %x",id,k-1,rdata,model[id][32*(k-1)+:32]);
                    if(k) checks=checks+1;
                end
            end
            changes=overwrite ? '1 : $urandom;
            if(modify) for(k=0;k<16;k=k+1) if(changes[k]) begin
                value=$urandom;
                wen=1; widx=k; wdata=value;
                model[id][32*k+:32]=value;
                @(negedge clk);
            end
            wen=0;
        end
    endtask
    integer i,j,seed=58439;
    reg [13:0] location;
    initial begin
        seed=$urandom(seed);
        for(i=0;i<16384;i=i+1) begin
            for(j=0;j<16;j=j+1) memory[i][32*j+:32]=$urandom;
            model[i]=memory[i];
        end
        repeat(4) @(negedge clk); reset=0;
        while(!initialized) @(negedge clk);
        // A B A C, followed by A and B. LRU must retain A across C.
        access_line(14'h0055,1);access_line(14'h0455,2);
        access_line(14'h0055,0);access_line(14'h0855,0);
        access_line(14'h0055,0);access_line(14'h0455,0);
        if(misses!=4) $fatal(1,"LRU expected 4 misses, saw %0d",misses);
        for(i=0;i<12000;i=i+1) begin
            location=$urandom_range(0,14335);
            if(i%3==0) location[9:4]=0;
            access_line(location,$urandom_range(0,3));
        end
        // The two remaining physical tags evict both ways of every set.
        for(i=14336;i<16384;i=i+1) access_line(i,0);
        for(i=0;i<16384;i=i+1)
            if(memory[i]!==model[i]) $fatal(1,"memory mismatch %x",i);
        $display("L2 PASS %d compared words, misses %d DDR reads %d writes %d",checks,misses,reads,writes);
        $finish;
    end
    initial #20000000 $fatal(1,"L2 timeout");
endmodule
