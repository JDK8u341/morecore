`timescale 1ns/1ps
module bridge_tb;
    reg clk=0,core_clk=0,reset=1,calib=0;
    reg commit=0,read=0;
    reg [12:0] wa=0,ra=0;
    reg [31:0] wd=0;
    wire [31:0] rd;
    wire running;
    always #5 clk=~clk;
    always #3.07 core_clk=~core_clk;
    wire [27:0] awaddr,araddr;
    wire awvalid,arvalid,wvalid,bready,rready,wlast;
    reg [31:0] lfsr=32'h41aecafe;
    reg aw_seen=0,bvalid=0,rvalid=0,reading=0;
    reg [2:0] nwrite=0;
    reg [1:0] nread=0;
    wire awready=lfsr[1] && !aw_seen && !bvalid;
    wire arready=lfsr[2] && !reading;
    wire wready=lfsr[5] && nwrite<4;
    wire rlast=nread==3;
    reg [1:0] bresp=0;
    wire [1:0] resp=0;
    wire [3:0] bid=0,readid=0;
    wire [127:0] wbus;
    reg [127:0] rbus;
    reg [511:0] dram[0:32767],wline;
    reg [14:0] wp,rp;
    integer early_w=0,early_aw=0,dirty_lines=0,lane;
    mc_bridge #(.N(2)) dut(.*);
    always @(posedge clk) begin
        lfsr<={lfsr[30:0],lfsr[31]^lfsr[21]^lfsr[1]^lfsr[0]};
        if(awvalid && awready) begin
            aw_seen<=1; wp<=awaddr[20:6];
            if(!nwrite && !wready) early_aw<=early_aw+1;
        end
        if(wvalid && wready) begin
            if(wlast!==(nwrite==3)) $fatal(1,"bad WLAST");
            if(!aw_seen && !awready && !nwrite) early_w<=early_w+1;
            wline[nwrite*128+:128]<=wbus; nwrite<=nwrite+1;
        end
        if(aw_seen && nwrite==4 && lfsr[13]) begin
            dram[wp]<=wline; bvalid<=1;
            if(running && !bvalid && wp[10:0]=='h100) begin
                for(lane=0;lane<16;lane=lane+1)
                    if(wline[lane*32+:32]!==({11'h400,wp,lane[3:0],2'b0} ^ 32'h76e91bc5))
                        $fatal(1,"dirty line writeback %x lane %d mismatch",wp,lane);
                dirty_lines<=dirty_lines+1;
            end
        end
        if(bvalid && bready) begin bvalid<=0; aw_seen<=0; nwrite<=0; end
        if(arvalid && arready) begin
            rp<=araddr[20:6]; reading<=1; nread<=0;
        end
        if(reading && !rvalid && lfsr[11]) begin
            rbus<=dram[rp][nread*128+:128]; rvalid<=1;
        end
        if(rready && rvalid) begin
            rvalid<=0; nread<=nread+1;
            if(rlast) reading<=0;
        end
    end

    task automatic put(input [12:0] addr,input [31:0] word);
        begin
            @(negedge clk);wa=addr;wd=word;commit=1;
            @(negedge clk);commit=0;
        end
    endtask
    task automatic get(input [12:0] addr,output [31:0] word);
        begin
            @(negedge clk);ra=addr;read=1;
            #1;word=rd;
            @(negedge clk);read=0;
        end
    endtask
    task automatic idle;
        reg [31:0] word;
        begin
            word=0;
            while((word&3)!=1) get(4,word);
            if(word[4]) $fatal(1,"DDR error");
        end
    endtask
    reg [7:0] image [0:4095];
    integer fd,length,j;
    reg [31:0] word,expect_word;
    reg [79:0] message=0;
    initial begin
        fd=$fopen("images/bridge.bin","rb");
        if(!fd) $fatal(1,"missing bridge.bin");
        for(j=0;j<4096;j=j+1) image[j]=(j*173)^(j>>4);
        length=$fread(image,fd);
        $fclose(fd);
        repeat(20) @(negedge clk);reset=0;
        repeat(20) @(negedge clk);calib=1;
        get(0,word);
        if(word!==32'h4d430202) $fatal(1,"wrong GP0 ID");
        put(8,32'h80000000);
        for(j=0;j<4096;j=j+4) put(4096+j,{image[j+3],image[j+2],image[j+1],image[j]});
        put(4,1); idle();
        for(j=0;j<4096;j=j+4) put(4096+j,32'h12345678);
        put(4,2); idle();
        for(j=0;j<4096;j=j+4) begin
            put(20,j/4); get(24,word);
            expect_word={image[j+3],image[j+2],image[j+1],image[j]};
            if(word!==expect_word) $fatal(1,"page mismatch %x got=%x ref=%x",j,word,expect_word);
        end
        if(!early_aw || !early_w) $fatal(1,"insufficient AXI coverage");
        $display("GP0 page readback passed. AW-first %d W-first %d",early_aw,early_w);
        put(4,4);
        forever begin
            get(16,word);
            if(word[8]) begin
                $write("%c",word[7:0]); message={message[71:0],word[7:0]};
            end
            get(4,word);
            if(word[3] && !word[5]) begin
                if(message!==" SMP PASS\n") $fatal(1,"unexpected console %x",message);
                if(dirty_lines<8) $fatal(1,"insufficient L2 writebacks");
                $display("L2 dirty writebacks verified %d",dirty_lines);
                get(12,word); if(word!==3) $fatal(1,"online mask %x",word);
                put(4,8); idle(); repeat(32) @(negedge clk);
                bresp=2; put(4,1);
                repeat(200) @(negedge clk);
                get(4,word); if(!word[4]) $fatal(1,"BRESP missing");
                $display("BRIDGE PASS"); $finish;
            end
        end
    end
    initial #5000000 $fatal(1,"timeout on bridge test");
endmodule
