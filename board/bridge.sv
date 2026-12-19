// All crossings between the 100 MHz memory/GP0 domain and the core
// domain use XPM handshakes or asynchronous FIFOs. A dual-port RAM
// transfers line data under control of the request and reply handshakes.
module mc_bridge #(parameter N=26)(
`ifdef MC_PL_I2C
    input wire [1:0] i2c_in,
    output wire [1:0] i2c_float,
`endif
    input wire clk,core_clk,reset,calib,
    input wire commit,read,
    input wire [12:0] wa,ra,
    input wire [31:0] wd,
    output reg [31:0] rd,
    output wire running,
`ifdef MC_HP0
`ifdef MC_FABRIC_IRQ
    output reg fabric_irq,
`endif
    output wire [31:0] hp_addr,
    output wire [3:0] hp_arlen,
    output wire [63:0] hp_wdata,
    input wire [63:0] hp_rdata,
    input wire [1:0] hp_rresp,hp_bresp,
    output wire hp_arvalid,hp_awvalid,hp_wvalid,hp_rready,hp_wlast,hp_bready,
    input wire hp_arready,hp_awready,hp_rvalid,hp_rlast,hp_wready,hp_bvalid,
`endif
    output wire [26:0] app_addr,
    output wire [2:0] app_cmd,
    output wire app_en,app_wdf_wren,
    output wire [127:0] app_wdf_data,
    input wire [127:0] rbus,
    input wire app_rdy,app_wdf_rdy,app_rd_data_valid,app_rd_data_end
);
    wire command=commit && wa==4;
`ifdef MC_HP0
    localparam PA=30;
`else
    localparam PA=28;
