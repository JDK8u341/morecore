// Ordered port to the two-way, write-back L2. The line stays open
// until the next start. Reads are pipelined, with latency two clocks.
module mc_l2 #(parameter L=17,PA=28)(
    input wire clk,reset,
    input wire start,modify,overwrite,purge,
    input wire look,accept,discard,
    output reg available,
    input wire [PA-1:6] addr,
    output reg ready,initialized,
    output wire refill_word,
    input wire [3:0] ridx,
    output reg [31:0] rdata,
    input wire wen,
    input wire [3:0] widx,
    input wire [31:0] wdata,
    output reg dram_start,dram_store,
    output reg [PA-1:6] dram_addr,
    output reg dram_we,
    output reg [3:0] dram_widx,
    output reg [31:0] dram_wdata,
    input wire dram_done,
    output wire [3:0] dram_ridx,
    input wire [31:0] dram_rdata,
    output reg [31:0] misses
);
    localparam IDLE=0, INIT=1, LOOK=2, CHECK=3, DUMP=4, STORE=5, WAIT_B=6,
               READ=7, WAIT_R=8, REFILL=9, FINISH=10;
    reg [3:0] state;
    reg [4:0] count;
    reg [PA-1:6] line;
    reg mod_line,full,flushing;
    // Both tags, both valid/dirty pairs and one LRU bit fit one
    // 1024 x 36 BRAM at 128 KiB. Only the selected way uses the data
    // port. No extra data banks or speculative DDR reads are needed.
    reg [L-2:6] clear_idx;
    localparam T=PA+1-L;
    localparam W=T+2;
    (* ram_style="block" *) reg [2*W:0] tags [0:(1<<(L-7))-1];
    (* ram_style="block" *) reg [31:0] data [0:(1<<(L-2))-1];
    reg [2*W:0] meta;
    reg way;
    wire [W-1:0] m0=meta[W-1:0],m1=meta[2*W-1:W];
    wire [T-1:0] tag=line[PA-1:L-1];
    wire hit0=m0[T+1] && m0[T-1:0]==tag;
    wire hit1=m1[T+1] && m1[T-1:0]==tag;
    wire replace1=m0[T+1] && (!m1[T+1] || meta[2*W]);
    wire evict_dirty=m0[T+1] && m1[T+1] && (meta[2*W] ? m1[T] : m0[T]);
    wire [W-1:0] install={!flushing,mod_line,tag};
    wire [2*W:0] next_meta={!way,way ? install : m1,way ? m0 : install};
    wire [L-2:6] tind=state==INIT ? clear_idx : (start || look) ? addr[L-2:6] : line[L-2:6];
    wire [L-1:2] ri={way,line[L-2:6],state==DUMP ? count[3:0] : ridx};
    wire [L-1:2] wi={way,line[L-2:6],state==REFILL ? count[3:0] : widx};
    reg [31:0] rpipe;
    // Keep the 32 counter enables off the tag BRAM -> hit comparator
    // path. Even a full overwrite spends one more cycle in FINISH.
    reg count_miss;
    assign dram_ridx=count[3:0];
    assign refill_word=state==REFILL;
    always @(posedge clk) begin
        count_miss<=!reset && state==CHECK && !flushing && !(hit0 || hit1);
        if(reset) misses<=0;
        else if(count_miss) misses<=misses+1;
    end
    always @(posedge clk) begin
        if(state==INIT || state==FINISH)
            tags[tind]<=state==INIT ? 0 : next_meta;
        meta<=tags[tind];
        rpipe<=data[ri];
        rdata<=rpipe;
        if(state==REFILL || wen) data[wi]<=state==REFILL ? dram_rdata : wdata;
    end
    always @(posedge clk) begin
        ready<=0; dram_start<=0; dram_we<=0;
        if(discard) available<=0;
        if(reset) begin
            state<=INIT; initialized<=0; clear_idx<=0; available<=0;
        end else case(state)
          INIT: begin
              clear_idx<=clear_idx+1;
              if(&clear_idx) begin state<=IDLE; initialized<=1; end
          end
          // An L1 probe and an L2 tag read can run together. Merely
          // select the data port. No replacement, dirty bit, LRU or DDR
          // traffic changes until the coherence sequencer accepts it.
          IDLE: if(look) begin
              line<=addr; available<=0; state<=LOOK;
          end else if(start) begin
              available<=0; line<=addr; full<=overwrite; flushing<=purge;
              mod_line<=accept ? mod_line : modify;
              state<=accept ? FINISH : CHECK;
          end
          LOOK: begin
              way<=hit1; available<=hit0 || hit1;
              mod_line<=(hit0 && m0[T]) || (hit1 && m1[T]);
              state<=IDLE;
          end
          CHECK: begin
              way<=hit1 || (!hit0 && replace1);
              if(flushing) begin
                  // A miss must never evict an unrelated line or fetch
                  // data owned by the PS. Wait for B before reporting a
                  // dirty line safely transferred to the other processor.
                  count<=0;
                  if((hit0 && m0[T]) || (hit1 && m1[T])) state<=DUMP;
                  else if(hit0 || hit1) state<=FINISH;
                  else begin ready<=1; state<=IDLE; end
              end else if(hit0 || hit1) begin
                  mod_line<=mod_line || (hit0 && m0[T]) || (hit1 && m1[T]);
                  state<=FINISH;
              end else begin
                  count<=0;
                  if(evict_dirty) state<=DUMP;
                  else state<=full ? FINISH : READ;
              end
          end
          DUMP: begin
              dram_addr<={way ? m1[T-1:0] : m0[T-1:0],line[L-2:6]};
              count<=count+1;
              if(count>=2) begin
                  dram_wdata<=rdata; dram_widx<=count[3:0]-4'd2; dram_we<=1;
              end
              if(count==17) state<=STORE;
          end
          STORE: begin dram_start<=1; dram_store<=1; state<=WAIT_B; end
          WAIT_B: if(dram_done) state<=full || flushing ? FINISH : READ;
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
`ifndef SYNTHESIS
    always @(posedge clk) begin
        if(!reset && discard && (look || start || state!=IDLE))
            $fatal(1,"invalid cancel of L2 lookup");
        if(!reset && look && (start || state!=IDLE || wen || available))
            $fatal(1,"overlapping speculative L2 request");
        if(!reset && start && accept && (!available || overwrite || modify || purge ||
           addr!==line || !(hit0 ^ hit1) || way!==hit1 ||
           mod_line!==((hit0 && m0[T]) || (hit1 && m1[T]))))
            $fatal(1,"L2 speculative hit mismatch %x != %x, hit %b%b, way %b, modify %b, purge %b, dirty %b%b, keep %b",
                   addr,line,hit1,hit0,way,modify,purge,m1[T],m0[T],mod_line);
        if(!reset && start && state!=IDLE) $fatal(1,"overlapping L2 requests");
        if(!reset && state==CHECK && hit0 && hit1) $fatal(1,"duplicate L2 tags");
    end
`endif
endmodule
