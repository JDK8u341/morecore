// Ordered service engine for precise exceptions, page walks, cache misses
// and shared execution units. Independent integer pipelines never use this
// path for an ordinary arithmetic, branch, or cache-hit load/store.
module mc_hub #(parameter N=26)(
    input wire clk,reset,init_done,
    input wire [31:0] entry,
    input wire [N-1:0] pending,
    input wire [N-1:0] retire_phase,
    input wire [4*N-1:0] kind,
    input wire [31:0] result,
    output wire [N-1:0] irq,
    output reg [N-1:0] sel,
    output reg [4:0] cmd,
    output reg [9:0] idx,
    output reg [31:0] din,
    output wire mem_start,
    output wire [2:0] mem_op,
    output wire [27:0] mem_addr,
    output wire [31:0] mem_data,
    output reg [N-1:0] who,
    input wire mem_done,
    input wire [31:0] mem_result,
    input wire tx_ready,rx_valid,
    input wire [7:0] rx_data,
    output wire tx_valid,rx_take,halt,
    output wire [7:0] tx_data,
    output wire [31:0] online,
    output reg [63:0] ticks,
    output reg [31:0] pc,ins,badaddr,last_cause,
    output wire [31:0] debug
);
    `include "link.svh"
    localparam TRAP=0,CSR=1,SRET=2,SBI=3,FP=4;
    localparam INIT=0,WAIT_INIT=1,BOOT0=2,BOOT1=3,BOOT2=4,PICK=5,GET=6,DECODE=7,
       WALK=8,MAP_PAGE=9,REFILL=10,WAIT_PRIV=11,FAULT=13,
       FENCE_OUT=14,GPR=15,GPR2=16,RESUME=17,ATOM_START=18,ATOM_READ=19,
       STORE_END=20,FP_WAIT=21,FP_MEM=22,FP_READ=23,FP_STORE=24,FP_SAVE=25,
       ATOM_ALU=26,FP_EXEC=28,UA_BEGIN=29,UA_READ=30,UA_MERGE=31,
       UA_STORE=32,UA_NEXT=33,UA_END=34,ARB1=35,ARB2=36,ARB3=37,ATOM_CHECK=38;
    localparam IFETCH=0,DMAP=1,ATOMIC=2,FPMEM=3,UA_LOW=4,UA_HIGH=5;
    reg [5:0] state,cnt;
    reg [4:0] h;
    reg [3:0] req;
    reg [N-1:0] mask,sleeping,skip;
    reg [2:0] delay_count;
    reg [31:0] va,rs1,rs2,instret,a0,a1,a2,a6,a7;
    wire [55:0] instret_hi;
    mc_high_counts #(.N(N)) high_words(
        .clk(clk),.reset(reset),.phase_in(retire_phase),.read(state==GET && cnt==6),
        .hart(h),.hi(instret_hi));
    reg [31:0] resume_pc,writeval,second;
    reg [4:0] rd;
    reg writeback,write_pair,retire;
    reg [2:0] fence;
    reg launch_secondary;
    reg [31:0] boot_hart,boot_pc,boot_arg;
    wire [N-1:0] boot_mask={{(N-1){1'b0}},1'b1} << boot_hart[4:0];
    wire [N-1:0] wakeup;
    // Snapshot eligibility after every grant. Each arbitration stage is
    // registered so that timer and IPI state never drives a long carry chain.
    reg [N-1:0] valid,candidates,winner;
    always @(posedge clk) begin
        valid<=pending & (~sleeping | wakeup) & ~skip;
        candidates<=|(valid & mask) ? valid & mask : valid;
        winner<=candidates & (~candidates + 1'b1);
    end
    reg [4:0] chosen;
    integer j;
    always @* begin
        chosen=0;
        for(j=0;j<N;j=j+1) if(winner[j]) chosen=chosen | j[4:0];
    end
    wire [3:0] selected_kind=kind[4*h+:4];
    assign debug={11'd0,cnt,h,req,state};
    wire [6:0] op=ins[6:0];
    wire [4:0] fn=ins[31:27];
    wire is_lr=fn==2;
    wire is_sc=fn==3;
    wire is_fpstore=op==7'h27;
    wire wide=ins[12];
    // Decode constants as INS returns. The entire register transaction
    // sees the same decode, even while result carries a later operand.
    reg is_ecall,early_system,no_gpr,fp_fast;
    reg is_break,is_sret,is_wfi,is_sfence,is_csr,amo_bad;
    reg should_wake;
    always @(posedge clk) begin
        if(state==GET && cnt==6) begin
            is_ecall<=result==32'h00000073;
            early_system<=result[6:0]==7'h0f ||
                (result[6:0]==7'h73 && result[14:12]==0 && result!=32'h00000073);
        end
        is_break<=ins==32'h00100073;
        is_sret<=ins==32'h10200073;
        is_wfi<=ins==32'h10500073;
        is_sfence<=ins[31:25]==7'h09 && ins[11:7]==0;
        is_csr<=ins[14:12]!=0;
        amo_bad<=ins[14:12]!=2 || (is_lr && ins[24:20]!=0);
        should_wake<=|(wakeup & who);
        no_gpr<=(req==ASSIST && (op==7'h07 || op==7'h27 ||
                (op==7'h2f && is_lr) ||
                (op==7'h73 && !is_ecall && (ins[14] || ins[19:15]==0)))) ||
                (req==UNALIGNED && op==7'h03);
        fp_fast<=req==ASSIST && ((op[6:4]==3'b100 && op[1:0]==3) ||
                      (op==7'h53 && fn!=26 && fn!=30));
    end

    // Shared private floating-point state, indexed by hart and architectural
    // register number. The bank has no path to ARM software.
    (* ram_style="block" *) reg [63:0] freg [0:1023];
    reg [63:0] fq,f1,f2,f3,fout;
    reg [4:0] flags;
    reg fp_changed,upper;
    // The FPU captures its operands and rounding mode at FP_EXEC.
    // Use the idle service bus and floating register read port for
    // a different waiting hart. This is a hint, never a grant. PICK
    // rechecks the winner and the actual request must still be ASSIST.
    reg [N-1:0] peek_target;
    reg [4:0] peek_h;
    reg [3:0] step;
    reg [31:0] peek_pc,peek_ins;
    reg peek_ready,peek_valid,save_result,finish_peek;
    // The third FPR read is already in flight when the operation
    // becomes eligible. Capture its result even if FP_WAIT ends now.
    always @(posedge clk) finish_peek<=!reset && state==FP_WAIT && step==8;
    wire peek_fp_on;
    wire use_peek=peek_ready && |(winner & peek_target);
    // Requests remain stable while stopped. Classify the read-ahead
    // instruction alongside the three floating register accesses.
    always @(posedge clk)
        peek_valid<=peek_fp_on && kind[4*peek_h+:4]==ASSIST;
    wire [6:0] peek_op=peek_ins[6:0];
    wire [4:0] peek_fn=peek_ins[31:27];
    wire peek_math=(peek_op[6:4]==3'b100 && peek_op[1:0]==3) ||
                    (peek_op==7'h53 && peek_fn!=26 && peek_fn!=30);
    // Launch the first synchronous FPR read directly from the incoming
    // instruction. Its two multiplicands are available in GET cycle 9.
    wire [4:0] fi=cnt==6 ? result[19:15] : cnt==7 ? ins[24:20] : ins[31:27];
    wire [4:0] pi=step==6 ? peek_ins[19:15] : step==7 ? peek_ins[24:20] : peek_ins[31:27];
    wire [9:0] fp_read=state==FP_WAIT ? {peek_h,pi} : {h,fi};
    always @(posedge clk) begin
        fq<=freg[fp_read];
        if(state==FP_SAVE || save_result) freg[{h,ins[11:7]}]<=fout;
    end
    wire priv,sum,mxr,fp_on;
    // GET holds the hart index for at least seven clocks before DECODE.
    // Register the wide CSR bank selection before permission checks.
    // RESUME still samples the live privilege after TRAP or SRET.
    reg decode_priv,decode_fp;
    always @(posedge clk) begin
        decode_priv<=priv;
        decode_fp<=fp_on;
    end
    wire [2:0] frm;
    wire [31:0] satp;
    wire fp_done,fp_illegal,fp_int;
    wire [63:0] fp_result;
    wire [4:0] fp_flags;
    // The result write uses the old owner at the RESUME edge. If the
    // following floating request is already buffered, that same edge
    // can also grant the next hart. Keep the normal arbiter priority.
    reg primed;
    always @(posedge clk) primed<=!reset && peek_ready && fp_done;
    wire chain=state==RESUME && primed && save_result && use_peek && !halt;
    wire pick=(state==PICK && |(winner & ~skip) && !halt) || chain;
    // Speculation expires after two edges. Only the two initial FPRs
    // feed the preview, independently of the third synchronous read.
    reg first_product;
    always @(posedge clk)
        first_product<=!reset && state==GET && cnt==8 && fp_fast && decode_fp;
    wire preview=first_product ||
                 (peek_ready && (state==RESUME || (state==FP_WAIT && fp_done)));
    mc_fpu fpu(.clk(clk),.reset(reset),.start(state==FP_EXEC),.ins(ins),
        .preview(preview),.preview_dbl(first_product ? ins[25] : peek_ins[25]),
        .a(f1),.b(f2),.c(f3),.integer_in(rs1),.frm(frm),
        .done(fp_done),.illegal(fp_illegal),.to_int(fp_int),
        .value(fp_result),.flags(fp_flags));
    reg priv_start;
    reg [2:0] action;
    reg [31:0] cause,tval;
    wire priv_done,illegal,pair,boot;
    wire [31:0] ret,nextpc,ret2;
    wire [2:0] priv_fence;
    mc_priv #(.N(N)) environment(
        .clk(clk),.reset(reset),.h(h),.peek_h(peek_h),.peek_fp_on(peek_fp_on),.ticks(ticks),.pc(pc),.ins(ins),
        .rs(rs1),.instret(instret),.a0(a0),.a1(a1),.a2(a2),.a6(a6),.a7(a7),
        .start(priv_start),.action(action),.cause(cause),.tval(tval),
        .fp_flags(flags),.fp_write(fp_changed),.irq(irq),.wakeup(wakeup),
        .supervisor(priv),.allow_user(sum),.mxr(mxr),.fp_on(fp_on),.frm(frm),.satp(satp),
        .done(priv_done),.illegal(illegal),.ret(ret),.nextpc(nextpc),.pair(pair),
        .second(ret2),.fence(priv_fence),.boot(boot),.halt(halt),.online(online),
        .tx_ready(tx_ready),.tx_valid(tx_valid),.tx_data(tx_data),
        .rx_valid(rx_valid),.rx_data(rx_data),.rx_take(rx_take));

    reg walk_start;
    reg [1:0] walk_type;
    reg [2:0] purpose;
    reg [31:0] walk_va;
    wire walk_done,walk_fault,walk_access_fault,writable;
    wire [27:0] translated;
    wire walker_req;
    wire [2:0] walker_op;
    wire [27:0] walker_addr;
    wire [31:0] walker_data;
    // Advance the shared TLB epoch while the GPR response issues.
    // No request can be selected between FENCE_OUT and RESUME.
    reg [N-1:0] flush_mask;
    always @(posedge clk) begin
        flush_mask<=0;
        if(!reset && state==FENCE_OUT) begin
            if(fence==3) flush_mask<='1;
            if(fence==2) flush_mask<=who;
        end
`ifndef SYNTHESIS
        if(!reset && |flush_mask && walk_start) $fatal(1,"TLB flush overlaps translation");
