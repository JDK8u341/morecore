// Central coherence sequencer. At most one hart may own a writable line.
// For a D refill send probes on consecutive cycles to disjoint sets of
// harts. Both may return dirty data. The victim and the target still
// drain in order, with a separate L2 lookup for each address.
// An L2 eviction need not be inclusive: every read probes L1 before use.
module mc_memory #(parameter N=26,L=17,PA=28)(
    input wire clk,reset,
    input wire start,
    input wire [2:0] op,
    input wire [N-1:0] who,
    input wire [PA-1:0] addr,
    input wire [31:0] wdata,
    output wire ready,
    output wire initialized,
    output reg [31:0] rdata,
    output reg [N-1:0] sel,
    output reg [4:0] cmd,
    output reg [9:0] idx,
    output reg [31:0] din,
    input wire [31:0] result,
    output wire dram_start,dram_store,
    output wire [PA-1:6] dram_addr,
    output wire dram_we,
    output wire [3:0] dram_widx,
    output wire [31:0] dram_wdata,
    input wire dram_done,
    output wire [3:0] dram_ridx,
    input wire [31:0] dram_rdata,
    output wire [31:0] misses
);
    localparam PN=PA-12; // physical page number bits above the 4 KiB offset
    `include "link.svh"
    localparam S_IDLE=0, S_PROBE=1, S_RESP=2, S_WAIT=3, S_OPEN=4,
        S_CHECK=5, S_DRAIN=6, S_FILL=7, S_TAG=8, S_READ=9, S_END=10,
        S_COMPARE=11, S_UPDATE=12, S_PEER=13;
    reg [3:0] state;
    // A refill has no return data. On wide builds report its last
    // command directly, so RUN can follow ITAG/DTAG in the next slot.
    // The registered fabric preserves that order all the way to L1.
    reg finished;
    assign ready=finished || (PA>28 && state==S_TAG);
    localparam S_PURGE=14, S_PURGED=15;
    reg [4:0] cnt;
    reg [2:0] operation;
    reg [PA-1:0] a;
    reg [N-1:0] master;
    reg first,recall,peer_dirty,reuse;
    reg [PN-1:0] ppn;
    wire refill=operation==REFILL_D || operation==REFILL_X;
    wire [N-1:0] scope=first ? master : refill ? ~master : {N{1'b1}};
    wire sync_line=operation==CLEAN_INVALIDATE;
    wire zero_line=PA==30 && operation==ZERO_LINE;
    wire exclusive=operation==REFILL_X || operation==EXCLUSIVE || sync_line || zero_line;
    reg [31:0] update_value;
    wire update=state==S_UPDATE;
    wire writing=state==S_DRAIN && cnt>=LINK+1;
    wire l2_ready,refill_word;
    wire [31:0] rd;
    wire word_op=operation==LOAD || operation==EXCLUSIVE;
    // Probe L2 concurrently with the L1s. The first S_OPEN either
    // consumes the warm read port or discards it on a dirty response.
    // A second S_OPEN after a drain always performs a full lookup.
    wire look=PA>28 && state==S_PROBE && (refill || operation==REFILL_I || operation==LOAD);
    wire available;
    wire accept=PA>28 && available && !recall;
    // At WAIT[1], move the port to word 1. The known hit can put the
    // first word on the link with the last probe reply, and the second
    // with OPEN. Never emit either word while an L1 has newer data.
    wire early_i=PA>28 && operation==REFILL_I && available;
    wire [3:0] rword=state==S_FILL ? cnt[3:0] :
                     word_op ? a[5:2] :
                     state==S_WAIT && early_i && cnt==1 ? 4'd1 :
                     state==S_WAIT && early_i && cnt==0 ? 4'd2 :
                     state==S_OPEN && accept ? (early_i ? 4'd3 : 4'd1) : 4'd0;
    wire [3:0] wword=update ? a[5:2] : cnt[3:0]-4'd6;
    mc_l2 #(.L(L),.PA(PA)) cache(
        .clk(clk),.reset(reset),.start(state==S_OPEN || state==S_PURGE),.purge(state==S_PURGE),
        .modify(recall || operation==EXCLUSIVE),.overwrite(recall),
        // A clean local upgrade skips S_OPEN. Expire even an unconsumed
        // match before another kind of request reaches the cache.
        .look(look),.available(available),.accept(accept),.discard(PA>28 && state==S_TAG),
        .addr({look ? a[PA-1:12] : ppn,a[11:6]}),.ready(l2_ready),.initialized(initialized),
        .refill_word(refill_word),.ridx(rword),.rdata(rd),.wen(update || writing),.widx(wword),
        .wdata(zero_line ? 32'd0 : update ? update_value : result),
        .dram_start(dram_start),.dram_store(dram_store),.dram_addr(dram_addr),
        .dram_we(dram_we),.dram_widx(dram_widx),.dram_wdata(dram_wdata),
        .dram_done(dram_done),.dram_ridx(dram_ridx),.dram_rdata(dram_rdata),.misses(misses));
    // HP0 builds: while L2 is installing a clean DDR read, the
    // requesting L1 can consume the very same 16 words. Register the
    // stream once to separate the DDR line mux from the service tree.
    // L1 still becomes valid only after L2 retires the transaction.
    // Hits, partial word operations and dirty recalls use the old port.
    localparam FORWARD_MISS=PA>28;
    reg streamed,forward_valid;
    reg [31:0] forward_data;
    reg [3:0] forward_index;
    wire forward_word=FORWARD_MISS && state==S_CHECK && refill_word &&
                      !recall && (refill || operation==REFILL_I);
    always @(posedge clk) begin
        forward_valid<=!reset && forward_word;
        forward_index<=dram_ridx;
        forward_data<=dram_rdata;
        if(reset || state==S_OPEN) streamed<=0;
        else if(forward_word) streamed<=1;
    end
    always @* begin
        idx={a[11:6],4'd0}; din={{(32-PN){1'b0}},a[PA-1:12]}; cmd=IDLE; sel=0;
        case(state)
          S_PROBE: begin cmd=first ? EVICT : exclusive ? PROBE_X : PROBE_S; sel=scope; end
          S_COMPARE: if(first) begin cmd=exclusive ? PROBE_X : PROBE_S; sel=~master; end
          S_RESP: begin cmd=PROBE_RESULT; sel=scope; end
          S_WAIT: if(first && cnt==LINK-1) begin cmd=PROBE_RESULT; sel=~master; end
                  else if(early_i && cnt==0 && !result[31]) begin
                      cmd=IWORD; sel=master; din=rd;
                  end
          S_OPEN: if(early_i && accept) begin
              cmd=IWORD; sel=master; din=rd; idx[3:0]=1;
          end
          S_DRAIN: if(!zero_line && cnt<16) begin cmd=DRAIN; sel=scope; idx[3:0]=cnt[3:0]; end
          S_CHECK: if(forward_valid) begin
              cmd=operation==REFILL_I ? IWORD : DWORD;
              sel=master; din=forward_data; idx[3:0]=forward_index;
          end
          S_FILL: if(cnt>=2) begin
              cmd=operation==REFILL_I ? IWORD : DWORD;
              sel=master; din=rd; idx[3:0]=cnt[3:0]-4'd2;
          end
          S_TAG: begin
              sel=master; cmd=operation==REFILL_I ? ITAG : DTAG;
              din[PN]=exclusive;
          end
          default: ;
        endcase
    end
    always @(posedge clk) begin
        finished<=0;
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
                  // ZERO_LINE has exclusive ownership, including over
                  // any dirty peer. Use the full-overwrite port without
                  // fetching stale DDR contents or draining a peer.
                  recall<=result[31] || zero_line;
                  ppn<=result[31] ? result[PN-1:0] : a[PA-1:12];
                  state<=first ? S_PEER : sync_line && !result[31] ? S_PURGE : S_OPEN;
              end
          end
          S_PEER: begin
              // A dirty victim takes precedence. Delay draining a second
              // dirty line until the evicted line is safe in L2.
              peer_dirty<=result[31];
              if(!recall) begin first<=0; recall<=result[31]; end
              state<=reuse && !result[31] ? S_TAG : S_OPEN;
`ifndef SYNTHESIS
              if(result[31] && result[PN-1:0]!=a[PA-1:12]) $fatal(1,"peer replied for wrong page");
              if(result[31] && recall && result[PN-1:0]==ppn) $fatal(1,"two exclusive owners");
