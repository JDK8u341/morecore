// One independent, in-order RV32 execution pipeline.
// F/Q/D/X/M/T/W. T is the commit point, with precise restart at tpc.
// I$: virtually tagged, includes privilege, flushed on address space changes.
// D$: two-way virtually indexed, physically tagged, write back. Only an
// exclusive grant permits writes. The hub is the sole writer of tags.
module mc_core #(parameter PA=28)(
    input wire clk, reset,
    input wire irq,
    input wire [4:0] cmd,
    input wire [9:0] idx,
    input wire [31:0] din,
    output reg div_req,
    output wire [65:0] div_operands,
    input wire div_ack,
    output reg pending,
    output wire retire_phase,
    output reg [3:0] kind,
    output reg [31:0] dout,
    output reg dirty
);
    localparam PN=PA-12; // physical page number bits above the 4 KiB offset
    `include "link.svh"
    localparam [6:0] OP=7'h33, IMM=7'h13, LD=7'h03, ST=7'h23,
        LUI=7'h37, AUIPC=7'h17, BR=7'h63, JAL=7'h6f, JALR=7'h67,
        FENCE=7'h0f, FPST=7'h27, ATOM=7'h2f, CUSTOM0=7'h0b;
    // Standard RV32IMAFD keeps the general multiplier and all 26 harts.
    // The optional packed extension uses additional DSP input muxes.
`ifdef MC_STANDARD
    localparam DOT16=1'b0, SPLIT_TAGS=1'b0;
`elsif MC_HP0
    localparam DOT16=1'b1, SPLIT_TAGS=PA>28;
`else
    localparam DOT16=1'b0, SPLIT_TAGS=PA>28;
`endif

    reg active, priv, sum_enabled;
    reg [31:0] fpc,qpc,dpc,xpc,mpc,tpc;
    wire [31:0] qi;
    reg [31:0] di,xi,mi,ti;
    reg qv,dv,xv,mv,tv,wv,qhit,dhit,xmiss,mmiss,tmiss,mslow,tslow;
    reg [4:0] xd,md,td,wd;
    reg [31:0] ximm,ta,ms,ts,tr,wr;
    reg xload,xstore,xmul,xbranch,xjump,xslow;
    reg xusepc,xpass,xslt,mslt;
    reg mload,mstore,mmul,tload,tstore;
    reg [1:0] fa,fb;
    (* shreg_extract="no" *) reg [29:0] qlink,dlink,xlink,mlink,tlink;
    wire [29:0] seq_pc=fpc[31:2]+1'b1;
    // Send eight low bits on PAGE_COUNT and the corresponding carry phase
    // continuously. The scanner visits each hart within 64 clocks.
    // A continuously retiring hart toggles at most once in 256 clocks.
    reg [8:0] retired;
    reg increment;
    assign retire_phase=retired[8];
    // Capture the most recent valid instruction for the service port.
    // A kill simply clears the valid bits. The T datapath is free-running.
    reg [31:0] req_pc,req_ins,req_va;
    reg [31:0] req_rhs;
    assign div_operands={req_ins[13:12],req_rhs,req_va};
    reg [PN-1:0] req_page;
    wire issue_stop;
    wire [4:0] rs1=di[19:15],rs2=di[24:20];
    wire [6:0] op=di[6:0];
    wire [2:0] fun=di[14:12];
    // Xmorecore: dot16 rd,rs1,rs2. All other CUSTOM-0 encodings trap.
    wire dot=DOT16 && op==CUSTOM0 && di[31:25]==0 && fun==0;
    reg xdot;
    wire mul=(op==OP && di[31:25]==7'h01 && !di[14]) || dot;
    wire shift=(op==OP || op==IMM) && !(op==OP && di[31:25]==1) && fun[1:0]==1;
    reg xshift,mhi;
    wire divide=op==OP && di[31:25]==7'h01 && di[14];
    reg xdiv,mdiv,tdiv;
    reg [2:0] xlogic;
    wire writes=op==OP || dot || op==IMM || op==LD || op==LUI || op==AUIPC || op==JAL || op==JALR;
    wire [4:0] dest=writes ? di[11:7] : 5'b0;
    reg uses_a,uses_b,uses_mem;
    reg xdelay,mdelay;
    always @(posedge clk) begin
        xdelay<=(op==LD || shift || mul) && |di[11:7];
        mdelay<=xdelay;
    end
    // Compare instruction fields in Q. Each match follows the older
    // destination even when a stall holds D but advances X and M.
    wire stall;
    reg ax,bx,am,bm,store_dep;
    wire row_retry;
    reg local_replay;
    always @(posedge clk) begin
        ax<=qi[19:15]==di[11:7]; bx<=qi[24:20]==di[11:7];
        am<=stall ? ax : qi[19:15]==xd;
        bm<=stall ? bx : qi[24:20]==xd;
        // Predict the common store-to-load dependency in Q. Only
        // performance depends on this approximation of the row.
        store_dep<=di[19:15]==qi[19:15] && {di[26:25],di[11:9]}==qi[26:22];
    end
    wire dep_x=xdelay && ((uses_a && ax) || (uses_b && bx));
    wire dep_m=mdelay && ((uses_a && am) || (uses_b && bm));
    assign stall=dhit && dv && ((xv && (dep_x || (xstore && uses_mem && store_dep))) ||
                         (mv && dep_m));
    wire run=cmd==RUN;
    wire flush=cmd==FLUSH;
    wire ic_flush=flush || (cmd==FENCEI);
    wire iv0,iv1;
    (* ram_style="distributed" *) reg victim [0:31];
    integer iv;
    initial for(iv=0;iv<32;iv=iv+1) victim[iv]=1'b0;
    wire put1=victim[req_pc[10:6]];
    mc_valid64 #(.DUAL(1)) ic_valid(.clk(clk),.clear(reset || ic_flush),
        .set(cmd==ITAG),.write_index({req_pc[10:6],put1}),
        .read_index({fpc[10:6],1'b0}),.hit0(iv0),.hit1(iv1));
    (* ram_style="distributed" *) reg [21:0] itag0 [0:31],itag1 [0:31];
    wire ih0=iv0 && itag0[fpc[10:6]]=={priv,fpc[31:11]};
    wire ih1=iv1 && itag1[fpc[10:6]]=={priv,fpc[31:11]};
    // Decode operand classes on line fill. The four parity positions
    // hold call/return hints and the two non-register B selectors.
    (* ram_style="block" *) reg [35:0] ic0 [0:511],ic1 [0:511];
    reg [35:0] ir0,ir1;
    reg qway;
    wire call_q,pop_q,imm_q,link_q;
    assign {imm_q,link_q,call_q,pop_q,qi}=qway ? ir1 : ir0;
    reg immediate_d,link_b,pc_d;
    wire link_in=din[6:0]==JAL || din[6:0]==JALR;
    wire imm_in=link_in || din[6:0]==IMM || din[6:0]==AUIPC || din[6:0]==LUI;
    wire push_in=din[11:7]==1 && link_in;
    wire pop_in=din==32'h00008067;
    wire [35:0] fill_ins={imm_in,link_in,push_in,pop_in,din};
    always @(posedge clk) begin
        if(cmd==ITAG || (qv && qhit && !stall))
            victim[cmd==ITAG ? req_pc[10:6] : qpc[10:6]]<=!(cmd==ITAG ? put1 : qway);
`ifndef SYNTHESIS
        if(!reset && active && !stall && ih0 && ih1) $fatal(1,"duplicate I hit");
        if(!reset && (cmd==IWORD || cmd==ITAG) && (active || qv))
            $fatal(1,"running hart received I fill");
