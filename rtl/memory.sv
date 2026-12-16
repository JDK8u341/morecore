// Central coherence sequencer. At most one hart may own a writable line.
// For a D refill send probes on consecutive cycles to disjoint sets of
// harts. Both may return dirty data. The victim and the target still
// drain in order, with a separate L2 lookup for each address.
// An L2 eviction need not be inclusive: every read probes L1 before use.
module mc_memory #(parameter N=26,L=17)(
    input wire clk,reset,
    input wire start,
    input wire [2:0] op,
    input wire [N-1:0] who,
    input wire [27:0] addr,
    input wire [31:0] wdata,
    output reg ready,
    output wire initialized,
    output reg [31:0] rdata,
    output reg [N-1:0] sel,
    output reg [4:0] cmd,
    output reg [9:0] idx,
    output reg [31:0] din,
    input wire [31:0] result,
    output wire dram_start,dram_store,
    output wire [27:6] dram_addr,
    output wire dram_we,
    output wire [3:0] dram_widx,
    output wire [31:0] dram_wdata,
    input wire dram_done,
    output wire [3:0] dram_ridx,
    input wire [31:0] dram_rdata,
    output wire [31:0] misses
);
    `include "link.svh"
    localparam S_IDLE=0, S_PROBE=1, S_RESP=2, S_WAIT=3, S_OPEN=4,
        S_CHECK=5, S_DRAIN=6, S_FILL=7, S_TAG=8, S_READ=9, S_END=10,
        S_COMPARE=11, S_UPDATE=12, S_PEER=13;
    reg [3:0] state;
    reg [4:0] cnt;
    reg [2:0] operation;
    reg [27:0] a;
    reg [N-1:0] master;
    reg first,recall,peer_dirty,reuse;
    reg [15:0] ppn;
    wire refill=operation==REFILL_D || operation==REFILL_X;
    wire [N-1:0] scope=first ? master : refill ? ~master : {N{1'b1}};
    wire exclusive=operation==REFILL_X || operation==EXCLUSIVE;
    reg [31:0] update_value;
    wire update=state==S_UPDATE;
    wire writing=state==S_DRAIN && cnt>=LINK+1;
    wire l2_ready;
    wire [31:0] rd;
    wire word_op=operation==LOAD || operation==EXCLUSIVE;
    wire [3:0] rword=state==S_FILL ? cnt[3:0] : word_op ? a[5:2] : 4'd0;
    wire [3:0] wword=update ? a[5:2] : cnt[3:0]-4'd6;
    mc_l2 #(.L(L)) cache(
        .clk(clk),.reset(reset),.start(state==S_OPEN),
        .modify(recall || operation==EXCLUSIVE),.overwrite(recall),
        .addr({ppn,a[11:6]}),.ready(l2_ready),.initialized(initialized),
        .ridx(rword),.rdata(rd),.wen(update || writing),.widx(wword),
        .wdata(update ? update_value : result),
        .dram_start(dram_start),.dram_store(dram_store),.dram_addr(dram_addr),
        .dram_we(dram_we),.dram_widx(dram_widx),.dram_wdata(dram_wdata),
        .dram_done(dram_done),.dram_ridx(dram_ridx),.dram_rdata(dram_rdata),.misses(misses));
    always @* begin
        idx={a[11:6],4'd0}; din={16'd0,a[27:12]}; cmd=IDLE; sel=0;
        case(state)
          S_PROBE: begin cmd=first ? EVICT : exclusive ? PROBE_X : PROBE_S; sel=scope; end
          S_COMPARE: if(first) begin cmd=exclusive ? PROBE_X : PROBE_S; sel=~master; end
          S_RESP: begin cmd=PROBE_RESULT; sel=scope; end
          S_WAIT: if(first && cnt==LINK-1) begin cmd=PROBE_RESULT; sel=~master; end
          S_DRAIN: if(cnt<16) begin cmd=DRAIN; sel=scope; idx[3:0]=cnt[3:0]; end
          S_FILL: if(cnt>=2) begin
              cmd=operation==REFILL_I ? IWORD : DWORD;
              sel=master; din=rd; idx[3:0]=cnt[3:0]-4'd2;
          end
          S_TAG: begin
              sel=master; cmd=operation==REFILL_I ? ITAG : DTAG;
              din[16]=exclusive;
          end
          default: ;
        endcase
    end
    always @(posedge clk) begin
        ready<=0;
        if(reset) state<=S_IDLE;
        else case(state)
          S_IDLE: if(start) begin
              master<=who; a<=addr; operation<=op; update_value<=wdata;
              first<=op==REFILL_D || op==REFILL_X;
              state<=op==UPDATE ? S_UPDATE : S_PROBE;
          end
          S_UPDATE: state<=S_END;
          S_PROBE: state<=S_COMPARE;
          S_COMPARE: state<=S_RESP;
          S_RESP: begin cnt<=LINK-1; state<=S_WAIT; end
          S_WAIT: begin
              cnt<=cnt-1;
              if(cnt==0) begin
                  // An upgrade can keep a clean local line if peers
                  // confirm there is no other dirty copy. All probes
                  // have retired before the exclusive tag is restored.
                  reuse<=result[30] && !result[31] && operation==REFILL_X;
                  recall<=result[31];
                  ppn<=result[31] ? result[15:0] : a[27:12];
                  state<=first ? S_PEER : S_OPEN;
              end
          end
          S_PEER: begin
              // A dirty victim takes precedence. Delay draining a second
              // dirty line until the evicted line is safe in L2.
              peer_dirty<=result[31];
              if(!recall) begin first<=0; recall<=result[31]; end
              state<=reuse && !result[31] ? S_TAG : S_OPEN;
`ifndef SYNTHESIS
              if(result[31] && result[15:0]!=a[27:12]) $fatal(1,"peer replied for wrong page");
              if(result[31] && recall && result[15:0]==ppn) $fatal(1,"two exclusive owners");
`endif
          end
          S_OPEN: state<=S_CHECK;
          S_CHECK: if(l2_ready) begin
              // The L2 has already sampled the first read index by
              // FINISH. After a drain keep both pipeline warmup clocks.
              cnt<=recall ? 0 : word_op ? 2 : 1;
              state<=recall ? S_DRAIN : word_op ? S_READ : S_FILL;
          end
          S_DRAIN: begin
              cnt<=cnt+1;
              if(cnt==15+LINK+1) begin
                  cnt<=0;
                  if(first) begin
                      first<=0; recall<=peer_dirty; ppn<=a[27:12]; state<=S_OPEN;
                  end
                  else state<=(operation==LOAD || operation==EXCLUSIVE) ? S_READ : S_FILL;
              end
          end
          S_READ: begin
              cnt<=cnt+1;
              if(cnt==2) begin rdata<=rd; state<=S_END; end
          end
          S_FILL: begin cnt<=cnt+1; if(cnt==17) state<=S_TAG; end
          S_TAG: state<=S_END;
          S_END: begin ready<=1; state<=S_IDLE; end
          default: state<=S_IDLE;
        endcase
    end

`ifndef SYNTHESIS
    // Verify that the coherence stress image actually exercises the
    // path where two distinct dirty lines drain in succession.
    integer pair_count;
    always @(posedge clk) begin
        if(reset) pair_count<=0;
        else if(state==S_PEER && recall && result[31]) pair_count<=pair_count+1;
    end
    final begin
        if($test$plusargs("check_pair")!=0) begin
            $display("Double dirty recall events %0d",pair_count);
            if(pair_count==0) $fatal(1,"no simultaneous dirty pair exercised");
        end
    end
`endif
endmodule