`endif
          end
          S_OPEN: if(accept) begin
              if(operation==LOAD) begin
                  // The PTE/word has been selected for two cycles already.
                  rdata<=rd; state<=S_END;
              end else begin
                  cnt<=early_i ? 4 : 2; state<=S_FILL;
              end
          end else state<=S_CHECK;
          S_CHECK: if(l2_ready) begin
              // The L2 has already sampled the first read index by
              // FINISH. After a drain keep both pipeline warmup clocks.
              cnt<=zero_line ? LINK+1 : recall ? 0 : word_op ? 2 : 1;
              state<=streamed ? S_TAG : recall ? S_DRAIN : word_op ? S_READ : S_FILL;
          end
          S_DRAIN: begin
              cnt<=cnt+1;
              if(cnt==15+LINK+1) begin
                  cnt<=0;
                  if(first) begin
                      first<=0; recall<=peer_dirty; ppn<=a[PA-1:12]; state<=S_OPEN;
                  end
                  else if(zero_line) state<=S_END;
                  else if(sync_line) state<=S_PURGE;
                  else state<=(operation==LOAD || operation==EXCLUSIVE) ? S_READ : S_FILL;
              end
          end
          S_READ: begin
              cnt<=cnt+1;
              if(cnt==2) begin rdata<=rd; state<=S_END; end
          end
          S_FILL: begin cnt<=cnt+1; if(cnt==17) state<=S_TAG; end
          S_TAG: state<=PA>28 ? S_IDLE : S_END;
          // The exclusive probe invalidated every L1 copy. If necessary
          // S_DRAIN wrote back the dirty owner before we touch the L2 tag.
          S_PURGE: state<=S_PURGED;
          S_PURGED: if(l2_ready) state<=S_END;
          S_END: begin finished<=1; state<=S_IDLE; end
          default: state<=S_IDLE;
        endcase
    end

`ifndef SYNTHESIS
    always @(posedge clk)
        if(!reset && start && state!=S_IDLE)
            $fatal(1,"overlapping coherence operations");
    // Every clear must overwrite all words and may only send a DDR
    // store (to evict a different dirty victim). A peer is never drained.
    reg [15:0] zero_mask;
    always @(posedge clk) begin
        if(reset || start) zero_mask<=0;
        else if(zero_line && state!=S_IDLE) begin
            if(cmd==DRAIN || (dram_start && !dram_store)) $fatal(1,"zero read");
            if(writing) begin
                if(zero_mask[wword]) $fatal(1,"duplicate zero word");
                zero_mask[wword]<=1;
            end
            if(state==S_END && zero_mask!==16'hffff) $fatal(1,"short zero line");
        end
    end

    integer early_hits;
    always @(posedge clk) begin
        if(reset) early_hits<=0;
        else if(state==S_OPEN && accept) begin
            if(!(refill || operation==REFILL_I || operation==LOAD) || recall || first)
                $fatal(1,"invalid early L2 fill");
            early_hits<=early_hits+1;
        end
    end
    final if(PA>28 && $test$plusargs("check_ahead")!=0) begin
        $display("Early L2 fills %0d",early_hits);
        if(early_hits==0) $fatal(1,"no early L2 fill");
    end

    // A forwarded line always has exactly sixteen in-order words.
    reg [4:0] forward_count;
    always @(posedge clk) begin
        if(reset || state==S_OPEN) forward_count<=0;
        else if(forward_valid) begin
            if(state!=S_CHECK || {1'b0,idx[3:0]}!==forward_count ||
               (cmd!=IWORD && cmd!=DWORD) || sel!==master)
                $fatal(1,"bad forwarded line");
            forward_count<=forward_count+1;
        end
        if(!reset && state==S_CHECK && streamed && l2_ready &&
           (forward_count!==16 || recall || word_op || sync_line))
            $fatal(1,"partial or unexpected DDR bypass");
    end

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
`ifndef SYNTHESIS
    reg [4:0] iwrites;
    integer igain,loadgain,dirty_i;
    always @(posedge clk) begin
        if(reset) begin igain<=0; loadgain<=0; dirty_i<=0; end
        if(reset || start) iwrites<=0;
        if(!reset && cmd==IWORD) begin
            if({1'b0,idx[3:0]}!==iwrites || sel!==master || operation!=REFILL_I)
                $fatal(1,"out-of-order instruction fill");
            iwrites<=iwrites+1;
        end
        if(!reset && cmd==ITAG && iwrites!==16) $fatal(1,"short instruction line");
        if(!reset && state==S_OPEN && accept) begin
            if(early_i) igain<=igain+1;
            if(operation==LOAD) loadgain<=loadgain+1;
        end
        if(!reset && state==S_WAIT && cnt==0 && early_i && result[31]) dirty_i<=dirty_i+1;
    end
    final if($test$plusargs("fast_counts")!=0) begin
        $display("Primed I %0d load %0d dirty I fallback %0d",igain,loadgain,dirty_i);
        if(igain==0 || dirty_i==0 || loadgain==0) $fatal(1,"missing primed coverage");
    end
`endif
endmodule