`endif
    end
    mc_tlb #(.N(N)) translations(
        .h(h),.flush_mask(flush_mask),
        .clk(clk),.reset(reset),.start(walk_start),.va(walk_va),.satp(satp),
        .supervisor(priv),.sum(sum),.mxr(mxr),.access_type(walk_type),
        .done(walk_done),.fault(walk_fault),.access_fault(walk_access_fault),
        .writable(writable),.pa(translated),.mem_start(walker_req),.mem_op(walker_op),
        .mem_addr(walker_addr),.mem_data(walker_data),.mem_done(mem_done),.mem_result(mem_result));
    reg go;
    reg [2:0] operation;
    reg [27:0] address;
    reg [31:0] data;
    assign mem_start=go || walker_req;
    assign mem_addr=walker_req ? walker_addr : address;
    assign mem_data=walker_req ? walker_data : data;
    assign mem_op=walker_req ? walker_op : operation;

    // LR reserves one word. Exclusive grants invalidate all reservations
    // within that line, even when the write comes from a hardware PTE update.
    reg [25:0] reservation [0:31];
    reg [31:0] reserved;
    reg [25:0] selected_reservation;
    reg sc_ok;
    always @(posedge clk) begin
        selected_reservation<=reservation[h];
        sc_ok<=reserved[h] && selected_reservation==translated[27:2];
    end
    integer r;
    always @(posedge clk) begin
        if(reset) reserved<=0;
        else begin
            if(mem_start && (mem_op==REFILL_X || mem_op==EXCLUSIVE))
                for(r=0;r<N;r=r+1)
                    if(reservation[r][25:4]==mem_addr[27:6]) reserved[r]<=0;
            if(state==ATOM_START && is_sc) reserved[h]<=0;
            if(state==ATOM_READ && mem_done && is_lr) begin
                reservation[h]<=address[27:2]; reserved[h]<=1;
            end
            if(state==FAULT) reserved[h]<=0;
        end
    end
    reg [31:0] atomic_value;
    wire less=fn[3] ? writeval<rs2 : $signed(writeval)<$signed(rs2);
    always @* case(fn)
        0: atomic_value=writeval+rs2;
        4: atomic_value=writeval^rs2;
        8: atomic_value=writeval|rs2;
        12: atomic_value=writeval&rs2;
        16,24: atomic_value=less ? writeval : rs2;
        20,28: atomic_value=less ? rs2 : writeval;
        default: atomic_value=rs2;
    endcase

    // Split unaligned accesses only after validating both translations.
    // The high part may be on a non-contiguous physical page.
    reg [27:0] low_addr,high_addr;
    reg [31:0] low_data,high_data;
    reg ua_upper;
    wire ua_write=op==7'h23;
    wire ua_split=ins[13] || va[1:0]==3;
    wire [4:0] ua_shift={va[1:0],3'b0};
    wire [63:0] ua_words={high_data,low_data} >> ua_shift;
    wire [63:0] ua_store={32'b0,rs2} << ua_shift;
    wire [63:0] ua_bits=(ins[13] ? 64'hffffffff : 64'hffff) << ua_shift;
    wire [63:0] ua_merged=({high_data,low_data} & ~ua_bits) | (ua_store & ua_bits);

    // Do not refill a private DTLB before its valid RAM is
    // cleared. The ordinary arbiter and translation walk cover the
    // sweep. One shared guard also covers a back-to-back remote fence.
    reg [4:0] flush_time;
    wire mapping_ready=flush_time[4];
    always @(posedge clk) begin
        if(reset || (state==FENCE_OUT && fence>=1 && fence<=3))
            flush_time<=0;
        else if(!mapping_ready)
            flush_time<=flush_time+1'b1;
    end

    // Core service bus. GET pipelines the request and operand reads.
    always @* begin
        cmd=IDLE; idx=0; din=0; sel=who;
        case(state)
          INIT: begin cmd=SCRUB; sel='1; idx={cnt,4'b0}; end
          BOOT0: begin sel=boot_mask; cmd=WRREG; idx=10; din=boot_hart; end
          BOOT1: begin sel=boot_mask; cmd=WRREG; idx=11; din=boot_arg; end
          BOOT2: begin sel=boot_mask; cmd=RUN; idx=1; din=boot_pc; end
          GET: case(cnt)
            0: cmd=PC;
            1: cmd=INS;
            2: cmd=VA;
            3: cmd=PAGE_COUNT;
            // Speculate the two SBI selectors in free slots while the
            // instruction word returns. Only an ECALL can consume them.
            5: if(req==ASSIST) begin cmd=RDREG; idx=16; end
            6: if(req==ASSIST) begin cmd=RDREG; idx=17; end
            7: begin cmd=RDREG; idx[4:0]=is_ecall ? 5'd10 : ins[19:15]; end
            8: begin cmd=RDREG; idx[4:0]=is_ecall ? 5'd11 : ins[24:20]; end
            9: begin cmd=RDREG; idx=12; end
            default: ;
          endcase
          FP_WAIT: if(step<2 && |peek_target) begin
              sel=peek_target;
              cmd=step==0 ? INS : PC;
          end
          MAP_PAGE: if(mapping_ready) begin cmd=MAP; din={15'd0,writable,translated[27:12]}; end
          FENCE_OUT: case(fence)
            1: cmd=FLUSH_D;
            2: cmd=FLUSH;
            3: begin cmd=FLUSH; sel='1; end
            4: begin cmd=FENCEI; sel='1; end
            5: cmd=FENCEI;
            default: ;
          endcase
          GPR: if(writeback) begin cmd=WRREG; idx[4:0]=rd; din=writeval; end
          GPR2: begin cmd=WRREG; idx=11; din=second; end
          RESUME: begin cmd=RUN; idx[1:0]={retire,priv}; din=resume_pc; end
          default: ;
        endcase
    end
`ifndef SYNTHESIS
    reg [N-1:0] launched;
    reg selected_peek;
    always @(posedge clk) begin
        selected_peek<=!reset && pick && use_peek;
        if(reset) launched<=0;
        else begin
            if(chain && (launch_secondary || |(winner & (who | skip)) || !peek_valid))
                $fatal(1,"FP handoff to unavailable request");
            if(pick) begin
                if(|(winner & launched)) $fatal(1,"duplicate hub grant");
                if((winner & pending)!=winner) $fatal(1,"grant without request");
                launched<=winner;
            end
            if(save_result && state!=RESUME) $fatal(1,"FP result write outside resume");
            if(selected_peek && (state!=FP_EXEC || who!=peek_target || h!=peek_h ||
                    !peek_math || !fp_on || selected_kind!=ASSIST || ins!=peek_ins || pc!=peek_pc))
                $fatal(1,"FP read-ahead owner mismatch");
            if(state==FP_WAIT && |(peek_target & who))
                $fatal(1,"FP read-ahead collision");
            if((state==RESUME && !chain) || state==ARB1) launched<=0;
        end
        if(!reset && priv_start && action==FP && state!=RESUME && state!=GPR)
            $fatal(1,"floating commit out of order");
    end
