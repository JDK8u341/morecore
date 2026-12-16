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
    wire [26:0] app_addr;
    wire [2:0] app_cmd;
    wire app_en,app_wdf_wren;
    wire [127:0] app_wdf_data;
    reg [31:0] lfsr=32'h41aecafe;
    wire app_rdy=lfsr[1] && lfsr[8];
    wire app_wdf_rdy=lfsr[5];
    reg app_rd_data_valid=0,app_rd_data_end=1;
    reg [127:0] rbus;
    reg [511:0] dram[0:32767];
    reg [127:0] held_data,last_data;
    reg [29:0] stalled_cmd;
    reg data_waiting=0,hold_w=0,hold_c=0;
    reg [16:0] pending[0:7];
    reg [2:0] wp=0,rp=0;
    integer data_first=0,together=0,dirty_lines=0,lane,n;
    reg [1:0] seq=0;
    reg [21:0] last_line;
    mc_bridge #(.N(2)) dut(.*);
    wire wfire=app_wdf_wren && app_wdf_rdy;
    wire [127:0] write_beat=data_waiting ? held_data : app_wdf_data;
    always @(posedge clk) begin
        lfsr<={lfsr[30:0],lfsr[31]^lfsr[21]^lfsr[1]^lfsr[0]};
        if(hold_w && (!app_wdf_wren || app_wdf_data!==last_data)) $fatal(1,"unstable write");
        if(hold_c && (!app_en || {app_cmd,app_addr}!==stalled_cmd)) $fatal(1,"unstable command");
        hold_w<=app_wdf_wren && !app_wdf_rdy;
        hold_c<=app_en && !app_rdy;
        stalled_cmd<={app_cmd,app_addr}; last_data<=app_wdf_data;
        if(wfire) begin
            if(data_waiting) $fatal(1,"write FIFO overrun");
            held_data<=app_wdf_data; data_waiting<=1;
        end
        if(app_en && app_rdy) begin
            if(app_addr[4:0]!=={seq,3'd0}) $fatal(1,"bad BL8 address %x",app_addr);
            if(|seq && app_addr[26:5]!==last_line) $fatal(1,"line discontinuity");
            last_line<=app_addr[26:5]; seq<=seq+1;
            case(app_cmd)
              0: begin
                  if(!data_waiting && !wfire) $fatal(1,"write without data");
                  data_waiting<=0;
                  if(data_waiting) data_first<=data_first+1;
                  else together<=together+1;
                  dram[app_addr[19:5]][seq*128+:128]<=write_beat;
                  if(running && app_addr[15:5]=='h100) begin
                      for(n=0;n<4;n=n+1) begin
                          lane=4*seq+n;
                          if(write_beat[n*32+:32]!==({11'h400,app_addr[19:5],lane[3:0],2'b0} ^ 32'h76e91bc5))
                              $fatal(1,"dirty line %x lane %d mismatch",app_addr,lane);
                      end
                      if(seq==3) dirty_lines<=dirty_lines+1;
                  end
              end
              1: begin
                  if(wp+3'd1==rp) $fatal(1,"read FIFO overrun");
                  pending[wp]<=app_addr[19:3]; wp<=wp+1;
              end
              default: $fatal(1,"unexpected command");
            endcase
        end
        app_rd_data_valid<=0;
        if(rp!=wp && lfsr[10]) begin
            rbus<=dram[pending[rp][16:2]][pending[rp][1:0]*128+:128];
            app_rd_data_valid<=1;rp<=rp+1;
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
        if(word!==32'h4d430302) $fatal(1,"wrong GP0 ID");
        for(integer off=0;off<4096;off=off+512) begin
            put(8,32'h80000000+off);
            for(j=off;j<off+512;j=j+4)
                put(4096+j-off,{image[j+3],image[j+2],image[j+1],image[j]});
            put(4,1); idle();
        end
        for(integer off=3584;off>=0;off=off-512) begin
            put(8,32'h80000000+off);
            for(j=0;j<512;j=j+4) put(4096+j,32'h12345678);
            put(4,2); idle();
            for(j=off;j<off+512;j=j+4) begin
                put(20,(j-off)/4); get(24,word);
                expect_word={image[j+3],image[j+2],image[j+1],image[j]};
                if(word!==expect_word) $fatal(1,"page mismatch %x got=%x ref=%x",j,word,expect_word);
            end
        end
        if(!data_first || !together) $fatal(1,"insufficient MIG coverage");
        $display("GP0 readback passed. Data-first %d simultaneous %d",data_first,together);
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
                app_rd_data_end=0; put(4,2);
                repeat(200) @(negedge clk);
                get(4,word); if(!word[4]) $fatal(1,"bad burst missing");
                $display("BRIDGE PASS"); $finish;
            end
        end
    end
    initial #5000000 $fatal(1,"timeout on bridge test");
endmodule
