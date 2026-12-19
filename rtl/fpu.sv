// RV32F/D. Shared multicycle datapath with a 106-bit exact product,
// extended accumulator, gradual underflow and one rounding step for FMA.
// No lookup tables, external libraries or software assist are used.
module mc_unpack(
    input wire [63:0] src, input wire dbl,
    output wire [63:0] bits,
    output wire sign,zero,inf,nan,snan,sub,
    output wire [52:0] mant,
    output wire signed [13:0] exp
);
    assign bits=src;
    assign sign=dbl ? bits[63] : bits[31];
    wire [10:0] e=dbl ? bits[62:52] : {3'b0,bits[30:23]};
    wire [51:0] m=dbl ? bits[51:0] : {bits[22:0],29'b0};
    wire special=dbl ? &e : &e[7:0];
    assign zero=e==0 && m==0;
    assign sub=e==0 && m!=0;
    assign inf=special && m==0;
    assign nan=special && m!=0;
    assign snan=nan && !m[51];
    assign exp=$signed({3'd0,e==0 ? 11'd1 : e}) - (dbl ? 14'sd1023 : 14'sd127);
    assign mant={|e,m};
endmodule

// One unsigned 18 x 53 product. Each radix-2^17 step emits the low
// digit and adds the remaining upper part to the next partial product.
// The largest sum fits in 35 bits, so PCIN sign extension is always zero.
module mc_fp_row(
    input wire clk,
    input wire [17:0] a,
    input wire [52:0] b,
    output wire [70:0] product
);
`ifdef SYNTHESIS
    wire [47:0] p0,p1,p2,p3,c0,c1,c2;
    wire [18:0] x={1'b0,a};
    mc_mul_digit #(.XW(19)) d0(clk,1'b1,x,{1'b0,b[16:0]},48'b0,p0,c0,1'b0,16'd0);
    mc_mul_digit #(.XW(19),.Z(5),.PR(1))
        d1(clk,1'b1,x,{1'b0,b[33:17]},c0,p1,c1,1'b0,16'd0);
    mc_mul_digit #(.XW(19),.Z(5),.MR(1))
        d2(clk,1'b1,x,{1'b0,b[50:34]},c1,p2,c2,1'b0,16'd0);
    mc_mul_digit #(.XW(19),.Z(5),.MR(1),.PR(1))
        d3(clk,1'b1,x,{16'b0,b[52:51]},c2,p3,,1'b0,16'd0);
    reg [16:0] low;
    reg [50:0] lower;
    always @(posedge clk) begin
        low<=p0[16:0];
        lower<={p2[16:0],p1[16:0],low};
    end
    assign product={p3[19:0],lower};
`else
    // Three stages, including the input and output registers.
    reg [17:0] x;
    reg [52:0] y;
    reg [70:0] xy,q;
    always @(posedge clk) begin
        x<=a; y<=b;
        xy<=x*y;
        q<=xy;
    end
    assign product=q;
`endif
endmodule

// Three rows preserve every bit of the 53 x 53 significand product.
// Keep the six-cycle interface, including the two final carry segments.
module mc_product(input wire clk,input wire [52:0] a,b,output reg [105:0] p);
    wire [70:0] r0,r1,r2;
    mc_fp_row row0(clk,a[17:0],b,r0);
    mc_fp_row row1(clk,a[35:18],b,r1);
    mc_fp_row row2(clk,{1'b0,a[52:36]},b,r2);
    reg [88:0] lo;
    reg [69:0] hi;
    reg [35:0] low;
    reg [34:0] mid,top_b;
    reg [17:0] top_a;
    reg carry;
    always @(posedge clk) begin
        lo<={18'b0,r0}+{r1,18'b0};
        hi<=r2[69:0];
        low<=lo[35:0];
        {carry,mid}<={1'b0,lo[70:36]}+{1'b0,hi[34:0]};
        top_a<=lo[88:71];
        top_b<=hi[69:35];
        p<={top_b+{17'd0,top_a}+{34'd0,carry},mid,low};
    end
endmodule

module mc_fpu(
    input wire clk,reset,start,preview,preview_dbl,
    input wire [31:0] ins,integer_in,
    input wire [63:0] a,b,c,
    input wire [2:0] frm,
    output reg done,illegal,to_int,
    output reg [63:0] value,
    output reg [4:0] flags
);
    localparam IDLE=0,DECODE=1,NORMAL=2,MUL=3,ALIGN=5,ADD=6,ABS=7,
        NORM=8,SMALL=9,ROUND=10,PACK=11,DIV=12,SQRT=13,QUOT=14,
        INTPACK=16,ADD_HI=17,COMPARE=18,ABS_HI=19,WRITE_SUM=20,
        ORDER_MOVE=21,DENORM=23,ROUND_ADD=24;
    localparam FADD=0,FSUB=1,FMUL=2,FDIV=3,SIGN=4,MINMAX=5,CONVERT=8,
        ROOT=11,CMP=20,TOINT=24,FROMINT=26,MOVEX=28,MOVEF=30;
    localparam [63:0] QNAN_S=64'hffffffff7fc00000,QNAN_D=64'h7ff8000000000000;
    // Local launch stage. Validate NaN boxing before the exponent adder
    // and sample dynamic rounding before leaving the selected hart.
    reg [63:0] a_fmt,b_fmt,c_fmt;
    reg [31:0] op_ins,op_int,raw_word;
    reg [2:0] mode;
    reg unpacking,fused,int_zero;
    wire a_double=ins[25] ^ (ins[6:0]==7'h53 && ins[31:27]==CONVERT);
    always @(posedge clk) begin
        unpacking<=!reset && start;
        if(start) begin
            op_ins<=ins; op_int<=integer_in; raw_word<=a[31:0];
            int_zero<=integer_in==0;
            fused<=ins[6:0]!=7'h53;
            mode<=ins[14:12]==7 ? frm : ins[14:12];
            a_fmt<=a_double || &a[63:32] ? a : QNAN_S;
            b_fmt<=ins[25] || &b[63:32] ? b : QNAN_S;
            c_fmt<=ins[25] || &c[63:32] ? c : QNAN_S;
        end
    end
    wire [4:0] fn=op_ins[31:27];
    wire dbl=op_ins[25],in_d=!fused && fn==CONVERT ? !dbl : dbl;
    wire [2:0] f3=op_ins[14:12];

    // TOINT rejects a finite magnitude >= 2^32 before rounding. Test
    // the biased input exponent at unpack so the decode result mux
    // does not need to wait for a signed exponent comparator.
    reg too_large;
    always @(posedge clk) if(unpacking)
        too_large<=dbl ? av0[62:52]>11'd1054 : av0[30:23]>8'd158;
    // Predecode the normalizer destinations during unpack. They stay
    // unchanged through all subnormal shifts. A fused instruction's
    // apparent funct5 field is rs3, never its operation.
    reg cvt_int,do_mul,do_div,do_root;
    always @(posedge clk) begin
        cvt_int<=!fused && fn==TOINT;
        do_mul<=fused || fn==FMUL;
        do_div<=!fused && fn==FDIV;
        do_root<=!fused && fn==ROOT;
    end
    wire uns=op_ins[20];
    wire [63:0] av0,bv0,cv;
    wire sa0,sb0,sc0,za0,zb0,zc0,ia0,ib0,ic0,na0,nb0,nc0,sna0,snb0,snc0,suba0;
    wire signed [13:0] ea0,eb0,ec0;
    wire [52:0] ma0,mb0,mc0;
    mc_unpack ua(a_fmt,in_d,av0,sa0,za0,ia0,na0,sna0,suba0,ma0,ea0);
    mc_unpack ub(b_fmt,dbl,bv0,sb0,zb0,ib0,nb0,snb0,,mb0,eb0);
    mc_unpack uc(c_fmt,dbl,cv,sc0,zc0,ic0,nc0,snc0,,mc0,ec0);
    reg [63:0] av,bv;
    reg sa,sb,sc,za,zb,zc,ia,ib,ic,na,nb,nc,sna,snb,snc,suba;
    always @(posedge clk) begin
        av<=av0; bv<=bv0;
        {sa,sb,sc,za,zb,zc,ia,ib,ic,na,nb,nc,sna,snb,snc,suba}<=
            {sa0,sb0,sc0,za0,zb0,zc0,ia0,ib0,ic0,na0,nb0,nc0,sna0,snb0,snc0,suba0};
    end
    wire [63:0] qnan=dbl ? QNAN_D : QNAN_S;
    wire [9:0] cls={na && !sna,sna,ia && !sa,!sa && !(ia||na||suba||za),
        suba && !sa,za && !sa,za && sa,suba && sa,sa && !(ia||na||suba||za),ia && sa};
    wire prod_sign=sa^sb^(fused && op_ins[3]);
    wire term_sign=fused ? sc^op_ins[2] : sb^(fn==FSUB);
    wire bad_prod=(ia && zb) || (ib && za);
    wire [62:0] mag_a=dbl ? av[62:0] : {32'b0,av[30:0]};
    wire [62:0] mag_b=dbl ? bv[62:0] : {32'b0,bv[30:0]};
    reg less,equal;
    (* fsm_encoding="one_hot" *) reg [4:0] state;
    reg [6:0] count;
    reg [52:0] x,y,z;
    reg signed [13:0] ex,ey,ez,e,f;
    reg sx,sy;
    reg [109:0] acc,other;
    reg [109:0] sum;
    reg carry_low,cancelled;
    wire [105:0] product;
    // Start multiplying normal significands at another hart's result
    // or RESUME. Only a launch two cycles later may consume this
    // product. Decode still handles boxing, exceptions, zeros and
    // subnormal normalization before the product can affect the result.
    wire [52:0] ahead_a={1'b1,preview_dbl ? a[51:0] : {a[22:0],29'd0}};
    wire [52:0] ahead_b={1'b1,preview_dbl ? b[51:0] : {b[22:0],29'd0}};
    mc_product mult(.clk(clk),.a(preview ? ahead_a : x),
                    .b(preview ? ahead_b : y),.p(product));
    reg [1:0] lead;
    reg match_lead,early_normal;
    always @(posedge clk) begin
        lead<=reset ? 2'b00 : {lead[0],preview};
        if(start) match_lead<=lead[1];
        if(state==DECODE) early_normal<=match_lead && x[52] && y[52] &&
                      (!fused || z[52] || zc);
    end
`ifndef SYNTHESIS
    reg [63:0] test_a,test_b;
    reg test_dbl;
    always @(posedge clk) begin
        if(preview) begin
            if(!reset && (start || state!=IDLE || unpacking)) $fatal(1,"busy FP preview");
            test_a<=a; test_b<=b; test_dbl<=preview_dbl;
        end
        if(!reset && start && lead[1] && (test_dbl!=ins[25] || test_a!=a || test_b!=b))
            $fatal(1,"stale FP preview");
    end
`endif
    wire signed [13:0] emin=dbl ? -14'sd1022 : -14'sd126;
    wire signed [13:0] emax=dbl ? 14'sd1023 : 14'sd127;
    reg signed [13:0] target;
    always @(posedge clk) target<=cvt_int ? 14'sd52 : emin;
    // Form the positive gap before swapping the two significands.
    wire [13:0] gap=swap_ab ? f-e : e-f;
    wire [13:0] den_gap=target-e;
    reg [6:0] amount;
    reg zero_a,zero_b,swap_ab;
    // Compare both possible product exponents while the four DSP rows
    // are accumulating. The high product bit selects the correct order.
    reg signed [13:0] exponent_sum;
    reg below,below_inc,early_product;
    // Prepare both possible exponent distances while the last DSP
    // rows are summing. A normalized product can gain only one bit.
    reg [13:0] gap0,gap1;
    wire signed [13:0] sum_inc=exponent_sum+14'sd1;
    wire [13:0] actual_gap=product[105] ? gap1 : gap0;
    wire signed [13:0] product_exp=product[105] ? sum_inc : exponent_sum;
    wire [109:0] exact_product=product[105] ? {2'b0,product,2'b0} : {1'b0,product,3'b0};
    wire [109:0] addend={2'b0,z,55'b0};
    wire product_smaller=product[105] ? below_inc : below;
    always @(posedge clk) begin
        exponent_sum<=ex+ey;
        below<=exponent_sum<ez;
        below_inc<=sum_inc<ez;
        gap0<=exponent_sum<ez ? ez-exponent_sum : exponent_sum-ez;
        gap1<=sum_inc<ez ? ez-sum_inc : sum_inc-ez;
    end
    wire negative_int=!uns && op_int[31];
    reg [31:0] abs_int;
    always @(posedge clk) abs_int<=negative_int ? -op_int : op_int;
    wire [31:0] saturation=sa && !na ? (uns ? 0 : 32'h80000000) :
                                           (uns ? 32'hffffffff : 32'h7fffffff);
    function automatic [63:0] infinity(input s);
        infinity=dbl ? {s,11'h7ff,52'b0} : {32'hffffffff,s,8'hff,23'b0};
    endfunction
    function automatic [63:0] max_finite(input s);
        max_finite=dbl ? {s,11'h7fe,52'hfffffffffffff} : {32'hffffffff,s,8'hfe,23'h7fffff};
    endfunction
    function automatic [63:0] zero(input s);
        zero=dbl ? {s,63'b0} : {32'hffffffff,s,31'b0};
    endfunction
    function automatic [109:0] shr1(input [109:0] d);
        shr1={1'b0,d[109:2],|d[1:0]};
    endfunction
    function automatic [109:0] shr8(input [109:0] d);
        shr8={8'b0,d[109:9],|d[8:0]};
    endfunction
    // Shift by a power of two and OR all discarded bits into bit 0.
    // Each normal alignment step selects one of four wires per bit.
    (* keep="yes" *) wire [1:0] stride;
    assign stride=amount>=16 ? 3 : amount>=8 ? 2 : amount>=4 ? 1 : 0;
    wire [109:0] by4={4'b0,other[109:5],|other[4:0]};
    wire [109:0] by16={16'b0,other[109:17],|other[16:0]};
    wire [109:0] shifted=stride[1] ? (stride[0] ? by16 : shr8(other)) :
                                      (stride[0] ? by4 : shr1(other));
    // The leading bit of a normalized accumulator is bit 107.
    wire keep53=dbl || cvt_int;
    wire [52:0] retained=keep53 ? acc[107:55] : {29'b0,acc[107:84]};
    wire guard_bit=keep53 ? acc[54] : acc[83];
    wire sticky=keep53 ? |acc[53:0] : |acc[82:0];
    wire lost=guard_bit || sticky;
    reg increment;
    always @* case(mode)
        0: increment=guard_bit && (sticky || retained[0]);
        2: increment=sx && lost;
        3: increment=!sx && lost;
        4: increment=guard_bit;
        default: increment=0;
    endcase
    reg [53:0] rounded;
    reg [52:0] unrounded;
    reg round_up;
    reg nx,tiny;
    wire carry=dbl ? rounded[53] : rounded[24];
    wire normal_out=carry || (dbl ? rounded[52] : rounded[23]);
    // Prepare both exponent encodings in parallel with the significand
    // increment. PACK only selects one of them using the resulting carry.
    reg [10:0] bias0,bias1;
    reg above_max,at_max;
    always @(posedge clk) if(state==ROUND_ADD) begin
        bias0<=e[10:0]+(dbl ? 11'd1023 : 11'd127);
        bias1<=e[10:0]+(dbl ? 11'd1024 : 11'd128);
        above_max<=e>emax;
        at_max<=e==emax;
    end
    wire [10:0] biased=carry ? bias1 : bias0;
    wire [10:0] exponent=normal_out ? biased : 11'b0;
    wire to_inf=mode==0 || mode==4 || (mode==2 && sx) || (mode==3 && !sx);
    wire int_bad=(|rounded[53:32]) || (uns ? (sx && |rounded) :
                    (rounded[31] && (!sx || |rounded[30:0])));
    // Binary digit recurrence. Generate three extra bits plus a sticky
    // remainder. A binary32 root or quotient needs only 27 steps. All
    // input bits of its 24-bit radicand have entered by then.
    reg [57:0] rem;
    reg [55:0] root;
    reg [111:0] rad;
    wire [58:0] dsub={1'b0,rem}-{6'b0,y};
    wire [57:0] bring={rem[55:0],rad[111:110]};
    wire [58:0] ssub={1'b0,bring}-{1'b0,root,2'b01};
    wire injected=f3==0 ? sb : f3==1 ? !sb : sa^sb;
    wire use_round=fused || fn<=FDIV || fn==CONVERT || fn==ROOT || fn==TOINT || fn==FROMINT;
    // Validate the encoding during unpack instead of driving every
    // special-case result mux from a late rounding-mode decoder.
    reg bad_op;
    always @(posedge clk) bad_op<=op_ins[26] || (use_round && mode>4);
    wire choose_a=nb || (!na && ((less || (za && zb && sa)) ^ f3[0]));
    task automatic finish(input [63:0] v,input [4:0] fl);
        begin value<=v; flags<=fl; done<=1; state<=IDLE; end
    endtask
    task automatic reject;
        begin illegal<=1; done<=1; state<=IDLE; end
    endtask
    always @(posedge clk) begin
        done<=0;
        cancelled<=state==ABS && sum==0;
        if(state==NORM || state==ROUND) begin
            unrounded<=retained; round_up<=increment; nx<=lost;
        end
        if(reset) state<=IDLE;
        else case(state)
          // Load the low-level arithmetic registers on unpack. The
          // registered class flags are available on the following edge.
          IDLE: if(unpacking) begin
              x<=ma0; y<=mb0; z<=mc0; ex<=ea0; ey<=eb0; ez<=ec0;
              sx<=sa0; to_int<=0; flags<=0; illegal<=0;
              state<=DECODE;
          end
          DECODE: begin
              sy<=term_sign;
              less<=sa!=sb ? sa && !(za && zb) : sa ? mag_a>mag_b : mag_a<mag_b;
              equal<=av==bv || (za && zb);
              // The multiplier already sees the unpacked operands here.
              // A renormalized operand needs all six pipeline stages.
              early_product<=(x[52] || za) && (y[52] || zb);
              if(bad_op) reject();
              else if(do_mul) begin
                  if(bad_prod || na || nb || (fused && nc))
                      finish(qnan,{bad_prod || sna || snb || (fused && snc),4'b0});
                  else if(fused && (ia || ib) && ic && prod_sign!=term_sign) finish(qnan,16);
                  else if(ia || ib) finish(infinity(prod_sign),0);
                  else if(fused && ic) finish(infinity(term_sign),0);
                  else if(!fused && (za || zb)) finish(zero(prod_sign),0);
                  else begin sx<=prod_sign; state<=NORMAL; end
              end else case(fn)
                FADD,FSUB: begin
                    if(na || nb) finish(qnan,{sna || snb,4'b0});
                    else if(ia && ib && sa!=term_sign) finish(qnan,16);
                    else if(ia || ib) finish(infinity(ia ? sa : term_sign),0);
                    else state<=NORMAL;
                end
                FDIV: begin
                    if(na || nb) finish(qnan,{sna || snb,4'b0});
                    else if((za && zb) || (ia && ib)) finish(qnan,16);
                    else if(ia) finish(infinity(sa^sb),0);
                    else if(zb) finish(infinity(sa^sb),8);
                    else if(za || ib) finish(zero(sa^sb),0);
                    else begin sx<=sa^sb; state<=NORMAL; end
                end
                ROOT: begin
                    if(op_ins[24:20]!=0) reject();
                    else if(na) finish(qnan,{sna,4'b0});
                    else if(sa && !za) finish(qnan,16);
                    else if(ia || za) finish(av,0);
                    else state<=NORMAL;
                end
                SIGN: if(f3>2) reject();
                      else finish(dbl ? {injected,av[62:0]} : {32'hffffffff,injected,av[30:0]},0);
                MINMAX,CMP: state<=COMPARE;
                MOVEF: if(dbl || op_ins[24:20]!=0 || f3!=0) reject();
                       else finish({32'hffffffff,op_int},0);
                MOVEX: begin
                    to_int<=1;
                    if(op_ins[24:20]!=0) reject();
                    else if(f3==1) finish({54'b0,cls},0);
                    else if(!dbl && f3==0) finish({32'b0,raw_word},0);
                    else reject();
                end
                CONVERT: begin
                    if(op_ins[24:20]!={4'd0,!dbl}) reject();
                    else if(na) finish(qnan,{sna,4'b0});
                    else if(ia) finish(infinity(sa),0);
                    else if(za) finish(zero(sa),0);
                    else begin e<=ex; acc<={2'b0,x,55'b0}; state<=NORM; end
                end
                FROMINT: begin
                    if(op_ins[24:21]!=0) reject();
                    else if(int_zero) finish(zero(0),0);
                    else begin
                        // Place the top input bit at the accumulator's
                        // normal position and account for its weight.
                        sx<=negative_int; acc<={2'b0,abs_int,76'b0}; e<=31; state<=NORM;
                    end
                end
                TOINT: begin
                    to_int<=1;
                    if(op_ins[24:21]!=0) reject();
                    else if(na || ia || too_large) finish({32'b0,saturation},16);
                    else if(za) finish(0,0);
                    else begin acc<={2'b0,x,55'b0}; e<=ex; state<=SMALL; end
                end
                default: reject();
              endcase
          end
          COMPARE: begin
              if(fn==CMP) begin
                  to_int<=1;
                  if(f3>2) reject();
                  else finish({63'b0,!na && !nb && (f3==2 ? equal : f3==1 ? less : less || equal)},
                              {sna || snb || (f3!=2 && (na || nb)),4'b0});
              end else if(f3>1) reject();
              else finish(na && nb ? qnan : choose_a ? av : bv,{sna || snb,4'b0});
          end
          NORMAL: begin
              if(!x[52] && !za) begin x<=x<<1; ex<=ex-1; end
              if(!y[52] && !zb) begin y<=y<<1; ey<=ey-1; end
              if(!z[52] && !zc) begin z<=z<<1; ez<=ez-1; end
              if((x[52] || za) && (y[52] || zb || do_root) && (z[52] || zc || !fused)) begin
                  if(do_mul) begin
                      count<=early_normal ? 0 : early_product ? 4 : 5;
                      state<=MUL;
                  end
                  else if(do_div) begin
                      rem<={5'd0,x}; root<=0; count<=dbl ? 56 : 27; e<=ex-ey; state<=DIV;
                  end else if(do_root) begin
                      rad<=ex[0] ? {x,59'd0} : {1'b0,x,58'd0};
                      rem<=0; root<=0; count<=dbl ? 56 : 27; e<=ex>>>1; state<=SQRT;
                  end else begin
                      e<=ex; f<=ey; acc<={2'b0,x,55'b0}; other<={2'b0,y,55'b0};
                      zero_a<=za; zero_b<=zb; swap_ab<=ex<ey; state<=ORDER_MOVE;
                  end
              end
          end
          MUL: begin
              count<=count-1;
              if(count==0) begin
                  // Position the larger operand in the accumulator
                  // immediately. Keep both inputs unrounded through ADD.
                  if(fused && (za || zb)) begin
                      if(zc) finish(zero(sx==sy ? sx : mode==2),0);
                      else begin acc<=addend; e<=ez; sx<=sy; state<=NORM; end
                  end else if(!fused || zc) begin
                      acc<=exact_product; e<=product_exp; state<=NORM;
                  end else begin
                      if(product_smaller) begin
                          acc<=addend; e<=ez; sx<=sy; sy<=sx; other<=exact_product;
                      end else begin
                          acc<=exact_product; e<=product_exp; other<=addend;
                      end
                      amount<=actual_gap>=110 ? 7'd110 : actual_gap[6:0];
                      state<=actual_gap==0 ? ADD : ALIGN;
                  end
              end
          end
          ORDER_MOVE: begin
              if(zero_a && zero_b) finish(zero(sx==sy ? sx : mode==2),0);
              else if(zero_b) state<=NORM;
              else if(zero_a) begin acc<=other; e<=f; sx<=sy; state<=NORM; end
              else begin
                  if(swap_ab) begin
                      acc<=other; other<=acc; e<=f; f<=e; sx<=sy; sy<=sx;
                  end
                  amount<=gap>=110 ? 7'd110 : gap[6:0];
                  state<=e==f ? ADD : ALIGN;
              end
          end
          ALIGN: begin
              if(amount==1 || amount==4 || amount==8 || amount==16) state<=ADD;
              if(amount==110) begin other<=1; state<=ADD; end
              else begin
                  other<=shifted;
                  case(stride)
                    3: amount<=amount-16;
                    2: amount<=amount-8;
                    1: amount<=amount-4;
                    0: amount<=amount-1;
                  endcase
              end
          end
          ADD: begin
              {carry_low,sum[54:0]}<={1'b0,acc[54:0]}+
                  {1'b0,other[54:0]^{55{sx!=sy}}}+{55'b0,sx!=sy};
              state<=ADD_HI;
          end
          ADD_HI: begin
              sum[109:55]<=acc[109:55]+(other[109:55]^{55{sx!=sy}})+{54'b0,carry_low};
              state<=ABS;
          end
          ABS: begin
              // Register the full-width cancellation test before it drives
              // the floating-point result mux and exception outputs.
              if(sum[109]) begin
                  sum[54:0]<=-sum[54:0]; carry_low<=sum[54:0]==0; sx<=!sx; state<=ABS_HI;
              end else begin acc<=sum; state<=NORM; end
          end
          ABS_HI: begin
              sum[109:55]<=~sum[109:55]+{54'b0,carry_low};
              state<=WRITE_SUM;
          end
          WRITE_SUM: begin
              acc<=sum;
              state<=NORM;
          end
          DIV: begin
              rem<=dsub[58] ? rem<<1 : {dsub[56:0],1'b0};
              root<={root[54:0],!dsub[58]};
              count<=count-1; if(count==1) state<=QUOT;
          end
          SQRT: begin
              rem<=ssub[58] ? bring : ssub[57:0];
              rad<=rad<<2; root<={root[54:0],!ssub[58]};
              count<=count-1; if(count==1) state<=QUOT;
          end
          QUOT: begin
              acc<=dbl ? {2'b0,root,51'b0,|rem} : {2'b0,root[26:0],80'b0,|rem};
              state<=NORM;
          end
          NORM: begin
              // Update the entire accumulator on every normalization
              // cycle. A normal result has already been sampled above.
              // For an underflow, begin the sticky shift here and reduce
              // the remaining distance by advancing the exponent once.
              if(acc[108] || acc[107]) acc<=shr1(acc);
              else if(acc[106:100]==0) acc<=acc<<8;
              else acc<=acc<<1;
              if(cancelled) finish(zero(mode==2),0);
              else if(acc[108]) e<=e+1;
              else if(acc[107]) begin
                  // IEEE after-rounding tininess is evaluated at full
                  // precision with unbounded exponents, before denormalizing.
                  tiny<=e<emin && !(e==emin-1 && increment &&
                                        (dbl ? &retained : &retained[23:0]));
                  // Normal results already have stable guard, round
                  // and sticky bits here. Recompute after denormalization.
                  if(e>=target) state<=ROUND_ADD;
                  else begin e<=e+1; state<=SMALL; end
              end
              else if(acc[106:100]==0) e<=e-8;
              else e<=e-1;
          end
          SMALL: begin
              if(e>=target) state<=ROUND;
              else begin
                  amount<=den_gap>=110 ? 7'd110 : den_gap[6:0];
                  e<=target; state<=DENORM;
              end
          end
          DENORM: begin
              if(amount==1 || amount==8) state<=ROUND;
              if(amount==110) begin acc<=1; state<=ROUND; end
              else if(amount>=8) begin acc<=shr8(acc); amount<=amount-8; end
              else begin acc<=shr1(acc); amount<=amount-1; end
          end
          ROUND: state<=ROUND_ADD;
          ROUND_ADD: begin
              rounded<={1'b0,unrounded}+{53'b0,round_up};
              state<=cvt_int ? INTPACK : PACK;
          end
          INTPACK: begin
              if(int_bad) finish({32'b0,saturation},16);
              else finish({32'b0,sx ? -rounded[31:0] : rounded[31:0]},{4'b0,nx});
          end
          PACK: begin
              if(above_max || (at_max && carry))
                  finish(to_inf ? infinity(sx) : max_finite(sx),5);
              else finish(dbl ? {sx,exponent,rounded[51:0]} :
                                {32'hffffffff,sx,exponent[7:0],rounded[22:0]},
                          {3'b0,nx && tiny,nx});
          end
          default: state<=IDLE;
        endcase
    end
endmodule