`endif
    task automatic exception(input [31:0] number,input [31:0] value);
        begin cause<=number; tval<=value; state<=FAULT; end
    endtask
    task automatic environment_call(input [2:0] what);
        begin action<=what; priv_start<=1; state<=WAIT_PRIV; end
    endtask
    task automatic translate(input [31:0] v,input [1:0] access,input [2:0] reason);
        begin
            walk_va<=v; walk_type<=access; purpose<=reason;
            walk_start<=1; state<=WALK;
        end
    endtask
    always @(posedge clk) begin
        priv_start<=0; walk_start<=0; go<=0; save_result<=0;
        if(finish_peek) f3<=fq;
        if(reset || state==PICK || chain) peek_ready<=0;
        if(reset) begin
            ticks<=0; state<=INIT; cnt<=0; mask<='1; sleeping<=0;
            skip<=0; delay_count<=0; launch_secondary<=0;
            who<=0; h<=0; last_cause<=0; badaddr<=0;
        end else begin
            ticks<=ticks+1;
            if(delay_count!=0) delay_count<=delay_count-1;
            else skip<=0;
            case(state)
              INIT: begin cnt<=cnt+1; if(cnt==63) state<=WAIT_INIT; end
              WAIT_INIT: if(init_done) begin
                  boot_hart<=0; boot_pc<=entry; boot_arg<=32'h8f000000; state<=BOOT0;
              end
              BOOT0: state<=BOOT1;
              BOOT1: state<=BOOT2;
              BOOT2: begin state<=ARB1; launch_secondary<=0; end
              ARB1: state<=ARB2;
              ARB2: state<=ARB3;
              ARB3: state<=PICK;
              PICK: ;
              GET: begin
                  cnt<=cnt+1;
                  case(cnt)
                    // The hart and its stopped request have already been
                    // stable across the two registered response stages.
                    4: req<=selected_kind;
                    5: begin
                        pc<=result;
                        if(req==FETCH) begin
                            ins<=0; resume_pc<=result; translate(result,2,IFETCH);
                        end
                    end
                    6: begin ins<=result; resume_pc<=pc; end
                    7: begin
                        f1<=fq;
                        va<=result; rd<=ins[11:7];
                        case(req)
                          TRANSLATE_R,TRANSLATE_W: translate(result,{1'b0,req==TRANSLATE_W},DMAP);
                          INTERRUPT: exception(32'hffffffff,0);
                          BAD_PC: exception(0,{result[31:1],1'b0});
                          ASSIST: if(early_system) state<=DECODE;
                          default: ;
                        endcase
                    end
                    8: begin
                        f2<=fq;
                        instret<=ins[27] ? instret_hi[55:24] : {instret_hi[23:0],result[7:0]};
                        if(req==READ_LINE || req==OWN_LINE) begin
                            address<={result[27:12],va[11:0]}; operation<=req==OWN_LINE ? REFILL_X : REFILL_D;
                            go<=1; state<=REFILL;
                        end
                    end
                    9: begin
                        f3<=fq;
                        // By now effective addresses, store FP data and
                        // both halves of instret are available. Dispatch
                        // operations that require no general register.
                        if(no_gpr) begin
                            rs1<=0;
                            state<=DECODE;
                        end
                    end
                    10: begin
                        a6<=result;
                        // A fused instruction or a register-only FP op
                        // has all three inputs now. FCVT from integer and
                        // FMV from integer still wait for the GPR port.
                        if(fp_fast) begin
                            if(decode_fp) begin
                                resume_pc<=pc+4; retire<=1; state<=FP_EXEC;
                            end else exception(2,ins);
                        end
                    end
                    11: a7<=result;
                    12: begin
                        rs1<=result; a0<=result;
                        if(req==ASSIST && op==7'h73 && !is_ecall) state<=DECODE;
                    end
                    13: begin rs2<=result; a1<=result; if(!is_ecall) state<=DECODE; end
                    14: begin a2<=result; state<=DECODE; end
                    default: ;
                  endcase
              end
              DECODE: begin
                  resume_pc<=pc+4; retire<=1;
                  case(op)
                    7'h03,7'h23: if(req==UNALIGNED) translate(va,{1'b0,ua_write},UA_LOW);
                                 else exception(2,ins);
                    7'h73: begin
                        if(is_csr) environment_call(CSR);
                        else if(is_ecall) begin
                            if(decode_priv) environment_call(SBI);
                            else exception(8,0);
                        end else if(is_break) exception(3,pc);
                        else if(is_sret && decode_priv) environment_call(SRET);
                        else if(is_wfi && decode_priv) begin
                            if(should_wake) state<=RESUME;
                            else begin sleeping<=sleeping | who; state<=ARB1; end
                        end else if(is_sfence && decode_priv) begin
                            fence<=2; state<=FENCE_OUT;
                        end else exception(2,ins);
                    end
                    7'h0f: if(ins[14:12]==1) begin fence<=5; state<=FENCE_OUT; end
                           else exception(2,ins);
                    7'h2f: begin
                        if(amo_bad) exception(2,ins);
                        else if(|va[1:0]) exception(is_lr ? 4 : 6,va);
                        else case(fn)
                          0,1,2,3,4,8,12,16,20,24,28: translate(va,{1'b0,!is_lr},ATOMIC);
                          default: exception(2,ins);
                        endcase
                    end
                    7'h07,7'h27: begin
                        upper<=0;
                        if(!decode_fp || ins[14:13]!=1) exception(2,ins);
                        else if(|va[1:0] || (wide && va[2])) exception(is_fpstore ? 6 : 4,va);
                        else translate(va,{1'b0,is_fpstore},FPMEM);
                    end
                    7'h43,7'h47,7'h4b,7'h4f,7'h53:
                        if(!decode_fp) exception(2,ins); else state<=FP_EXEC;
                    default: exception(2,ins);
                  endcase
              end
              FAULT: begin
                  retire<=0; writeback<=0; write_pair<=0;
                  last_cause<=cause; badaddr<=tval; environment_call(TRAP);
              end
              WALK: if(walk_done) begin
                  if(walk_fault) begin
                      case(walk_type)
                        2: exception(walk_access_fault ? 1 : 12,walk_va);
                        1: exception(walk_access_fault ? 7 : 15,walk_va);
                        default: exception(walk_access_fault ? 5 : 13,walk_va);
                      endcase
                  end else case(purpose)
                    IFETCH: begin address<=translated; operation<=REFILL_I; go<=1; state<=REFILL; end
                    DMAP: state<=MAP_PAGE;
                    ATOMIC: state<=ATOM_CHECK;
                    FPMEM: state<=FP_MEM;
                    UA_LOW: begin
                        low_addr<={translated[27:2],2'b0}; ua_upper<=0;
                        if(ua_split) translate({va[31:2],2'b0}+4,{1'b0,ua_write},UA_HIGH);
                        else state<=UA_BEGIN;
                    end
                    UA_HIGH: begin high_addr<=translated; state<=UA_BEGIN; end
                    default: exception(2,ins);
                  endcase
              end
              MAP_PAGE: if(mapping_ready) state<=RESUME;
              REFILL: if(mem_done) state<=RESUME;
              WAIT_PRIV: if(priv_done) begin
                  if(illegal) exception(2,ins);
                  else begin
                      resume_pc<=nextpc;
                      if(action==CSR || action==SBI) begin
                          writeback<=1; writeval<=ret; write_pair<=pair; second<=ret2;
                          if(action==SBI) rd<=10;
                      end
                      if(boot) begin
                          boot_hart<=a0; boot_pc<=a1; boot_arg<=a2; launch_secondary<=1;
                      end
                      fence<=priv_fence;
                      state<=priv_fence!=0 ? FENCE_OUT :
                             (action==SBI || (action==CSR && rd!=0)) ? GPR : RESUME;
                  end
              end
              FENCE_OUT: state<=GPR;
              GPR: state<=write_pair ? GPR2 : RESUME;
              GPR2: state<=RESUME;
              RESUME: begin
                  skip<=who; delay_count<=5;
                  // Arbitration continued while the previous request
                  // was in service. Filter the stale winner until RUN
                  // has traversed both directions of the registered tree.
                  state<=launch_secondary ? BOOT0 : PICK;
              end
              ATOM_CHECK: state<=ATOM_START;
              ATOM_START: begin
                  writeback<=1;
                  if(is_sc && !sc_ok) begin writeval<=1; state<=GPR; end
                  else begin
                      address<=translated; operation<=is_lr ? LOAD : EXCLUSIVE;
                      go<=1; state<=ATOM_READ;
                  end
              end
              ATOM_READ: if(mem_done) begin
                  writeval<=is_sc ? 0 : mem_result;
                  state<=is_lr ? GPR : ATOM_ALU;
              end
              ATOM_ALU: begin data<=atomic_value; operation<=UPDATE; go<=1; state<=STORE_END; end
              STORE_END: if(mem_done) state<=GPR;
              FP_EXEC: begin
                  // The round-robin mask changed at PICK. Let it
                  // propagate through both registered arbitration stages
                  // before reading any other floating operands.
                  step<=14; state<=FP_WAIT; peek_target<=0;
              end
              FP_WAIT: begin
                  if(step!=10) step<=step+1'b1;
                  case(step)
                    15: begin peek_target<=winner & ~who & ~skip; peek_h<=chosen; end
                    5: peek_ins<=result;
                    6: peek_pc<=result;
                    7: f1<=fq;
                    8: begin f2<=fq; peek_ready<=peek_math && peek_valid && |peek_target; end
                    default: ;
                  endcase
                  if(fp_done) begin
                      if(fp_illegal) begin peek_ready<=0; exception(2,ins); end
                      else begin
                          // The FPR write and flags commit on the same
                          // edge as RUN, before granting any other hart.
                          resume_pc<=pc+4; flags<=fp_flags; fp_changed<=!fp_int;
                          action<=FP; priv_start<=1;
                          if(fp_int) begin writeback<=1; writeval<=fp_result[31:0]; state<=GPR; end
                          else begin fout<=fp_result; save_result<=1; state<=RESUME; end
                      end
                  end
              end
              FP_MEM: begin
                  address<={translated[27:3],translated[2] | upper,2'b0};
                  operation<=is_fpstore ? EXCLUSIVE : LOAD; go<=1; state<=FP_READ;
              end
              FP_READ: if(mem_done) begin
                  if(is_fpstore) begin
                      operation<=UPDATE; data<=upper ? f2[63:32] : f2[31:0];
                      go<=1; state<=FP_STORE;
                  end else begin
                      fp_changed<=1;
                      if(upper) fout[63:32]<=mem_result;
                      else fout<={32'hffffffff,mem_result};
                      upper<=1; state<=wide && !upper ? FP_MEM : FP_SAVE;
                  end
              end
              FP_STORE: if(mem_done) begin upper<=1; state<=wide && !upper ? FP_MEM : RESUME; end
              // Commit the flags and FS dirty state in parallel with
              // GPR writeback or RUN. FP never returns a CSR value or
              // a trap here. The hart index is stable through this edge.
              FP_SAVE: begin
                  action<=FP; priv_start<=1;
                  state<=writeback ? GPR : RESUME;
              end
              UA_BEGIN: begin
                  address<=ua_upper ? high_addr : low_addr;
                  operation<=ua_write ? EXCLUSIVE : LOAD; go<=1; state<=UA_READ;
              end
              UA_READ: if(mem_done) begin
                  if(ua_upper) high_data<=mem_result;
                  else low_data<=mem_result;
                  state<=ua_write ? UA_MERGE : UA_NEXT;
              end
              UA_MERGE: begin
                  data<=ua_upper ? ua_merged[63:32] : ua_merged[31:0];
                  operation<=UPDATE; go<=1; state<=UA_STORE;
              end
              UA_STORE: if(mem_done) state<=UA_NEXT;
              UA_NEXT: begin
                  ua_upper<=1;
                  if(!ua_upper && ua_split) state<=UA_BEGIN;
                  else state<=ua_write ? RESUME : UA_END;
              end
              UA_END: begin
                  writeback<=1;
                  writeval<=ins[13] ? ua_words[31:0] : {{16{!ins[14] && ua_words[15]}},ua_words[15:0]};
                  state<=GPR;
              end
              default: state<=INIT;
            endcase
            if(pick) begin
                  who<=winner; h<=chosen; mask<=~(winner | (winner-1'b1));
                  sleeping<=sleeping & ~winner;
                  cnt<=0;
                  state<=use_peek ? FP_EXEC : GET;
                  if(peek_ready) begin
                      pc<=peek_pc; ins<=peek_ins; rd<=peek_ins[11:7]; req<=ASSIST;
                  end
                  retire<=use_peek; writeback<=0; write_pair<=0; fence<=0;
                  flags<=0; fp_changed<=0;
            end
        end
    end
endmodule