`endif
    reg enable=0,linux_boot=0;
    assign running=enable;
    wire active,linux_sel;
    xpm_cdc_single #(.DEST_SYNC_FF(4),.INIT_SYNC_FF(1)) run_sync(
        .src_clk(clk),.src_in(enable),.dest_clk(core_clk),.dest_out(active));
    xpm_cdc_single #(.DEST_SYNC_FF(2),.INIT_SYNC_FF(1)) entry_sync(
        .src_clk(clk),.src_in(linux_boot),.dest_clk(core_clk),.dest_out(linux_sel));
    reg stopped=1;
    always @(posedge core_clk) stopped<=!active;
    wire dram_start,dram_store,dram_we,response_valid;
    reg dram_done=0;
    wire [PA-1:6] dram_addr;
    wire [3:0] dram_widx,dram_ridx;
    wire [31:0] dram_wdata;
    reg [31:0] rb;
    wire [31:0] response_data;
    reg send=0,reply=0;
    wire ack,reply_ack,request;
    wire [PA-6:0] payload;
    wire done,error,response_error;
    wire ram_enable,ram_write;
    wire [1:0] ram_index;
    wire [127:0] host_data,core_data;
    wire [127:0] fill_data;
    reg [3:0] fetch_word;
    wire prefetch=response_valid && !dram_store && !response_error;
    always @(posedge core_clk) begin
        // Fetch word zero one cycle before the L2 sees completion. L2
        // consumes sixteen consecutive words. Register the 4:1 output
        // before driving the high-fanout shared cache write port.
        dram_done<=response_valid && !response_error;
        if(stopped || ack) send<=0;
        else if(dram_start) send<=1;
        if(stopped) fetch_word<=0;
        else if(prefetch || fetch_word!=0) fetch_word<=fetch_word+1;
        rb<=response_data;
    end
    mc_line_ram #(.W(4)) core_buffer(
        .aclk(core_clk),.aen(dram_we || prefetch || |fetch_word),.awrite(dram_we),
        .ai(dram_we ? dram_widx : fetch_word),.a_in(dram_wdata),.a_out(response_data),
        .bclk(clk),.ben(enable && ram_enable),.bwrite(ram_write),
        .bi(ram_index),.b_in(fill_data),.b_out(core_data));
    xpm_cdc_handshake #(.WIDTH(PA-5),.DEST_EXT_HSK(0),.INIT_SYNC_FF(1),
        .DEST_SYNC_FF(3),.SRC_SYNC_FF(3)) request_sync(
        .src_clk(core_clk),.src_in({dram_store,dram_addr}),.src_send(send),.src_rcv(ack),
        .dest_clk(clk),.dest_out(payload),.dest_req(request),.dest_ack(1'b0));
    always @(posedge clk) begin
        if(reset || reply_ack) reply<=0;
        else if(enable && done) reply<=1;
    end
    xpm_cdc_handshake #(.WIDTH(1),.DEST_EXT_HSK(0),.INIT_SYNC_FF(1),
        .DEST_SYNC_FF(3),.SRC_SYNC_FF(3)) response_sync(
        .src_clk(clk),.src_in(error),.src_send(reply),.src_rcv(reply_ack),
        .dest_clk(core_clk),.dest_out(response_error),.dest_req(response_valid),.dest_ack(1'b0));

    // GP0 page buffer. Host writes/reads aligned 32-bit singles. For a
    // readback the buffer data latch at 0x18 follows the index at 0x14.
    localparam IDLE=0,ISSUE=1,WAIT=2;
    reg [1:0] state;
    reg [27:12] page;
    reg [5:0] line;
    reg [9:0] inspect;
    reg upload;
    wire [31:0] q;
    wire busy=state!=IDLE;
    wire stage_host=commit && wa[12] && !enable && !busy;
    mc_host_ram page_buffer(
        .aclk(clk),.aen(!busy && !enable),.awrite(stage_host),
        .ai(stage_host ? wa[11:2] : inspect),.a_in(wd),.a_out(q),
        .ben(!enable && ram_enable),.bwrite(ram_write),
        .bi({line,ram_index}),.b_in(rbus),.b_out(host_data));
    wire halted;
    always @(posedge clk) begin
        if(reset) begin
            state<=IDLE; enable<=0; linux_boot<=0; page<=0; inspect<=0;
        end else case(state)
          IDLE: begin
              if(commit && wa==8 && !enable) page<=wd[27:12];
              if(commit && wa==20) inspect<=wd[9:0];
              if(command && calib && !enable) begin
                  line<=0;
                  case(wd)
                    1,2: begin upload<=wd==1; state<=ISSUE; end
                    4,5: begin enable<=1; linux_boot<=wd[0]; end
                    default: ;
                  endcase
              end
              if(command && wd==8 && halted) enable<=0;
          end
          ISSUE: state<=WAIT;
          WAIT: if(done) begin
              line<=line+1;
              state<=line==63 ? IDLE : ISSUE;
          end
          default: state<=IDLE;
        endcase
    end
    wire mig_enable,mig_write,mig_done,mig_error;
    wire [1:0] mig_index;
`ifdef MC_HP0
    // Only GP0 can configure this mapping, with the processor stopped.
    // The loader and 0x80000000..0x8fffffff always target local DDR.
    reg [29:12] hp_base;
    reg [6:0] hp_mib;
    reg [29:12] pt_base;
    reg [9:0] ram_mib;
    reg range_error;
    // GP0 updates a toggle after the PS releases its data. The flag
    // only wakes hart 0. The shared sequence numbers carry the events.
    reg doorbell=0,seen=0;
    wire notice;
    always @(posedge clk) begin
        if(reset || !enable) doorbell<=0;
        else if(commit && wa==13'h58) doorbell<=!doorbell;
    end
    xpm_cdc_single #(.DEST_SYNC_FF(3),.INIT_SYNC_FF(1)) event_sync(
        .src_clk(clk),.src_in(doorbell),.dest_clk(core_clk),.dest_out(notice));
    always @(posedge core_clk) seen<=notice;
    wire hp_busy,hp_done,hp_error,hp_en,hp_we;
    wire [1:0] hp_idx;
    wire [127:0] hp_data;
    wire [18:0] hp_end={1'b0,hp_base}+{4'b0,wd[6:0],8'd0};
    always @(posedge clk) begin
        if(reset) begin hp_mib<=0; hp_base<=0; pt_base<=0; ram_mib<=0; end
        else if(commit && !enable && !busy && !hp_busy) begin
            if(wa==13'h44) begin
                hp_base<=|wd[31:30] || |wd[11:0] ? 0 : wd[29:12];
                hp_mib<=0;
            end
            if(wa==13'h48)
                hp_mib<=(|hp_base && wd<=64 && hp_end<=19'h40000) ? wd[6:0] : 0;
            if(wa==13'h50) begin
                // Reserve space for all 131072 entries, even with a
                // smaller active range. No overflow at the DDR limit.
                pt_base<=(wd>32'h3ff80000 || |wd[11:0]) ? 0 : wd[29:12];
                ram_mib<=0;
            end
            if(wa==13'h54) ram_mib<=(|pt_base && wd<=512) ? wd[9:0] : 0;
        end
    end
    // Keep the 64 MiB pool in place for existing clients. The two
    // ordinary RAM banks (0x90000000..0x9bffffff, 0xa0000000..0xb3ffffff)
    // address one dense PS table. Compare the FULL index before narrowing
    // it for HP0, so a high or unassigned address cannot alias a grant.
    wire hp_hit=|payload[23:22];
    wire pool=payload[23:20]==4'h7;
    wire [9:0] page_mib=payload[23] ? payload[23:14]-10'd320 : {2'd0,payload[21:14]};
    wire normal=!pool && page_mib<ram_mib;
    wire shared=pool && {1'b0,payload[19:14]}<hp_mib;
    wire external=enable && request && hp_hit;
`ifdef MC_FABRIC_IRQ
    // A high level on IRQ_F2P[0] wakes the PS after the HP0 B response.
    // These five cache lines carry DISK_REQ, JOB_REQ, NET_TX, WORK_ACK
    // and NET_UP respectively (see sw/mc_platform.h). Only pool offsets,
    // never general RAM or a user buffer, can signal a device event.
    reg ps_watch,ps_armed;
    wire ps_control=commit && wa==13'h60;
    always @(posedge clk) begin
        if(reset || !enable) ps_watch<=0;
        else if(external) begin
            case(payload[19:0])
            20'd2,20'd4,20'd6,20'd15,20'd17: ps_watch<=shared && payload[PA-6];
            default: ps_watch<=0;
            endcase
        end
        if(reset || !hp_mib) ps_armed<=0;
        else if(ps_control) ps_armed<=wd[0];
        // A new completion on the same edge as an ACK wins. Masking
        // the source or stopping the guest always deasserts the line.
        if(reset || !enable || !hp_mib || (ps_control && !wd[0])) fabric_irq<=0;
        else if(hp_done && !hp_error && ps_watch && (ps_armed || ps_control)) fabric_irq<=1;
        else if(ps_control) fabric_irq<=0;
    end
`endif
    always @(posedge clk) begin
        if(reset) range_error<=0;
        else if(external && !normal && !shared) range_error<=1;
    end
    wire [17:0] hp_page=hp_base+{4'b0,payload[19:6]};
    mc_hp0 window(
        .start(external && (normal || shared)),.store(payload[PA-6]),
        .translate(normal),.clear_maps(!enable),
        .addr(normal ? {3'd0,page_mib[8:0],payload[13:0],6'd0} : {2'b0,hp_page,payload[5:0],6'd0}),
        .data_in(core_data),.data_out(hp_data),
        .ram_enable(hp_en),.ram_write(hp_we),.ram_index(hp_idx),
        .done(hp_done),.error(hp_error),.busy(hp_busy),.*);
    assign ram_enable=mig_enable || hp_en;
    assign ram_write=mig_write || hp_we;
    assign ram_index=hp_en ? hp_idx : mig_index;
    assign fill_data=hp_we ? hp_data : rbus;
    assign done=mig_done || hp_done;
    assign error=mig_error || hp_error || range_error;
`else
    wire hp_hit=1'b0;
    assign {ram_enable,ram_write,ram_index,done,error}={mig_enable,mig_write,mig_index,mig_done,mig_error};
    assign fill_data=rbus;
`endif
    mc_line_ui port(
        .clk(clk),.reset(reset),.start(enable ? request && !hp_hit : state==ISSUE),
        .store(enable ? payload[PA-6] : upload),.addr(enable ? payload[21:0] : {page,line}),
        .data_in(enable ? core_data : host_data),.ram_write(mig_write),
        .ram_enable(mig_enable),.ram_index(mig_index),
        .done(mig_done),.error(mig_error),
        .app_addr(app_addr),.app_cmd(app_cmd),.app_en(app_en),.app_rdy(app_rdy),
        .app_wdf_data(app_wdf_data),.app_wdf_wren(app_wdf_wren),.app_wdf_rdy(app_wdf_rdy),
        .app_rd_data_valid(app_rd_data_valid),.app_rd_data_end(app_rd_data_end));

    wire [7:0] tx,rx,ch;
    wire full,empty,rx_full,rx_empty,tx_b,rx_b,rx_wr_b,tx_rd_b;
    wire tx_valid,rx_take;
    wire can_tx=!full && !tx_b;
    wire can_rx=!rx_full && !rx_wr_b;
    wire can_read=!empty && !tx_rd_b;
    // If the producer withdraws a timed-out byte before acceptance,
    // mark the next delivered byte in the spare parity bit of BRAM.
    // This preserves framing across clock domains even after the
    // cumulative diagnostic counter has saturated.
    reg tx_blocked,tx_gap;
    wire ch_gap;
    always @(posedge core_clk) begin
        if(stopped) begin tx_blocked<=0; tx_gap<=0; end
        else begin
            tx_blocked<=tx_valid && !can_tx;
            if(tx_blocked && !tx_valid) tx_gap<=1;
            else if(tx_valid && can_tx) tx_gap<=0;
        end
    end
    xpm_fifo_async #(.FIFO_MEMORY_TYPE("block"),.FIFO_WRITE_DEPTH(4096),
        .READ_MODE("fwft"),.FIFO_READ_LATENCY(0),.USE_ADV_FEATURES("0000"),
        .READ_DATA_WIDTH(9),.WRITE_DATA_WIDTH(9)) console_tx(
        .rst(stopped),.wr_clk(core_clk),.din({tx_gap,tx}),.wr_en(tx_valid && can_tx),
        .wr_rst_busy(tx_b),.full(full),.rd_clk(clk),.rd_rst_busy(tx_rd_b),
        .dout({ch_gap,ch}),.empty(empty),.rd_en(read && ra==16 && can_read),
        .injectsbiterr(1'b0),.injectdbiterr(1'b0),.sleep(1'b0));
    xpm_fifo_async #(.FIFO_MEMORY_TYPE("block"),.FIFO_WRITE_DEPTH(512),
        .READ_MODE("fwft"),.FIFO_READ_LATENCY(0),.USE_ADV_FEATURES("0000"),
        .READ_DATA_WIDTH(8),.WRITE_DATA_WIDTH(8)) console_rx(
        .rst(!enable),.wr_clk(clk),.din(wd[7:0]),.wr_en(commit && wa==16 && can_rx),
        .wr_rst_busy(rx_wr_b),.full(rx_full),.rd_clk(core_clk),.rd_rst_busy(rx_b),
        .dout(rx),.empty(rx_empty),.rd_en(rx_take && !rx_empty && !rx_b),
        .injectsbiterr(1'b0),.injectdbiterr(1'b0),.sleep(1'b0));

    wire halt;
    wire [31:0] online;
    wire [63:0] ticks;
    wire [31:0] pc,ins,badaddr,last_cause,debug,misses;
    mc_soc #(.N(N),.PA(PA)) soc(.clk(core_clk),.reset(stopped),
`ifdef MC_PL_I2C
        .i2c_in(i2c_in), .i2c_float(i2c_float),
`endif
`ifdef MC_HP0
        .host_event(notice^seen),
`endif
        .entry(linux_sel ? 32'h80400000 : 32'h80000000),
        .tx_ready(can_tx),.rx_valid(!rx_empty && !rx_b),.rx_data(rx),
        .tx_valid(tx_valid),.tx_data(tx),.rx_take(rx_take),.halt(halt),
        .online(online),.ticks(ticks),.pc(pc),.ins(ins),.badaddr(badaddr),
        .last_cause(last_cause),.debug(debug),.misses(misses),
        .dram_start(dram_start),.dram_store(dram_store),.dram_addr(dram_addr),
        .dram_we(dram_we),.dram_widx(dram_widx),.dram_wdata(dram_wdata),
        .dram_done(dram_done),.dram_ridx(dram_ridx),.dram_rdata(rb[31:0]));

    wire [288:0] snapshot;
    reg [288:0] sample;
    reg exporting=0;
    wire exported;
    always @(posedge core_clk) begin
        if(exported) exporting<=0;
        else if(!exporting) begin
            sample<={halt,online,misses,debug,last_cause,badaddr,ins,pc,ticks};
            exporting<=1;
        end
    end
    xpm_cdc_handshake #(.WIDTH(289),.DEST_EXT_HSK(0),.INIT_SYNC_FF(1)) debug_sync(
        .src_clk(core_clk),.src_in(sample),.src_send(exporting),.src_rcv(exported),
        .dest_clk(clk),.dest_out(snapshot),.dest_req(),.dest_ack(1'b0));
    assign halted=snapshot[288];
    localparam [7:0] CORES=N;
    always @* case(ra)
      0: rd=32'h4d430200 | {24'b0,CORES};
      4: rd={25'b0,can_rx,can_read,error,halted,enable,busy,calib};
      8: rd={4'd0,page,12'd0};
      12: rd=snapshot[287:256];
      16: rd={22'b0,ch_gap,can_read,ch};
      24: rd=q;
      32: rd=snapshot[31:0];
      36: rd=snapshot[63:32];
      40: rd=snapshot[95:64];
      44: rd=snapshot[127:96];
      48: rd=snapshot[159:128];
      52: rd=snapshot[191:160];
      56: rd=snapshot[223:192];
      60: rd=snapshot[255:224];
`ifdef MC_HP0
      64: rd=32'h4d434832; // MCH2
      68: rd={2'b0,hp_base,12'b0};
      72: rd={25'b0,hp_mib};
      76: rd={29'b0,range_error,hp_error,hp_busy};
      80: rd={2'b0,pt_base,12'b0};
      84: rd={22'b0,ram_mib};
`ifdef MC_FABRIC_IRQ
      92: rd=32'd7; // additionally bit 1: HP0 writes -> fabric IRQ
      96: rd={30'd0,fabric_irq,ps_armed};
`else
      92: rd=32'd5; // bit 0: GP0 -> supervisor IRQ, bit 2: 512 MiB RAM
`endif
`endif
      default: rd=0;
    endcase
endmodule
