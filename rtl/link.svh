// Synchronous service port. All cycles are in the core clock domain.
// One transaction is ordered at a time, local cache hits remain independent.
localparam [4:0]
  IDLE=0, PC=1, INS=2, VA=3, RDREG=4, PAGE_COUNT=5, WRREG=6, RUN=7,
  IWORD=8, ITAG=9, DWORD=10, DTAG=11, MAP=12, FLUSH=13, FENCEI=14,
  EVICT=15, PROBE_S=16, PROBE_X=17, DRAIN=18, SCRUB=19,
  PROBE_RESULT=21, FLUSH_D=22;
localparam [3:0]
  FETCH=0, TRANSLATE_R=1, TRANSLATE_W=2, READ_LINE=3, OWN_LINE=4,
  ASSIST=5, INTERRUPT=6, UNALIGNED=7, BAD_PC=8;
localparam [2:0] REFILL_I=0, REFILL_D=1, REFILL_X=2, LOAD=3, EXCLUSIVE=4, UPDATE=5;
localparam [2:0] CLEAN_INVALIDATE=6, ZERO_LINE=7;
// PAGE_COUNT returns the physical page in [PA-1:12] and the low
// retirement count in [7:0]. The previous VA reply supplies the offset.
// Command is sampled on edge N. The controller sees a register read at N+5
// or a BRAM (DRAIN) read at N+6. See fabric.sv.
localparam [4:0] LINK=5;

// Commands that leave the shared inbound data word unused. They can
// transport a quotient while the hub reads another hart's state.
function automatic reply_slot(input [4:0] opcode);
    case(opcode)
        IDLE,PC,INS,VA,RDREG,PAGE_COUNT,PROBE_RESULT,DRAIN: reply_slot=1;
        default: reply_slot=0;
    endcase
endfunction