`endif
    end
    always @(posedge clk) begin
        // Sv32 translation preserves the 4 KiB page offset. Reuse the
        // local PC for the set to avoid broadcasting a high-fanout decoder.
        if(cmd==IWORD && !put1) ic0[{req_pc[10:6],idx[3:0]}]<=fill_ins;
        if(cmd==IWORD && put1) ic1[{req_pc[10:6],idx[3:0]}]<=fill_ins;
        if(active && !stall) begin
            ir0<=ic0[fpc[10:2]];
            ir1<=ic1[fpc[10:2]];
        end
        if(cmd==ITAG && !put1) itag0[req_pc[10:6]]<={priv,req_pc[31:11]};
        if(cmd==ITAG && put1) itag1[req_pc[10:6]]<={priv,req_pc[31:11]};
        if(!stall) begin
            qway<=ih1;
            qhit<=ih0 || ih1;
            qpc<=fpc;
            di<=qi; dpc<=qpc; dhit<=qhit;
            immediate_d<=imm_q; link_b<=link_q; pc_d<=qi[6:0]==AUIPC;
            // A correctly predicted F redirects before Q. Keep a separate
            // sequential link for JAL(R), DIV and misprediction recovery.
            qlink<=seq_pc;
            dlink<=qlink;
            // Predecode actual operands. Immediate bits in rs2's position
            // must not create load-use stalls on unrelated instructions.
            uses_a<=qi[6:0]!=LUI && qi[6:0]!=AUIPC && qi[6:0]!=JAL;
            uses_mem<=qi[6:0]==LD;
            uses_b<=qi[6:0]==OP || (DOT16 && qi[6:0]==CUSTOM0) || qi[6:0]==ST || qi[6:0]==BR;
        end
        // Discard speculative instructions at a remote fence. Instructions
        // at commit on this edge precede the fence, younger ones refetch.
        if(ic_flush) begin qhit<=0; dhit<=0; end
    end

    // Both register-file read ports are local. During a precise stop the
    // controller can inspect or update any GPR through the same ports.
    (* ram_style="distributed" *) reg [31:0] rf [0:31];
    integer k;
    initial for(k=0;k<32;k=k+1) rf[k]=0;
    // The local divider can complete via the normal externally written
    // GPR port. Read commands can use the return path at the same time.
    wire extwr=(cmd==WRREG) || div_ack;
    // An external GPR write arrives while instruction issue is stopped.
    // Inject the data in the fourth slot of the existing A operand mux.
    // The ALU adds zero and the write then uses W and its bypass paths.
    // Never set the normal valid bits or retire a synthetic instruction.
    reg xext,mext,textwr;
    always @(posedge clk) begin
        xext<=!reset && extwr;
        mext<=!reset && xext;
        textwr<=!reset && mext;
        if(wv && wd!=0) rf[wd]<=wr;
    end
    // Do the two RF accesses in D. Forward a simultaneous W write here
    // so that a dependent X instruction always observes the newer value.
    reg [31:0] ra,rb;
    // Form all non-register ALU operands in D. Address calculation
    // consumes a separate displacement, even for JALR and stores.
    wire imm_b=!active || immediate_d;
    wire pc_a=!active || pc_d;
    // SLT and SLTU only forward one bit. If X is about to produce
    // that bit, synchronously clear the corresponding operand register
    // and select it for bits 31:1. This removes a 32-bit mask from the
    // arithmetic DSP feedback loop. Other dependencies are unchanged.
    wire from_x_a=!pc_a && xv && xd!=0 && ax;
    wire from_x_b=!imm_b && xv && xd!=0 && bx;
    reg less_a,less_b,forward_lt;
    wire clear_a=forward_lt && xv && ax && !pc_d && active;
    wire clear_b=forward_lt && xv && bx && !immediate_d && active;
    wire mlt,meq;
    reg [31:0] imm;
    wire [4:0] rfa=active ? rs1 : idx[4:0];
    wire [31:0] rfa_data=rf[rfa];
    // Encode the B operand once for all 32 bits. Select the W bypass
    // only when neither an immediate nor a sequential link is needed.
    (* keep="yes" *) wire [1:0] ra_pick,rb_pick;
    assign ra_pick={pc_a,pc_a ? !active : (wv && wd!=0 && wd==rs1)};
    assign rb_pick={imm_b, imm_b ? link_b : (wv && wd!=0 && wd==rs2)};
    always @(posedge clk) begin
        forward_lt<=(op==OP || op==IMM) && fun[2:1]==1 && |di[11:7];
        less_a<=clear_a;
        less_b<=clear_b;
        if(clear_a) ra<=0;
        else case(ra_pick)
          0: ra<=rfa_data;
          1: ra<=wr;
          2: ra<=dpc;
          3: ra<=din;
        endcase
        if(!active || clear_b) rb<=0;
        else case(rb_pick)
          0: rb<=rf[rs2];
          1: rb<=wr;
          2: rb<=imm;
          3: rb<={dlink,2'b00};
        endcase
    end
    // Resolve priority once in decode. Each X-stage bit now needs
    // four data inputs and two select bits, fitting one LUT6.
    wire [31:0] alu_result;
    wire [31:0] data_a=fa[1] ? (fa[0] ? wr : tr) : (fa[0] ? alu_result : ra);
    wire [31:0] data_b=fb[1] ? (fb[0] ? wr : tr) : (fb[0] ? alu_result : rb);
    wire [31:0] a={data_a[31:1],data_a[0] | (less_a && mlt)};
    wire [31:0] b={data_b[31:1],data_b[0] | (less_b && mlt)};

    reg fast;
    always @* begin
        case(op)
          LUI,AUIPC: imm={di[31:12],12'b0};
          BR: imm={{20{di[31]}},di[7],di[30:25],di[11:8],1'b0};
          ST,FPST: imm={{20{di[31]}},di[31:25],di[11:7]};
          JAL: imm={{12{di[31]}},di[19:12],di[20],di[30:21],1'b0};
          ATOM,OP: imm=0;
          default: imm={{20{di[31]}},di[31:20]};
        endcase
        case(op)
          LUI,AUIPC,JAL: fast=1;
          JALR,FENCE: fast=fun==0;
          BR: fast=fun[2:1]!=2'b01;
          ST: fast=fun<=2;
          LD: fast=fun<=2 || fun==4 || fun==5;
          CUSTOM0: fast=dot;
          OP: fast=di[31:25]==0 || mul ||
                   (di[31:25]==7'h20 && (fun==0 || fun==5));
          IMM: fast=(fun!=1 && fun!=5) || di[31:25]==0 || (fun==5 && di[31:25]==7'h20);
          default: fast=0;
        endcase
    end
    always @(posedge clk) begin
        xi<=di; xpc<=dpc; xd<=active ? dest : (div_ack ? req_ins[11:7] : idx[4:0]); ximm<=imm;
        xload<=op==LD; xstore<=op==ST; xmul<=mul || shift; xshift<=shift; xdot<=dot;
        xslt<=(op==OP || op==IMM) && fun[2:1]==1;
        xjump<=op==JAL || op==JALR; xbranch<=op==BR;
        xusepc<=op==JAL || op==BR;
        // Pass the dividend through the address adder unchanged. Both
        // integer arguments are captured after all forwarding, at commit.
        xpass<=active && (op==LUI || link_b);
        xdiv<=divide; mdiv<=xdiv; tdiv<=mdiv;
        xlogic<=!active ? 0 : op==BR ? {2'b01,fun[1]} :
            (op==OP && di[30] && fun==0) ? 3'b001 :
            op==OP || op==IMM ? fun : 0;
        xmiss<=!dhit || ic_flush; xslow<=!fast;
        fa<=pc_a ? 0 : from_x_a ? (xslt ? 0 : 1) : mv && md!=0 && am ? 2 :
            (tv || textwr) && td!=0 && td==rs1 ? 3 : 0;
        fb<=imm_b ? 0 : from_x_b ? (xslt ? 0 : 1) : mv && md!=0 && bm ? 2 :
            (tv || textwr) && td!=0 && td==rs2 ? 3 : 0;
        xlink<=dlink; mlink<=xlink;
        // Keep the previous store's link on the detection edge. Loads
        // never use their own link. DIV and stores always update it.
        if(!mload) tlink<=mlink;
    end

    // The address adder is outside the M-to-X forwarding loop.
    wire [31:0] lhs=xusepc ? xpc : a;
    wire [31:0] ma;
    mc_add address(.clk(clk),.en(1'b1),.a(lhs),.b(ximm),.sub(1'b0),.value(ma));
    mc_logic logic_unit(.clk(clk),.a(a),.b(b),.op(xlogic),.pass_b(xpass),
        .value(alu_result),.lt(mlt),.eq(meq));
    reg mjump,mbranch;
    wire mcond=(mi[14] ? mlt : meq) ^ mi[12];
    wire mtaken=mjump || (mbranch && mcond);
    // Speculative, private 512-entry branch target buffer. A short tag
    // filters aliases. No prediction can retire without verifying the
    // direction and full target against both operands after forwarding.
    (* ram_style="block" *) reg [35:0] btb [0:511];
    reg [35:0] pq;
    reg pvalid,qpred,dpred,xpred,mpred;
    // X carries the successor PC, even for a D stall (xpc always clocks).
    // The simulation scoreboard independently checks its provenance.
`ifndef SYNTHESIS
    reg [29:0] qtarget,dtarget,xtarget,mtarget;
