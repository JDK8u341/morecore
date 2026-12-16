// Single ordered port to the shared write-back cache. The line stays open
// until the next start. Reads are pipelined, with latency two clocks.
module mc_l2 #(parameter L=17)(
    input wire clk,reset,
    input wire start,modify,overwrite,
    input wire [27:6] addr,
    output reg ready,initialized,
    input wire [3:0] ridx,
    output reg [31:0] rdata,
    input wire wen,
    input wire [3:0] widx,
    input wire [31:0] wdata,
    output reg dram_start,dram_store,
    output reg [27:6] dram_addr,
    output reg dram_we,
    output reg [3:0] dram_widx,
    output reg [31:0] dram_wdata,
    input wire dram_done,
    output wire [3:0] dram_ridx,
    input wire [31:0] dram_rdata,
    output reg [31:0] misses
);
    localparam IDLE=0, INIT=1, TAG=2, CHECK=3, DUMP=4, STORE=5, WAIT_B=6,
               READ=7, WAIT_R=8, REFILL=9, FINISH=10;
    reg [3:0] state;
    reg [4:0] count;
    reg [27:6] line;
    reg mod_line,full;
    reg [L-1:6] clear_idx;
    localparam T=28-L;
    (* ram_style="block" *) reg [T+1:0] tags [0:(1<<(L-6))-1];
    (* ram_style="block" *) reg [31:0] data [0:(1<<(L-2))-1];
    reg [T+1:0] meta;
    wire hit=meta[T+1] && meta[T-1:0]==line[27:L];
    wire [L-1:6] tind=state==INIT ? clear_idx : line[L-1:6];
    wire [L-1:2] ri={line[L-1:6],state==DUMP ? count[3:0] : ridx};
    wire [L-1:2] wi={line[L-1:6],state==REFILL ? count[3:0] : widx};
    reg [31:0] rpipe;
    assign dram_ridx=count[3:0];
    always @(posedge clk) begin
        if(state==INIT || state==FINISH)
            tags[tind]<=state==INIT ? 0 : {1'b1,mod_line,line[27:L]};
        meta<=tags[tind];
        rpipe<=data[ri];
        rdata<=rpipe;
        if(state==REFILL || wen) data[wi]<=state==REFILL ? dram_rdata : wdata;
    end
    always @(posedge clk) begin
        ready<=0; dram_start<=0; dram_we<=0;
        if(reset) begin
            state<=INIT; initialized<=0; clear_idx<=0; misses<=0;
        end else case(state)
          INIT: begin
              clear_idx<=clear_idx+1;
              if(&clear_idx) begin state<=IDLE; initialized<=1; end
          end
          IDLE: if(start) begin
              line<=addr; mod_line<=modify; full<=overwrite; state<=TAG;
          end
          TAG: state<=CHECK;
          CHECK: begin
              // Speculatively latch the possible writeback address. A
              // DRAM request still requires a dirty miss and the full dump.
              dram_addr<={meta[T-1:0],line[L-1:6]};
              if(hit) begin
                  mod_line<=mod_line || meta[T]; state<=FINISH;
              end else begin
                  misses<=misses+1; count<=0;
                  if(meta[T+1] && meta[T]) state<=DUMP;
                  else state<=full ? FINISH : READ;
              end
          end
          DUMP: begin
              count<=count+1;
              if(count>=2) begin
                  dram_wdata<=rdata; dram_widx<=count[3:0]-4'd2; dram_we<=1;
              end
              if(count==17) state<=STORE;
          end
          STORE: begin dram_start<=1; dram_store<=1; state<=WAIT_B; end
          WAIT_B: if(dram_done) state<=full ? FINISH : READ;
          READ: begin
              dram_addr<=line; dram_start<=1; dram_store<=0; state<=WAIT_R;
          end
          WAIT_R: if(dram_done) begin count<=0; state<=REFILL; end
          REFILL: begin
              count<=count+1;
              if(count==15) state<=FINISH;
          end
          FINISH: begin ready<=1; state<=IDLE; end
          default: state<=INIT;
        endcase
    end
endmodule
