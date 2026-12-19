// Small transaction-level stand-ins only for the open-source bridge test.
// The board uses AMD's XPM implementations, never these modules.
`timescale 1ns/1ps
module xpm_cdc_single #(parameter DEST_SYNC_FF=4,INIT_SYNC_FF=1)(
    input wire src_clk,src_in,dest_clk,output wire dest_out);
    reg hold=0;
    reg [DEST_SYNC_FF-1:0] q=0;
    always @(posedge src_clk) hold<=src_in;
    always @(posedge dest_clk) q<={q[DEST_SYNC_FF-2:0],hold};
    assign dest_out=q[DEST_SYNC_FF-1];
endmodule
module xpm_cdc_handshake #(parameter WIDTH=1,DEST_EXT_HSK=0,INIT_SYNC_FF=1,
                           DEST_SYNC_FF=4,SRC_SYNC_FF=4)(
    input wire src_clk,input wire [WIDTH-1:0] src_in,
    input wire src_send,output wire src_rcv,input wire dest_clk,
    output reg [WIDTH-1:0] dest_out,output reg dest_req=0,input wire dest_ack);
    reg [WIDTH-1:0] hold;
    reg sent=0,accepted=0;
    wire req;
    always @(posedge src_clk) begin
        sent<=src_send;
        if(src_send && !sent) begin
            if(src_rcv) $fatal(1,"handshake reused before it was idle");
            hold<=src_in;
        end
    end
    xpm_cdc_single #(.DEST_SYNC_FF(DEST_SYNC_FF)) a(src_clk,src_send,dest_clk,req);
    xpm_cdc_single #(.DEST_SYNC_FF(SRC_SYNC_FF)) b(dest_clk,accepted,src_clk,src_rcv);
    always @(posedge dest_clk) begin
        dest_req<=req && !accepted;
        if(req && !accepted) dest_out<=hold;
        accepted<=req;
    end
endmodule
module xpm_fifo_async #(parameter FIFO_MEMORY_TYPE="",FIFO_WRITE_DEPTH=128,
    READ_MODE="fwft",FIFO_READ_LATENCY=0,USE_ADV_FEATURES="0000",
    READ_DATA_WIDTH=8,WRITE_DATA_WIDTH=8)(
    input wire rst,wr_clk,rd_clk,wr_en,rd_en,injectsbiterr,injectdbiterr,sleep,
    input wire [WRITE_DATA_WIDTH-1:0] din,output wire [READ_DATA_WIDTH-1:0] dout,
    output wire full,empty,wr_rst_busy,rd_rst_busy);
    localparam W=$clog2(FIFO_WRITE_DEPTH);
    reg [WRITE_DATA_WIDTH-1:0] mem[0:FIFO_WRITE_DEPTH-1];
    reg [W:0] head=0,tail=0;
    reg [W:0] read_tail=0,write_head=0,tail_q=0,head_q=0;
    always @(posedge wr_clk) begin tail_q<=tail; read_tail<=tail_q; end
    always @(posedge rd_clk) begin head_q<=head; write_head<=head_q; end
    wire [W:0] used=head-read_tail;
    assign full=used==FIFO_WRITE_DEPTH;
    assign empty=write_head==tail;
    assign wr_rst_busy=rst;
    assign rd_rst_busy=rst;
    assign dout=mem[tail[W-1:0]];
    always @(posedge wr_clk)
        if(rst) head<=0;
        else if(wr_en && !full) begin mem[head[W-1:0]]<=din; head<=head+1; end
    always @(posedge rd_clk)
        if(rst) tail<=0;
        else if(rd_en && !empty) tail<=tail+1;
endmodule
