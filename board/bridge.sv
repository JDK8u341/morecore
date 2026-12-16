// All crossings between the 100 MHz memory/GP0 domain and the core
// domain use XPM handshakes or asynchronous FIFOs. A dual-port RAM
// transfers line data under control of the request and reply handshakes.
module mc_bridge #(parameter N=14)(
    input wire clk,core_clk,reset,calib,
    input wire commit,read,
    input wire [12:0] wa,ra,
    input wire [31:0] wd,
    output reg [31:0] rd,
    output wire running,
    output wire [27:0] awaddr,araddr,
    output wire awvalid,arvalid,wvalid,bready,rready,
    input wire awready,arready,wready,bvalid,rvalid,rlast,
    input wire [1:0] bresp,resp,
    input wire [3:0] bid,readid,
    input wire [127:0] rbus,
    output wire [127:0] wbus,
    output wire wlast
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
    wire [31:0] response_data;
    reg send=0,reply=0;
    wire ack,reply_ack,request;
    wire [22:0] payload;
    wire done,error,response_error;
    wire ram_enable,ram_write;
    wire [1:0] ram_index;
    wire [127:0] host_data,core_data;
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
        .bi(ram_index),.b_in(rbus),.b_out(core_data));
    xpm_cdc_handshake #(.WIDTH(23),.DEST_EXT_HSK(0),.INIT_SYNC_FF(1),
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
    mc_line_ram #(.W(10)) page_buffer(
        .aclk(clk),.aen(!busy && !enable),.awrite(stage_host),
        .ai(stage_host ? wa[11:2] : inspect),.a_in(wd),.a_out(q),
        .bclk(clk),.ben(!enable && ram_enable),.bwrite(ram_write),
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
    mc_line_axi port(
        .clk(clk),.reset(reset),.start(enable ? request : state==ISSUE),
        .store(enable ? payload[22] : upload),.addr(enable ? payload[21:0] : {page,line}),
        .data_in(enable ? core_data : host_data),.ram_write(ram_write),
        .ram_enable(ram_enable),.ram_index(ram_index),
        .done(done),.error(error),.awaddr(awaddr),.araddr(araddr),
        .awvalid(awvalid),.arvalid(arvalid),.wvalid(wvalid),.bready(bready),.rready(rready),
        .awready(awready),.arready(arready),.wready(wready),.bvalid(bvalid),.rvalid(rvalid),.rlast(rlast),
        .bresp(bresp),.resp(resp),.bid(bid),.readid(readid),.wbus(wbus),.wlast(wlast));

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
      0: rd=32'h4d430200 | {24'b0,CORES};
      4: rd={25'b0,can_rx,can_read,error,halted,enable,busy,calib};
      8: rd={4'd0,page,12'd0};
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
