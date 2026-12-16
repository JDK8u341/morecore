// All crossings between the 100 MHz memory/GP0 domain and the core
// domain use XPM handshakes or asynchronous FIFOs. Pass a complete
// cache line with the request and response. The memory port holds its
// selected 128-bit beat while the write channel is backpressured.
module mc_bridge #(parameter N=28)(
    input wire clk,core_clk,reset,calib,
    input wire commit,read,
    input wire [12:0] wa,ra,
    input wire [31:0] wd,
    output reg [31:0] rd,
    output wire running,
    output wire [26:0] app_addr,
    output wire [2:0] app_cmd,
    output wire app_en,app_wdf_wren,
    output wire [127:0] app_wdf_data,
    input wire [127:0] rbus,
    input wire app_rdy,app_wdf_rdy,app_rd_data_valid,app_rd_data_end
);
    wire command=commit && wa==4;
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
    wire [27:6] dram_addr;
    wire [3:0] dram_widx,dram_ridx;
    wire [31:0] dram_wdata;
    reg [31:0] rb;
    reg [31:0] response_data;
    // All sixteen words arrive in ascending index order before a store.
    (* shreg_extract="no" *) reg [511:0] tx_line;
    (* shreg_extract="no" *) reg [511:0] rx_line;
    wire [511:0] write_line,read_line;
    reg [127:0] core_data;
    reg send=0,reply=0;
    wire ack,reply_ack,request;
    wire [22:0] payload;
    wire done,error,response_error;
    wire ram_enable,ram_write;
    wire [1:0] ram_index;
    wire [127:0] host_data;
    reg [3:0] fetch_word;
    wire prefetch=response_valid && !dram_store && !response_error;
    always @(posedge core_clk) begin
        // Fetch word zero one cycle before the L2 sees completion. L2
        // consumes sixteen consecutive words. Register the selector output
        // before driving the high-fanout shared cache write port.
        dram_done<=response_valid && !response_error;
        if(stopped || ack) send<=0;
        else if(dram_start) send<=1;
        if(stopped) fetch_word<=0;
        else if(prefetch || fetch_word!=0) fetch_word<=fetch_word+1;
        if(dram_we) tx_line<={dram_wdata,tx_line[511:32]};
        if(prefetch || |fetch_word) response_data<=read_line[32*fetch_word+:32];
        rb<=response_data;
    end
    always @(posedge clk) begin
        if(enable && ram_write) rx_line<={rbus,rx_line[511:128]};
        if(enable && ram_enable && !ram_write) core_data<=write_line[128*ram_index+:128];
    end
