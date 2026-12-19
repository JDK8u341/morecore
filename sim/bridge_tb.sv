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
`ifdef MC_HP0
    `include "hp0_model.svh"
`ifdef MC_FABRIC_IRQ
    wire fabric_irq;
    integer causes=0;
    // Count the actual write responses, independently of the bridge's
    // decoded PL address. No interrupt on read, page walk or data write.
    always @(posedge clk) begin
        if(hp_bready && hp_bvalid && (aw==BASE+128 || aw==BASE+256 ||
            aw==BASE+384 || aw==BASE+960 || aw==BASE+1088)) causes<=causes+1;
        if(fabric_irq && !causes) $fatal(1,"fabric IRQ before write response");
    end
`endif
`endif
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
    task automatic check_console;
        integer i;
        reg [31:0] v;
        begin
            // Reading DEBUG never drains the FIFO. Only the second hart
            // can make the count reach 513. A blocked first hart times out.
            v=0;
            while(v[31:21]!==11'd513) get(56,v);
            get(12,v); if(v!==3) $fatal(1,"hart 1 did not start with FIFO full");
            for(i=0;i<4096;i=i+1) begin
                get(16,v);
                if(v!=={23'b0,1'b1,i[7:0]}) $fatal(1,"FIFO order at %d: %x",i,v);
            end
            get(16,v); if(v[8]!==0) $fatal(1,"unexpected extra byte");
            put(16,32'h5a);
            v=0;
            while(v[3]!==1) get(4,v);
            get(16,v); if(v!==32'h35a) $fatal(1,"hart 1 echo or gap flag failed");
            get(16,v); if(v!==32'h10a) $fatal(1,"gap flag must clear after one byte");
            get(16,v); if(v[8]!==0) $fatal(1,"duplicate echo");
            get(56,v); if(v[31:21]!==11'd513) $fatal(1,"incorrect drop count");
            put(4,8); idle(); repeat(80) @(negedge clk);
            get(56,v); if(v[31:21]!==0) $fatal(1,"stale overflow after reset");
            $display("CONSOLE PASS 4096 ordered bytes, 513 dropped, hart 1 boot and echo, gap flag, reset");
            $finish;
        end
    endtask
    initial begin
        if($test$plusargs("console")) fd=$fopen("console.bin","rb");
        else
`ifdef MC_HP0
        fd=$fopen("hp0.bin","rb");
`else
        fd=$fopen("images/bridge.bin","rb");
`endif
        if(!fd) $fatal(1,"missing bridge test program");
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
        if(!data_first || !together) $fatal(1,"insufficient MIG coverage");
        $display("GP0 readback passed. Data-first %d simultaneous %d",data_first,together);
`ifdef MC_HP0
        get(64,word); if(word!==32'h4d434832) $fatal(1,"missing window ABI");
        put(68,32'h3ff01000); put(72,1);
        get(72,word); if(word!==0) $fatal(1,"accepted PS DDR overflow");
        put(68,BASE+1); put(72,1);
        get(72,word); if(word!==0) $fatal(1,"accepted unaligned mapping");
        put(68,BASE); put(72,65);
        get(72,word); if(word!==0) $fatal(1,"accepted oversized mapping");
        put(72,1);
        put(80,32'h3ff81000); put(84,1);
        get(84,word); if(word!==0) $fatal(1,"accepted table overflow");
        put(80,PT+1); put(84,1);
        get(84,word); if(word!==0) $fatal(1,"accepted misaligned table");
        put(80,32'h3ff80000); put(84,512);
        get(84,word); if(word!==512) $fatal(1,"missing last valid table");
        put(80,PT); put(84,513);
        get(84,word); if(word!==0) $fatal(1,"oversized normal memory");
        put(84,512);
`ifdef MC_FABRIC_IRQ
        get(92,word); if(word!==7) $fatal(1,"no fabric IRQ/512M capability");
        get(96,word); if(word!==0) $fatal(1,"unmasked fabric IRQ after reset");
        put(96,1);
        get(96,word); if(word!==1) $fatal(1,"cannot arm fabric IRQ");
`endif
`endif
        put(4,4);
`ifdef MC_HP0
        put(68,0); put(72,0);
        get(68,word); if(word!==BASE) $fatal(1,"live remap");
        get(72,word); if(word!==1) $fatal(1,"live resize");
        put(80,0); put(84,0);
        get(80,word); if(word!==PT) $fatal(1,"live PT remap");
        get(84,word); if(word!==512) $fatal(1,"live RAM resize");
`endif
        if($test$plusargs("console")) check_console();
        forever begin
            get(16,word);
            if(word[8]) begin
                $write("%c",word[7:0]); message={message[71:0],word[7:0]};
`ifdef MC_HP0
                if(word[7:0]=="#") begin
`ifdef MC_FABRIC_IRQ
                    get(96,word);
                    if(word!==3 || fabric_irq!==1 || causes!=5) $fatal(1,"fabric IRQ not sticky");
                    put(96,1);
                    get(96,word);
                    if(word!==1 || fabric_irq!==0) $fatal(1,"IRQ acknowledge failed");
                    causes=0;
                    $display("Fabric IRQ PASS: 5 completions, masked reset, level and ACK");
`endif
                    ps_handoff();
                end
`endif
            end
            get(4,word);
            if(word[3] && !word[5]) begin
`ifdef MC_HP0
                if(message!==" HP0 PASS\n" || bursts!=130 || walks<260 || extended_writes<500)
                    $fatal(1,"bad HP0 result %x %d %d %d",message,bursts,walks,extended_writes);
                $display("Normal RAM walks %d, reads %d writes %d",walks,extended_reads,extended_writes);
                $display("HP0 reads %0d writes %0d W before AW %0d",bursts,stores,early_w);
`else
                if(message!==" SMP PASS\n") $fatal(1,"unexpected console %x",message);
                if(dirty_lines<8) $fatal(1,"insufficient L2 writebacks");
                $display("L2 dirty writebacks verified %d",dirty_lines);
`endif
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
