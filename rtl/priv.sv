// Supervisor execution environment. Implements the guest-visible bank of
// CSRs per hart and the SBI directly in hardware. No guest trap leaves PL.
module mc_priv #(parameter N=26)(
    input wire clk,reset,
    input wire [4:0] h,peek_h,
    output wire peek_fp_on,
    input wire [63:0] ticks,
    input wire [31:0] pc,ins,rs,instret,
    input wire [31:0] a0,a1,a2,a6,a7,
    input wire start,
    input wire [2:0] action,
    input wire [31:0] cause,tval,
    input wire [4:0] fp_flags,
    input wire fp_write,
    output wire [N-1:0] irq,wakeup,
    output wire supervisor,allow_user,mxr,fp_on,
    output wire [2:0] frm,
    output wire [31:0] satp,
    output reg done,illegal,
    output reg [31:0] ret,nextpc,
    output reg pair,
    output reg [31:0] second,
    output reg [2:0] fence, // 1 local D, 2 local I+D, 3 all I+D, 4 all I
    output reg boot,halt,
    output reg [31:0] online,
    input wire tx_ready,
    output wire tx_valid,
    output wire [7:0] tx_data,
    input wire rx_valid,
    input wire [7:0] rx_data,
    output reg rx_take
);
    localparam TRAP=0, CSR=1, SRET=2, SBI=3, FP=4;
    localparam BASE=32'h10, TIME=32'h54494d45, IPI=32'h735049,
               RFENCE=32'h52464e43, HSM=32'h48534d;
    localparam P_IDLE=0,P_CSR=1,P_WRITE=2,P_DONE=3,P_TX=4,P_SBI=5,P_VECTOR=6;
    reg [2:0] state;
    reg [31:0] s_mode,gie,stie,ssie,stip,ssip;
    reg [31:0] status [0:31],vec [0:31],scratch [0:31],epc [0:31],
               scause [0:31],stval [0:31],root [0:31];
    reg [7:0] fcsr [0:31];
    reg [2:0] counters [0:31];
    reg [63:0] deadline [0:31];
    reg [4:0] scan,scan_q,scan_qq,changed_hart;
    reg [1:0] changed;
    reg expired;
    reg [63:0] comparison;
    wire [31:0] enabled=(ssip & ssie) | (stip & stie);
    assign wakeup=enabled[N-1:0];
    assign irq=wakeup & gie[N-1:0];
    wire [31:0] sr=status[h];
    assign supervisor=s_mode[h];
    assign allow_user=sr[18];
    assign mxr=sr[19];
    assign fp_on=|sr[14:13];
    // Read only the two FS bits of another stalled hart. No updates
    // to that hart can occur while the current FP request owns the hub.
    assign peek_fp_on=|status[peek_h][14:13];
    assign frm=fcsr[h][7:5];
    assign satp=root[h];
    assign tx_valid=state==P_TX;
    assign tx_data=a0[7:0];
    wire [11:0] addr=ins[31:20];
    wire [31:0] operand=ins[14] ? {27'd0,ins[19:15]} : rs;
    wire [31:0] wrval=ins[13] ? (ins[12] ? ret & ~operand : ret | operand) : operand;
    wire writing=!ins[13] || |ins[19:15];
    wire [31:0] epc_in={pc[31:2],2'b0};
    wire [31:0] sanitized=wrval & 32'h000c6122;
    wire [31:0] delegated=ssie[h] && ssip[h] ? 32'h80000001 : 32'h80000005;
    wire [31:0] exception=cause==32'hffffffff ? delegated : cause;
    // The final response cycle also has room for the stvec adder.
    // Split it from hart selection and interrupt priority encoding.
    reg [29:0] vec_base;
    reg [4:0] vec_off;
    reg [4:0] init;
    integer i;
    wire [31:0] hart_bit=32'h1 << a0[4:0];
    wire [31:0] ipi_mask=a1==32'hffffffff ? 32'hffffffff :
        a1>=32 ? 32'd0 : a0 << a1[4:0];
    // Decode the two SBI selectors while P_IDLE accepts the request.
    // Keep the full 32-bit comparisons off the P_SBI writeback path.
    localparam [3:0] EXT_TIMER=0, EXT_WRITE=1, EXT_READ=2, EXT_SHUTDOWN=3,
        EXT_BASE=4, EXT_TIME=5, EXT_IPI=6, EXT_RFENCE=7, EXT_HSM=8, EXT_BAD=9;
    reg [3:0] extension;
    reg [2:0] function_id;
    reg modern,invalid_hart,bad_entry,started,available;
    always @(posedge clk) begin
        case(a7)
            0: extension<=EXT_TIMER;
            1: extension<=EXT_WRITE;
            2: extension<=EXT_READ;
            8: extension<=EXT_SHUTDOWN;
            BASE: extension<=EXT_BASE;
            TIME: extension<=EXT_TIME;
            IPI: extension<=EXT_IPI;
            RFENCE: extension<=EXT_RFENCE;
            HSM: extension<=EXT_HSM;
            default: extension<=EXT_BAD;
        endcase
        function_id<=|a6[31:3] ? 3'd7 : a6[2:0];
        modern<=a7>8;
        invalid_hart<=a0>=N;
        bad_entry<=|a1[1:0] || a1[31:28]!=8;
        started<=online[a0[4:0]];
        available<=a0==BASE || a0==TIME || a0==IPI || a0==RFENCE ||
                   a0==HSM || a0==1 || a0==2 || a0==8;
    end
    // Reset storage on a short sweep while the L2 is initialized.
    reg sweeping;
    always @(posedge clk) begin
        done<=0; rx_take<=0;
        scan<=scan+1; scan_q<=scan; scan_qq<=scan_q;
        comparison<=deadline[scan]; expired<=ticks>=comparison;
        // Suppress results from a stale scan after an SBI timer update.
        changed<={changed[0],1'b0};
        if(!(|changed) || scan_qq!=changed_hart) stip[scan_qq]<=expired;
        if(reset) begin
            state<=P_IDLE; online<=1; halt<=0; s_mode<='1; gie<=0;
            stie<=0; ssie<=0; stip<=0; ssip<=0;
            scan<=0; scan_q<=0; scan_qq<=0; changed<=0; init<=0; sweeping<=1;
        end else if(sweeping) begin
            status[init]<=0; vec[init]<=0; scratch[init]<=0; epc[init]<=0;
            scause[init]<=0; stval[init]<=0; root[init]<=0; fcsr[init]<=0;
            // Linux vDSO reads time directly from U mode.
            counters[init]<=3'b010; deadline[init]<='1;
            init<=init+1; if(init==31) sweeping<=0;
        end else case(state)
          P_IDLE: if(start) begin
              nextpc<=pc+4; ret<=0; second<=0; pair<=0; illegal<=0;
              fence<=0; boot<=0; state<=P_DONE;
              case(action)
                TRAP: begin
                    epc[h]<=epc_in; stval[h]<=tval; scause[h]<=exception;
                    s_mode[h]<=1; gie[h]<=0;
                    status[h][8]<=supervisor; status[h][5]<=sr[1]; status[h][1]<=0;
                    vec_base<=vec[h][31:2];
                    vec_off<=exception[31] && vec[h][0] ? exception[4:0] : 0;
                    state<=P_VECTOR;
                end
                SRET: begin
                    if(!supervisor) illegal<=1;
                    else begin
                        s_mode[h]<=sr[8]; gie[h]<=!sr[8] || sr[5];
                        status[h][1]<=sr[5]; status[h][5]<=1; status[h][8]<=0;
                        nextpc<=epc[h];
                    end
                end
                CSR: state<=P_CSR;
                SBI: state<=P_SBI;
                FP: begin
                    fcsr[h][4:0]<=fcsr[h][4:0] | fp_flags;
                    if(fp_write || |fp_flags) status[h][14:13]<=3;
                end
                default: illegal<=1;
              endcase
          end
          P_CSR: begin
              state<=P_WRITE;
              if((!supervisor && addr[9:8]!=0) ||
                  (writing && addr[11:10]==3) || ins[13:12]==0) illegal<=1;
              case(addr)
                12'h001,12'h002,12'h003: begin
                    if(!fp_on) illegal<=1;
                    case(addr[1:0])
                      1: ret<={27'b0,fcsr[h][4:0]};
                      2: ret<={29'b0,frm};
                      default: ret<={24'b0,fcsr[h]};
                    endcase
                end
                12'h100: ret<={&sr[14:13],sr[30:0]};
                12'h104: ret<={26'd0,stie[h],3'd0,ssie[h],1'b0};
                12'h105: ret<=vec[h];
                12'h106: ret<={29'b0,counters[h]};
                12'h10a: ret<=0;
                12'h140: ret<=scratch[h];
                12'h141: ret<=epc[h];
                12'h142: ret<=scause[h];
                12'h143: ret<=stval[h];
                12'h144: ret<={26'd0,stip[h],3'd0,ssip[h],1'b0};
                12'h180: ret<=root[h];
                12'hc00,12'hc01,12'hc02,12'hc80,12'hc81,12'hc82: begin
                    if(!supervisor && !counters[h][addr[1:0]]) illegal<=1;
                    if(addr[1]) ret<=instret;
                    else ret<=addr[7] ? ticks[63:32] : ticks[31:0];
                end
                default: illegal<=1;
              endcase
          end
          P_WRITE: begin
              state<=P_DONE;
              if(writing && !illegal) case(addr)
                12'h001: begin fcsr[h][4:0]<=wrval[4:0]; status[h][14:13]<=3; end
                12'h002: begin fcsr[h][7:5]<=wrval[2:0]; status[h][14:13]<=3; end
                12'h003: begin fcsr[h]<=wrval[7:0]; status[h][14:13]<=3; end
                12'h100: begin
                    status[h]<=sanitized; gie[h]<=wrval[1];
                    if(wrval[19:18]!=sr[19:18]) fence<=1;
                end
                12'h104: begin stie[h]<=wrval[5]; ssie[h]<=wrval[1]; end
                12'h105: vec[h]<={wrval[31:2],1'b0,wrval[0]};
                12'h106: counters[h]<=wrval[2:0];
                12'h140: scratch[h]<=wrval;
                12'h141: epc[h]<={wrval[31:2],2'b0};
                12'h142: scause[h]<=wrval;
                12'h143: stval[h]<=wrval;
                12'h144: ssip[h]<=wrval[1];
                12'h180: begin
                    root[h]<={wrval[31],9'b0,wrval[21:0]}; fence<=2;
                end
                default: ;
              endcase
          end
          P_SBI: begin
              state<=P_DONE; pair<=modern;
              case(extension)
                EXT_WRITE: state<=P_TX;
                EXT_READ: begin ret<=rx_valid ? {24'd0,rx_data} : 32'hffffffff; rx_take<=rx_valid; end
                EXT_SHUTDOWN: halt<=1;
                EXT_BASE: case(function_id)
                  0: second<=2; // SBI v0.2
                  1: second<=32'h4d43;
                  2: second<=1;
                  3: second<={31'd0,available};
                  4,5,6: second<=0;
                  default: ret<=-2;
                endcase
                EXT_TIME,EXT_TIMER: if(function_id==0 || extension==EXT_TIMER) begin
                            deadline[h]<={a1,a0}; stip[h]<=0;
                            changed_hart<=h; changed<=1;
                        end
                        else ret<=-2;
                EXT_IPI: if(function_id==0) ssip<=ssip | ipi_mask;
                     else ret<=-2;
                EXT_RFENCE: begin
                    // A superset flush is legal. It also avoids separate
                    // shootdown tracking for the implicit ASID of zero.
                    if(function_id==0) fence<=4;
                    else if(function_id==1 || function_id==2) fence<=3;
                    else ret<=-2;
                end
                EXT_HSM: begin
                    if(function_id==0) begin
                        if(invalid_hart || bad_entry) ret<=-3;
                        else if(started) ret<=-6;
                        else begin online<=online | hart_bit; boot<=1; end
                    end else if(function_id==2) begin
                        if(invalid_hart) ret<=-3;
                        else second<={31'b0,!started};
                    end else ret<=-2;
                end
                default: ret<=-2;
              endcase
          end
          P_TX: if(tx_ready) state<=P_DONE;
          P_VECTOR: begin
              nextpc<={vec_base+{25'd0,vec_off},2'b00};
              done<=1; state<=P_IDLE;
          end
          P_DONE: begin done<=1; state<=P_IDLE; end
          default: state<=P_IDLE;
        endcase
    end
endmodule