`ifndef SYNTHESIS
    reg [4:0] words;
    always @(posedge core_clk) begin
        if(stopped) words<=0;
        else if(dram_we) begin
            if(words!=dram_widx || words>=16) $fatal(1,"nonsequential writeback");
            words<=words+1;
        end else if(dram_start && dram_store) begin
            if(words!=16) $fatal(1,"incomplete L2 writeback");
            words<=0;
        end
    end
`endif
    xpm_cdc_handshake #(.WIDTH(535),.DEST_EXT_HSK(0),.INIT_SYNC_FF(1),
        .DEST_SYNC_FF(3),.SRC_SYNC_FF(3)) request_sync(
        .src_clk(core_clk),.src_in({tx_line,dram_store,dram_addr}),.src_send(send),.src_rcv(ack),
        .dest_clk(clk),.dest_out({write_line,payload}),.dest_req(request),.dest_ack(1'b0));
    always @(posedge clk) begin
        if(reset || reply_ack) reply<=0;
        else if(enable && done) reply<=1;
    end
    xpm_cdc_handshake #(.WIDTH(513),.DEST_EXT_HSK(0),.INIT_SYNC_FF(1),
        .DEST_SYNC_FF(3),.SRC_SYNC_FF(3)) response_sync(
        .src_clk(clk),.src_in({rx_line,error}),.src_send(reply),.src_rcv(reply_ack),
        .dest_clk(core_clk),.dest_out({read_line,response_error}),.dest_req(response_valid),.dest_ack(1'b0));

    // GP0 page buffer. Host writes/reads aligned 32-bit singles. For a
    // readback the buffer data latch at 0x18 follows the index at 0x14.
    localparam IDLE=0,ISSUE=1,WAIT=2;
    reg [1:0] state;
    reg [27:9] page;
    reg [2:0] line;
    reg [6:0] inspect;
    reg upload;
    wire [31:0] q;
    wire busy=state!=IDLE;
    wire stage_host=commit && wa[12] && !enable && !busy;
    // Eight 512-byte transfers implement a full 4 KiB host page.
    // The guest's sixteen-word line and AXI burst are unchanged.
    mc_host_ram page_buffer(
        .aclk(clk),.aen(!busy && !enable),.awrite(stage_host),
        .ai(stage_host ? wa[8:2] : inspect),.a_in(wd),.a_out(q),
        .ben(!enable && ram_enable),.bwrite(ram_write),
        .bi({line,ram_index}),.b_in(rbus),.b_out(host_data));
    wire halted;
    always @(posedge clk) begin
        if(reset) begin
            state<=IDLE; enable<=0; linux_boot<=0; page<=0; inspect<=0;
        end else case(state)
          IDLE: begin
              if(commit && wa==8 && !enable) page<=wd[27:9];
              if(commit && wa==20) inspect<=wd[6:0];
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
              state<=line==7 ? IDLE : ISSUE;
          end
          default: state<=IDLE;
        endcase
    end
    mc_line_ui port(
        .clk(clk),.reset(reset),.start(enable ? request : state==ISSUE),
        .store(enable ? payload[22] : upload),.addr(enable ? payload[21:0] : {page,line}),
        .data_in(enable ? core_data : host_data),.ram_write(ram_write),
        .ram_enable(ram_enable),.ram_index(ram_index),
        .done(done),.error(error),
        .app_addr(app_addr),.app_cmd(app_cmd),.app_en(app_en),.app_rdy(app_rdy),
        .app_wdf_data(app_wdf_data),.app_wdf_wren(app_wdf_wren),.app_wdf_rdy(app_wdf_rdy),
        .app_rd_data_valid(app_rd_data_valid),.app_rd_data_end(app_rd_data_end));

    wire [7:0] tx,rx,ch;
    wire full,empty,rx_full,rx_empty,tx_b,rx_b,rx_wr_b,tx_rd_b;
    wire tx_valid,rx_take;
    wire can_tx=!full && !tx_b;
    wire can_rx=!rx_full && !rx_wr_b;
    wire can_read=!empty && !tx_rd_b;
    xpm_fifo_async #(.FIFO_MEMORY_TYPE("block"),.FIFO_WRITE_DEPTH(4096),
        .READ_MODE("fwft"),.FIFO_READ_LATENCY(0),.USE_ADV_FEATURES("0000"),
        .READ_DATA_WIDTH(8),.WRITE_DATA_WIDTH(8)) console_tx(
        .rst(stopped),.wr_clk(core_clk),.din(tx),.wr_en(tx_valid && can_tx),
        .wr_rst_busy(tx_b),.full(full),.rd_clk(clk),.rd_rst_busy(tx_rd_b),
        .dout(ch),.empty(empty),.rd_en(read && ra==16 && can_read),
        .injectsbiterr(1'b0),.injectdbiterr(1'b0),.sleep(1'b0));
    xpm_fifo_async #(.FIFO_MEMORY_TYPE("distributed"),.FIFO_WRITE_DEPTH(512),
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
    mc_soc #(.N(N)) soc(.clk(core_clk),.reset(stopped),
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
      0: rd=32'h4d430300 | {24'b0,CORES};
      4: rd={25'b0,can_rx,can_read,error,halted,enable,busy,calib};
      8: rd={4'd0,page,9'd0};
      12: rd=snapshot[287:256];
      16: rd={23'b0,can_read,ch};
      24: rd=q;
      32: rd=snapshot[31:0];
      36: rd=snapshot[63:32];
      40: rd=snapshot[95:64];
      44: rd=snapshot[127:96];
      48: rd=snapshot[159:128];
      52: rd=snapshot[191:160];
      56: rd=snapshot[223:192];
      60: rd=snapshot[255:224];
      default: rd=0;
    endcase
endmodule