`endif
    wire [4:0] ftag=fpc[15:11];
    wire [4:0] wtag=mpc[15:11];
    reg [1:0] qstate,dstate,xstate,mstate;
    // A local two-level predictor fits in one 512 x 36 RAM. On a
    // conditional branch retain the last direction and the counter
    // for the opposite history in place of three implicit high bits.
    // Keep the current prediction at a fixed position on the read port.
    reg [2:0] qhistory,dhistory,xhistory,mhistory;
    reg qmatch,dmatch,xmatch,mmatch;
    // Check the write index from the read edge against the current PC.
    // Keep it aligned with the BRAM output even when decode stalls.
    reg [8:0] write_index;
    reg write_active;
    wire collision=write_active && write_index==fpc[10:2];
    (* keep="yes" *) wire row_ok;
    assign row_ok=pvalid && !collision;
    (* keep="yes" *) wire tag_ok;
    assign tag_ok=pq[32:30]==ftag[2:0];
    wire same=row_ok && tag_ok;
    wire [1:0] toward=mstate==3 ? 2'd3 : mstate+1'b1;
    wire [1:0] away=mstate==0 ? 2'd0 : mstate-1'b1;
    wire [1:0] trained=mtaken ? toward : away;
    wire changed=mtaken!=mhistory[2];
    wire [1:0] present=changed ? mhistory[1:0] : trained;
    wire [1:0] alternate=changed ? trained : mhistory[1:0];
    always @(posedge clk) begin
        if(!stall) begin qstate<=same ? pq[35:34] : 2'd1; dstate<=qstate; end
        xstate<=dstate; mstate<=xstate;
        if(!stall) begin
            qhistory<=same && !pq[33] ? pq[29:27] : 3'b010;
            dhistory<=qhistory;
        end
        xhistory<=dhistory; mhistory<=xhistory;
        if(!stall) begin qmatch<=same; dmatch<=qmatch; end
        xmatch<=dmatch; mmatch<=xmatch;
    end
    // Speculative return prediction. Update as early as Q to cover leaf
    // functions returning just two instructions after a predicted call.
    // A mistaken or stale guess is always checked against the full JALR in M.
    wire return_jump=mjump && mi[6:0]==JALR && mi[31:15]==17'd1 && md==0;
    reg [3:0] ras_ptr;
    (* ram_style="distributed" *) reg [10:0] ras[0:15];
    integer ras_i;
    initial for(ras_i=0;ras_i<16;ras_i=ras_i+1) ras[ras_i]=0;
    always @(posedge clk) begin
        if(reset) ras_ptr<=0;
        else if(!stall && qv && qhit) begin
            if(call_q) begin ras_ptr<=ras_ptr+1'b1; ras[ras_ptr+4'd1]<=qlink[10:0]; end
            else if(pop_q) ras_ptr<=ras_ptr-1'b1;
        end
    end
    wire [10:0] hint=ras[ras_ptr];
    // Jumps and cross-region branches keep their full destination.
    // Bit 34 identifies a return only for a full target (bit 33).
    wire wide=mjump || (mbranch && mpc[31:29]!=ma[31:29]);
    wire [1:0] new_state=wide ? {mtaken,return_jump} : mbranch ? present : 0;
    wire [2:0] region=wide ? ma[31:29] : {mtaken,alternate};
    wire [29:0] guess={pq[33] ? pq[29:27] : fpc[31:29],pq[26:11],
                       pq[33] && pq[34] ? hint : pq[10:0]};
    // A first not-taken branch needs no target. Preserve an unrelated
    // taken entry until this branch is actually taken. Continue training
    // both directions on hits and cancel any false positive on a nonbranch.
    wire train=mv && !mmiss && !mslow && (mtaken || mpred || (mbranch && mmatch));
    (* keep="yes" *) wire predict_enable;
    assign predict_enable=row_ok && pq[35];
    wire predict=predict_enable && tag_ok;
    // Separate the tag comparison, row validity and return override.
    // No direct feedback from the synchronous BTB should require a
    // long sequence of dependent selects before the next address.
    (* keep="yes" *) wire [8:0] predicted_row;
    assign predicted_row=guess[8:0];
    wire [8:0] ahead=(predict_enable && tag_ok) ? predicted_row : seq_pc[8:0];
    wire mredirect=!mmiss && ((mtaken!=mpred) || (mpred && ma[31:2]!=xpc[31:2]));
    wire [31:0] fallthrough={mlink,2'b0};
    // Form the alternate PC separately from the BTB feedback. The
    // BRAM output only drives the final selection. RUN and a local
    // restart have priority over any speculative branch in M.
    wire restart=local_replay || (tv && tdiv && !tmiss && !irq);
    wire fix_pc=run || restart || (mv && mredirect);
    (* keep="yes" *) wire [31:0] corrected;
    // Encode four destinations once for the whole fetch address.
    (* keep="yes" *) wire [1:0] pc_pick;
    assign pc_pick={run || restart, run || (!restart && mtaken)};
    assign corrected=pc_pick[1] ? (pc_pick[0] ? din : {tlink,2'b0}) :
                                 (pc_pick[0] ? {ma[31:1],1'b0} : fallthrough);
    always @(posedge clk) begin
        if(reset) fpc<=0;
        else if(fix_pc || (active && !stall))
            fpc<=fix_pc ? corrected : predict ? {guess,2'b0} : {seq_pc,2'b0};
    end
    integer bt;
    initial for(bt=0;bt<512;bt=bt+1) btb[bt]=0;
    always @(posedge clk) begin
        if(train) btb[mpc[10:2]]<={new_state,wide,wtag[2:0],region,ma[28:2]};
        if(!stall) begin
            // Look up the predicted path one beat ahead, even for a
            // control transfer immediately following another one. Reject
            // a simultaneous update of the same BRAM address.
            if(active) pq<=btb[ahead];
            pvalid<=active;
            write_index<=mpc[10:2]; write_active<=train;
            qpred<=predict;
            dpred<=qpred;
        end
        // A precise stop clears active, so the next clock clears
        // prediction validity before any restart can reach F.
        if(reset || !active || (mredirect && mv) || local_replay)
            pvalid<=0;
        xpred<=dpred;
        mpred<=xpred;
`ifndef SYNTHESIS
        if(!stall) begin qtarget<=guess; dtarget<=qtarget; end
        xtarget<=dtarget;
        mtarget<=xtarget;
        if(!reset && mv && mpred && xpc[31:2]!=mtarget) $fatal(1,"bad successor PC");
`endif
    end
    always @(posedge clk) begin
        mjump<=xjump; mbranch<=xbranch; mslt<=xslt && !xext;
    end
    // Share the local multiplier with shifts. For a right shift by k
    // the high 32 bits of a * 2^(32-k) give the result. For k=0 use
    // the low half of a * 1, including negative arithmetic operands.
    // Decode the one-hot multiplier as an outer product. For right
    // shifts, negating the low three bits borrows from the upper
    // two iff the low part is nonzero. All compares fit one LUT6.
    wire [31:0] scale;
    (* keep="yes" *) wire [7:0] column;
    (* keep="yes" *) wire [3:0] row;
    genvar g;
    for(g=0;g<8;g=g+1) begin : power_low
        localparam [2:0] lo=g, reverse=3'd0-lo;
        assign column[g]=xi[14] ? b[2:0]==reverse : b[2:0]==lo;
    end
    for(g=0;g<4;g=g+1) begin : power_high
        localparam [1:0] hi=g, reverse=2'd0-hi, borrowed=reverse-1'b1;
        assign row[g]=!xi[14] ? b[4:3]==hi :
                (|b[2:0]) ? b[4:3]==borrowed : b[4:3]==reverse;
    end
    for(g=0;g<32;g=g+1) begin : power
        assign scale[g]=row[g/8] && column[g%8];
    end
    wire signed [32:0] factor_a={a[31] && (xshift ? xi[14] && xi[30] : !xi[13] || !xi[12]),a};
    wire signed [32:0] factor_b=xshift ? {1'b0,scale} : {xi[13] ? 1'b0 : b[31],b};
    wire [63:0] prod;
    mc_mul #(.DOT16(DOT16 ? 1 : 0)) multiplier(.clk(clk),.enable(xv && xmul),.a(factor_a),.b(factor_b),.prod(prod),.dot(xdot));
    reg tbadpc;
    always @(posedge clk) begin
        mhi<=xshift ? xi[14] && |b[4:0] : |xi[13:12];
        ms<=b; mi<=xi; mpc<=xpc; md<=xd;
        // A missed I-cache row contains no usable opcode or operands.
        // Prevent unspecified memory contents from requesting a read
        // or canceling the pending fetch fault through the retry path.
        mload<=xload && !xmiss && !ic_flush;
        mstore<=xstore && !xmiss && !ic_flush;
        mmul<=xmul; mmiss<=xmiss || ic_flush; mslow<=xslow;
        ta<=ma; ts<=ms;
        tr[31:1]<=mslt ? 31'b0 : alu_result[31:1];
        tr[0]<=mslt ? mlt : alu_result[0];
        ti<=mi; tpc<=mpc; td<=md;
        tload<=mload; tstore<=mstore; tmiss<=mmiss || ic_flush; tslow<=mslow;
        tbadpc<=!mmiss && mtaken && ma[1];
    end

    // RUN updates the effective supervisor SUM permission atomically
    // with privilege. A cached user copy cannot authorize a subsequent
    // supervisor access after SUM is cleared. MXR changes still flush.
    // Two-way DTLB. Stack and data pages separated by multiples of 128 KiB
    // must coexist without a trip to the shared walker on every reference.
    (* ram_style="distributed" *) reg [PN+17:0] tlb0 [0:31],tlb1 [0:31];
    (* ram_style="distributed" *) reg tnext [0:31];
    wire [4:0] tsno=ma[16:12],rsno=req_va[16:12];
    wire [PN+17:0] te0=tlb0[tsno],te1=tlb1[tsno];
    wire tv0,tv1;
    wire tm0=tv0 && te0[PN+17:PN+1]=={sum_enabled,priv,ma[31:17]};
    wire tm1=tv1 && te1[PN+17:PN+1]=={sum_enabled,priv,ma[31:17]};
    // PAGE_COUNT is read after T. Carry both possible physical pages
    // into T alongside the hit bit to keep the M lookup off this mux.
    reg [PN-1:0] pp0,pp1;
    reg use_page1;
    wire [PN-1:0] page=use_page1 ? pp1 : pp0;
    reg mapped,map_way,req_way;
    wire install=cmd==MAP;
    mc_valid64 #(.DUAL(1)) tlb_valid(.clk(clk),
        .clear(reset || flush || (cmd==FLUSH_D)),
        .set(install),.write_index({rsno,req_way}),.read_index({tsno,1'b0}),
        .hit0(tv0),.hit1(tv1));
    always @(posedge clk) begin
        if(install && !req_way) tlb0[rsno]<={sum_enabled,priv,req_va[31:17],din[PN:0]};
        if(install &&  req_way) tlb1[rsno]<={sum_enabled,priv,req_va[31:17],din[PN:0]};
        if(install) tnext[rsno]<=!req_way;
        // A PTE dirty-bit upgrade must replace the old mapping in place.
        map_way<=tm1 || (!tm0 && tv0 && (!tv1 || tnext[tsno]));
        mapped<=(tm0 && (!mstore || te0[PN])) || (tm1 && (!mstore || te1[PN]));
        pp0<=te0[PN-1:0]; pp1<=te1[PN-1:0]; use_page1<=tm1;
        if(tv) begin
            req_pc<=tpc; req_ins<=ti; req_va<=ta; req_page<=page; req_way<=map_way;
            req_rhs<=ts;
        end
    end
    (* ram_style="distributed" *) reg [PN+1:0] dtag0 [0:63],dtag1 [0:63];
    (* ram_style="distributed" *) reg next_way [0:63];
    wire [5:0] set_no=idx[9:4];
    wire probed=cmd==PROBE_X || cmd==PROBE_S;
    reg [PN+1:0] victim0,victim1;
    reg match0,match1;
    reg [5:0] probe_set;
    reg probe_valid,probe_evict,probe_x,probe_way;
    // The service port shares the LUTRAM write address. Probes are
    // separated by S_COMPARE and S_RESP. The independent M-stage port
    // continues to look up a local line every cycle.
    wire [5:0] tag_idx=probe_valid ? probe_set : set_no;
    // Compare the asynchronous service reads before registering
    // the replacement decision. The next cycle only selects a way and
    // drives the LUTRAM write strobes.
    wire [PN+1:0] tag0=dtag0[tag_idx],tag1=dtag1[tag_idx];
    always @(posedge clk) begin
        victim0<=tag0; victim1<=tag1;
        match0<=tag0[PN+1] && tag0[PN-1:0]==din[PN-1:0];
        match1<=tag1[PN+1] && tag1[PN-1:0]==din[PN-1:0];
        probe_way<=next_way[set_no]; probe_set<=set_no;
        probe_valid<=!reset && (probed || cmd==EVICT);
        probe_evict<=cmd==EVICT; probe_x<=cmd==PROBE_X;
    end
    // EVICT precedes every refill, including upgrades. Reuse an existing
    // tag before choosing an empty way or the replacement hint.
    wire choose1=match1 || (!match0 && victim0[PN+1] && (!victim1[PN+1] || probe_way));
    wire invalid0=probe_valid && (probe_evict ? !choose1 : match0 && (probe_x || victim0[PN]));
    wire invalid1=probe_valid && (probe_evict ?  choose1 : match1 && (probe_x || victim1[PN]));
    reg fill_way,drain_way,local_match;
    reg [PN-1:0] oldpage;
    (* keep="yes" *) wire return_page;
    assign return_page=(invalid0 && victim0[PN+1:PN]==3) || (invalid1 && victim1[PN+1:PN]==3);
    always @(posedge clk) begin
        if(probe_valid && probe_evict) fill_way<=choose1;
        if(probe_valid) begin
            dirty<=return_page;
            local_match<=probe_evict && (match0 || match1);
            // The response tree ORs the replies of all probed harts.
            // Silence clean pages before the final service mux.
            oldpage<=return_page ? (invalid1 ? victim1[PN-1:0] : victim0[PN-1:0]) : '0;
            drain_way<=invalid1;
        end
        // Lower bits of an invalid tag are ignored. Use the same data
        // input for fill, reset and invalidate and vary only validity.
        if((cmd==DTAG && !fill_way) || invalid0 || cmd==SCRUB)
            dtag0[tag_idx]<={cmd==DTAG,din[PN:0]};
        if((cmd==DTAG && fill_way) || invalid1 || cmd==SCRUB)
            dtag1[tag_idx]<={cmd==DTAG,din[PN:0]};
    end
    wire [PN+1:0] line0=dtag0[ma[11:6]],line1=dtag1[ma[11:6]];
    reg conflict;
    wire hit0,hit1;
    if(SPLIT_TAGS) begin : wide_tags
        // With extended physical addresses, resolving the virtual and
        // physical matches in one stage limits Fmax. Compare each physical
        // tag with both candidates in M, then use the registered DTLB
        // choice in T. 'mapped' gates every use, including replacement.
        reg h00,h01,h10,h11;
        wire allow0=line0[PN+1] && (!mstore || line0[PN]);
        wire allow1=line1[PN+1] && (!mstore || line1[PN]);
        always @(posedge clk) begin
            h00<=allow0 && line0[PN-1:0]==te0[PN-1:0];
            h01<=allow0 && line0[PN-1:0]==te1[PN-1:0];
            h10<=allow1 && line1[PN-1:0]==te0[PN-1:0];
            h11<=allow1 && line1[PN-1:0]==te1[PN-1:0];
        end
        assign hit0=use_page1 ? h01 : h00;
        assign hit1=use_page1 ? h11 : h10;
    end else begin : local_tags
        reg h0,h1;
        always @(posedge clk) begin
            h0<=line0[PN+1] && (!mstore || line0[PN]) &&
                ((tm0 && line0[PN-1:0]==te0[PN-1:0]) || (tm1 && line0[PN-1:0]==te1[PN-1:0]));
            h1<=line1[PN+1] && (!mstore || line1[PN]) &&
                ((tm0 && line1[PN-1:0]==te0[PN-1:0]) || (tm1 && line1[PN-1:0]==te1[PN-1:0]));
        end
        assign hit0=h0;
        assign hit1=h1;
    end
    always @(posedge clk) begin
        // Only a tag invalidation can make the lookup sampled in M stale.
        // Other harts often use the same page offset in unrelated physical
        // pages. A probe miss must not force this hart to refill its line.
        conflict<=(invalid0 || invalid1) && probe_set==ma[11:6];
    end
    wire hit=(hit0 || hit1) && !conflict;

    // On HP0 builds keep the recently used way, even when a stream of
    // inputs aliases a hot stack or accumulator line. Register the hint
    // after T. A new fill always wins; invalid ways and exact tag matches
    // still take priority in choose1. Never write tags on a local hit.
    reg recent,keep_zero;
    reg [5:0] recent_set;
    wire [5:0] hint_set=cmd==DTAG ? set_no : recent_set;
    always @(posedge clk) begin
        recent<=PA>28 && !reset && tv && (tload || tstore) && mapped && hit;
        keep_zero<=hit0;
        recent_set<=ta[11:6];
        if(cmd==DTAG || recent)
            next_way[hint_set]<=cmd==DTAG ? !fill_way : keep_zero;
    end
    // A real collision is detected from the full physical BRAM row.
    // Suppress that read, cancel the uncommitted load and reuse the
    // preceding store's sequential link as the exact local restart PC.
    // A previously mispredicted store already squashed M.
    assign row_retry=mv && mload && tv && tstore && ma[11:2]==ta[11:2];
    always @(posedge clk) local_replay<=!reset && row_retry && !issue_stop;
    wire drain=cmd==DRAIN && dirty;
    reg stolen;
    wire fill=cmd==DWORD;
    (* ram_style="block" *) reg [31:0] dc0 [0:1023],dc1 [0:1023];
    reg [31:0] q0,q1;
    // A stolen data read always replays any colliding local load.
    // The same BRAM selection feeds writeback and the service tree.
    wire data_way=stolen ? drain_way : hit1;
    (* keep="yes" *) wire [31:0] q;
    assign q=data_way ? q1 : q0;
    wire [9:0] di_addr=drain ? idx : ma[11:2];
    wire [9:0] dw_addr=fill ? idx : ta[11:2];
    // Decode byte lanes from M. A misaligned transfer selects zero
    // lanes. The decision to commit a legal store stays in T.
    reg [3:0] lanes;
    always @(posedge clk) begin
        case({mi[13:12],ma[1:0]})
          4'b0000: lanes<=4'b0001;
          4'b0001: lanes<=4'b0010;
          4'b0010: lanes<=4'b0100;
          4'b0011: lanes<=4'b1000;
          4'b0100: lanes<=4'b0011;
          4'b0110: lanes<=4'b1100;
          4'b1000: lanes<=4'b1111;
          default: lanes<=4'b0000;
        endcase
    end
    (* keep="yes" *) wire [1:0] write_pick;
    assign write_pick={fill || ti[13],fill || (!ti[13] && ti[12])};
    wire [31:0] dw_data=write_pick[1] ? (write_pick[0] ? din : ts) :
                           (write_pick[0] ? {2{ts[15:0]}} : {4{ts[7:0]}});
    // This path only needs the selected way. The load's snoop-port
    // arbitration and the other way's tag cannot cancel a store hit.
    (* keep="yes" *) wire commit_store;
    assign commit_store=tv && tstore && !irq && !tmiss && !tslow && !tbadpc;
    (* keep="yes" *) wire writable;
    assign writable=commit_store && mapped && !flush && !conflict;
    wire [3:0] we0=fill ? {4{!fill_way}} : (hit0 && writable ? lanes : 4'h0);
    wire [3:0] we1=fill ? {4{fill_way}} : (hit1 && writable ? lanes : 4'h0);
    always @(posedge clk) begin
        stolen<=drain;
        // Disable both data read ports outside of loads and snoop drains.
        // Writes use independent byte enables on the other BRAM port.
        if(drain || (mv && mload && !row_retry)) begin
            q0<=dc0[di_addr]; q1<=dc1[di_addr];
        end
        if(we0[0]) dc0[dw_addr][7:0]<=dw_data[7:0];
        if(we0[1]) dc0[dw_addr][15:8]<=dw_data[15:8];
        if(we0[2]) dc0[dw_addr][23:16]<=dw_data[23:16];
        if(we0[3]) dc0[dw_addr][31:24]<=dw_data[31:24];
        if(we1[0]) dc1[dw_addr][7:0]<=dw_data[7:0];
        if(we1[1]) dc1[dw_addr][15:8]<=dw_data[15:8];
        if(we1[2]) dc1[dw_addr][23:16]<=dw_data[23:16];
        if(we1[3]) dc1[dw_addr][31:24]<=dw_data[31:24];
    end
    // A retiring word always has offset zero, and a halfword is even.
    // Late data only needs byte selection. Extension and the four-way
    // writeback source are decoded in M, independently of the BRAM.
    reg [1:0] wb_src;
    reg lb,lw,sign_load,sign_high;
    always @(posedge clk) begin
        wb_src<=mext ? 0 : {mmul,mmul ? mhi : mload};
        lb<=mi[13:12]==0;
        sign_high<=mi[12] || ma[0];
        lw<=mi[13];
        sign_load<=!mi[14];
    end
    wire [15:0] pair=ta[1] ? q[31:16] : q[15:0];
    wire [7:0] octet;
    if(SPLIT_TAGS) begin : byte_load
        // The wide TLB decision arrives in T. In parallel, select one
        // byte in each RAM bank without waiting for the common word mux.
        // KEEP here blocks synchronous D-cache BRAM inference in Vivado.
        wire [7:0] byte0,byte1;
        assign byte0=q0[{ta[1:0],3'd0}+:8];
        assign byte1=q1[{ta[1:0],3'd0}+:8];
        assign octet=data_way ? byte1 : byte0;
    end else begin : local_byte
        assign octet=ta[0] ? pair[15:8] : pair[7:0];
    end
    // A halfword's sign is always the high byte of the selected pair.
    // Read one sign per way in parallel with the ordinary data mux.
    // This keeps the sign path independent from the low-byte shifter.
    (* keep="yes" *) wire sign0,sign1;
    assign sign0=ta[1] ? (sign_high ? q0[31] : q0[23]) :
                         (sign_high ? q0[15] : q0[7]);
    assign sign1=ta[1] ? (sign_high ? q1[31] : q1[23]) :
                         (sign_high ? q1[15] : q1[7]);
    wire negative=sign_load && (data_way ? sign1 : sign0);
    wire [31:0] ldval={lw ? q[31:16] : {16{negative}},
                       lb ? {8{negative}} : pair[15:8],octet};
    wire misaligned=(ti[13] && |ta[1:0]) || (ti[12] && ta[0]);
    wire memory=tload || tstore;
    wire need_map=!mapped || flush;
    wire badmem=memory && (misaligned || need_map || !hit || (stolen && tload));
    assign issue_stop=tv && (irq || tmiss || tslow || tbadpc || badmem);
    // A snoop may steal the cache read port. Retrying is always safe before
    // architectural writeback, including for interruptible store instructions.
    always @(posedge clk) begin
        increment<=!reset && ((tv && !issue_stop) || div_ack || (run && idx[1]));
        if(reset) retired<=0;
        else if(increment) retired<=retired+1;
    end
    always @(posedge clk) begin
        if(reset) begin
            pending<=0; active<=0; priv<=1; sum_enabled<=0; div_req<=0;
            qv<=0; dv<=0; xv<=0; mv<=0; tv<=0; wv<=0;
        end else begin
            wv<=textwr || (tv && !issue_stop);
            wd<=td;
            case(wb_src)
              0: wr<=tr;
              1: wr<=ldval;
              2: wr<=prod[31:0];
              3: wr<=prod[63:32];
            endcase
            if(active && !stall) begin
                qv<=active; dv<=qv;
            end
            xv<=dv && !stall;
            mv<=xv;
            tv<=mv && !row_retry;
            if(mredirect && mv) begin
                qv<=0; dv<=0; xv<=0; mv<=0;
            end
            if(local_replay) begin
                qv<=0; dv<=0; xv<=0; mv<=0; tv<=0;
            end
            if(issue_stop) begin
                active<=0; pending<=1;
                qv<=0; dv<=0; xv<=0; mv<=0; tv<=0;
                if(irq) kind<=INTERRUPT;
                else if(tmiss) kind<=FETCH;
                else if(tdiv) begin
                    // Keep the fall-through PC parked in F during a divide.
                    // The divider only restarts issue after writing the GPR.
                    div_req<=1; pending<=0;
                end
                else if(tslow) kind<=ASSIST;
                else if(tbadpc) kind<=BAD_PC;
                else if(misaligned) kind<=UNALIGNED;
                else if(need_map) kind<=tstore ? TRANSLATE_W : TRANSLATE_R;
                else kind<=tstore ? OWN_LINE : READ_LINE;
            end
            if(flush && pending && (kind==OWN_LINE || kind==READ_LINE))
                kind<=kind==OWN_LINE ? TRANSLATE_W : TRANSLATE_R;
            if(div_ack) begin
                div_req<=0; active<=1;
            end
            if(run) begin
                active<=1; pending<=0; priv<=idx[0]; sum_enabled<=idx[2];
                qv<=0; dv<=0; xv<=0; mv<=0; tv<=0;
            end
        end
    end
    // Two four-input selects feed the registered OR tree. An
    // unselected hart drives zero via the output register reset.
    (* keep="yes" *) wire [31:0] read_value;
    assign read_value=cmd[1] ? (cmd[0] ? req_va : req_ins) :
                               (cmd[0] ? req_pc : rfa_data);
    wire reading_reg=cmd==PC || cmd==INS || cmd==VA || cmd==RDREG;
    wire respond=stolen || ((reading_reg || cmd==PAGE_COUNT || cmd==PROBE_RESULT));
    wire [1:0] port=stolen ? 3 : reading_reg ? 0 : cmd==PAGE_COUNT ? 1 : 2;
    wire [31:0] snooped={dirty,local_match,{(30-PN){1'b0}},oldpage};
    always @(posedge clk) begin
        if(!respond) dout<=0;
        else case(port)
          0: dout<=read_value;
          1: dout<={{(20-PN){1'b0}},req_page,4'b0,retired[7:0]};
          2: dout<=snooped;
          3: dout<=q;
        endcase
    end
`ifndef SYNTHESIS
    always @(posedge clk) if(!reset) begin
        if(dv && dhit && (link_b!==(op==JAL || op==JALR) ||
                immediate_d!==(op==JAL || op==JALR || op==LUI || op==IMM || op==AUIPC) ||
                pc_d!==(op==AUIPC))) $fatal(1,"I-cache operand class");
        if(dv && dhit && xv && !xmiss && (clear_a!==(from_x_a && xslt) ||
                clear_b!==(from_x_b && xslt))) $fatal(1,"SLT forwarding");
        if(fix_pc && corrected!==(run ? din : restart ? {tlink,2'b0} :
                mtaken ? {ma[31:1],1'b0} : fallthrough)) $fatal(1,"recovery address");
        if((|we0 || |we1) && dw_data!==(fill ? din : ti[13] ? ts :
                ti[12] ? {2{ts[15:0]}} : {4{ts[7:0]}})) $fatal(1,"store data");
    end
    // Also check immediate divide consumers and consecutive ABI writes.
    reg [147:0] supplied;
    reg wext;
    always @(posedge clk) begin
        supplied<={supplied[110:0],div_ack ? req_ins[11:7] : idx[4:0],din};
        wext<=!reset && textwr;
        if(!reset) begin
            if(extwr && (active || xv || mv || tv))
                $fatal(1,"service write during issue");
            if(xext && ({xd,a}!==supplied[36:0] || b!==0 || xv))
                $fatal(1,"wrong service input");
            if(mext && ({md,alu_result}!==supplied[73:37] || mv))
                $fatal(1,"wrong service result");
            if(textwr && ({td,tr}!==supplied[110:74] || tv || wb_src!==0))
                $fatal(1,"wrong service bypass");
            if(wext && (!wv || {wd,wr}!==supplied[147:111]))
                $fatal(1,"wrong service write");
            if(cmd==RDREG && (xext || mext || textwr || wext))
                $fatal(1,"service read before writeback");
        end
    end
    wire [3:0] mask=ti[13] ? 4'b1111 : ti[12] ? (ta[1] ? 4'b1100 : 4'b0011) : 4'b0001 << ta[1:0];
    reg expected_hit0,expected_hit1;
    always @(posedge clk) begin
        expected_hit0<=line0[PN+1] && (!mstore || line0[PN]) &&
            ((tm0 && line0[PN-1:0]==te0[PN-1:0]) || (tm1 && line0[PN-1:0]==te1[PN-1:0]));
        expected_hit1<=line1[PN+1] && (!mstore || line1[PN]) &&
            ((tm0 && line1[PN-1:0]==te0[PN-1:0]) || (tm1 && line1[PN-1:0]==te1[PN-1:0]));
        if(!reset && tv && memory && mapped &&
           {hit0,hit1}!=={expected_hit0,expected_hit1})
            $fatal(1,"physical cache tag mismatch");
    end
    wire [3:0] expected_en=(tv && tstore && !issue_stop) ? mask : 4'h0;
    always @(posedge clk) if(!reset) begin
        if(qv && qhit && (call_q!==(qi[11:7]==1 && (qi[6:0]==JAL || qi[6:0]==JALR)) ||
                         pop_q!==(qi==32'h00008067)))
            $fatal(1,"wrong RAS predecode");
        if(!fill && (we0!==(hit0 ? expected_en : 4'd0) ||
                               we1!==(hit1 ? expected_en : 4'd0)))
            $fatal(1,"store lane mismatch");
        if(probe_valid && (probed || cmd==EVICT || cmd==DTAG))
            $fatal(1,"overlapping tag commands");
        if(div_ack && (active || wv || !div_req || !reply_slot(cmd)))
            $fatal(1,"divider completion conflict");
        if(tv && tload && !issue_stop && octet!==(ta[0] ? pair[15:8] : pair[7:0]))
            $fatal(1,"load byte mismatch");
        if(tv && tdiv && !issue_stop) $fatal(1,"divide committed without assistance");
        if(PA>28 && cmd==EVICT &&
           (!pending || (kind!=READ_LINE && kind!=OWN_LINE) ||
            idx[9:4]!==req_va[11:6] || din[PN-1:0]!==req_page))
            $fatal(1,"wrong D refill page");
        if(PA>28 && pending && run && (kind==READ_LINE || kind==OWN_LINE) && din!==req_pc)
            $fatal(1,"wrong D refill restart");
        if(div_ack && fpc!=req_pc+4) $fatal(1,"divider resume");
        if(qv && fpc!=(qpred ? {qtarget,2'b0} : qpc+4)) $fatal(1,"fetch invariant");
        if(mv && (mjump || mbranch) && !mmiss && {mlink,2'b0}!=mpc+4) $fatal(1,"link PC");
        if(local_replay && (tv || !active)) $fatal(1,"local replay validity");
        if(row_retry===1'bx) $fatal(1,"unresolved local replay request");
        if(row_retry && !issue_stop && {tlink,2'b0}!=mpc) $fatal(1,"local replay PC");
        if((|we0 || |we1) && (drain || (mv && mload && !row_retry)) && di_addr==dw_addr)
            $fatal(1,"cache row collision");
        if(cmd==RDREG && active) $fatal(1,"GPR port conflict");
    end
`endif
endmodule
