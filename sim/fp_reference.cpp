// Differential F/D verification against Berkeley SoftFloat's RISC-V target.
#include "Vmc_fpu.h"
extern "C" {
#include "softfloat.h"
}
#include <random>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <algorithm>

static std::mt19937_64 rng(0xac8807020);
static uint64_t cycles;
double sc_time_stamp(){return static_cast<double>(cycles);}
// Delay construction until Verilator has initialized its scope registry.
static Vmc_fpu& model(){
    static Vmc_fpu dut;
    return dut;
}
static int errors=0, tests=0, longest=0;
static FILE *code=nullptr, *records=nullptr;
static void word(FILE *fp,uint32_t v){
    for(int byte=0;byte<4;byte++) if(fputc((v>>(8*byte))&255,fp)==EOF) std::exit(3);
}
static void edge(){auto& f=model();++cycles;f.clk=0;f.eval();f.clk=1;f.eval();}
static uint64_t single(uint32_t x){return 0xffffffff00000000ull|x;}
static uint64_t random_fp(int d){
    static const uint64_t edge64[]={0,1,2,0x000fffffffffffff,0x0010000000000000,0x0010000000000001,
        0x3fe0000000000000,0x3ff0000000000000,0x3ff0000000000001,0x3fefffffffffffff,
        0x4000000000000000,0x41e0000000000000,0x41efffffffffffff,0x7fefffffffffffff,
        0x7ff0000000000000,0x7ff0000000000001,0x7ff8000000000000,0x7fffffffffffffff};
    static const uint32_t edge32[]={0,1,2,0x007fffff,0x00800000,0x00800001,0x3f000000,0x3f800000,
        0x3f800001,0x3f7fffff,0x40000000,0x4f000000,0x4f7fffff,0x7f7fffff,0x7f800000,
        0x7f800001,0x7fc00000,0x7fffffff};
    unsigned i=rng()%18;
    if(d) return rng()%3 ? rng() : edge64[i]^(rng()&1ull)<<63;
    return single(rng()%3 ? uint32_t(rng()) : edge32[i]^((rng()&1)<<31));
}
int check(int op,int d,int rm,uint64_t a,uint64_t b,uint64_t c,uint32_t x,int u,int scenario=-1){
    auto& f=model();
    const uint64_t operands[3]={a,b,c};
    const bool fused=op>=32;
    uint32_t ins=fused ? (0x43+4*(op-32)) : (0x53 | op<<27);
    ins|=d<<25;
    if(op==24 || op==26) ins|=u<<20;
    if(op==8) ins|=(!d)<<20;
    ins|=((op==4 || op==5 || op==20 || op==28 || op==30 || (rng()&1)) ? rm : 7)<<12;
    // Mix direct grants, successful previews and stale previews
    // without changing the seeded instruction or operand stream.
    if(scenario<0) scenario=tests&3;
    if(scenario){
        const bool abandon=scenario==3;
        f.preview_dbl=abandon ? !d : d;
        f.a=abandon ? ~a : a; f.b=abandon ? ~b : b;
        f.preview=1; edge(); f.preview=0;
        f.a=~a; f.b=~b; edge();
        if(abandon) edge();
    }
    f.ins=ins;f.a=a;f.b=b;f.c=c;f.integer_in=x;f.frm=rm;
    f.start=1;edge();f.start=0;
    // The shared register file can begin reading another hart at once.
    f.a=~a; f.b=~b; f.c=~c; f.integer_in=~x; f.ins=~ins; f.frm=rm^7;
    int n=0;
    do{edge();if(++n>400){fprintf(stderr,"timeout %08x\n",ins);exit(2);}}while(!f.done);
    longest=std::max(longest,n);
    const uint32_t raw=uint32_t(a);
    // Arithmetic on an invalidly boxed single uses a canonical quiet NaN.
    // FMV.X.W is a raw move and keeps the original low word.
    auto checked=[](uint64_t bits) { return (bits>>32)==0xffffffffULL ? bits : single(0x7fc00000); };
    if(op==8 ? d : !d) a=checked(a);
    if(!d) { b=checked(b); c=checked(c); }
    float32_t A{uint32_t(a)},B{uint32_t(b)},C{uint32_t(c)};
    float64_t D{a},E{b},F{c};
    uint64_t want=0;
    bool to_int=op==20 || op==24 || op==28;
    softfloat_roundingMode=rm;softfloat_exceptionFlags=0;
    if(fused) {
        if(op&2){A.v^=1u<<31; D.v^=1ull<<63;}
        if(op&1){C.v^=1u<<31; F.v^=1ull<<63;}
        want=d?f64_mulAdd(D,E,F).v:single(f32_mulAdd(A,B,C).v);
    } else switch(op) {
        case 0: want=d?f64_add(D,E).v:single(f32_add(A,B).v);break;
        case 1: want=d?f64_sub(D,E).v:single(f32_sub(A,B).v);break;
        case 2: want=d?f64_mul(D,E).v:single(f32_mul(A,B).v);break;
        case 3: want=d?f64_div(D,E).v:single(f32_div(A,B).v);break;
        case 4: {
            uint64_t sign=1ull<<(d?63:31);
            uint64_t source=rm==0?b:rm==1?~b:(a^b);
            want=(a & ~sign)|(source & sign);
            break;
        }
        case 5: {
            bool na=d?((a<<1)>0xffe0000000000000ull):((A.v<<1)>0xff000000u);
            bool nb=d?((b<<1)>0xffe0000000000000ull):((B.v<<1)>0xff000000u);
            bool lt=d?f64_lt_quiet(D,E):f32_lt_quiet(A,B);
            bool eq=d?f64_eq(D,E):f32_eq(A,B);
            if(eq && (d?(a>>63):(A.v>>31))) lt=true;
            want=na && nb ? (d?0x7ff8000000000000ull:single(0x7fc00000)) :
                na?b:nb?a:(lt^bool(rm))?a:b;
            break;
        }
        case 8: want=d?f32_to_f64(A).v:single(f64_to_f32(D).v);break;
        case 11: want=d?f64_sqrt(D).v:single(f32_sqrt(A).v);break;
        case 20: want=d?(rm==0?f64_le(D,E):rm==1?f64_lt(D,E):f64_eq(D,E)):
                        (rm==0?f32_le(A,B):rm==1?f32_lt(A,B):f32_eq(A,B));break;
        case 24: want=uint32_t(d?(u?f64_to_ui32(D,rm,true):f64_to_i32(D,rm,true)):
                                (u?f32_to_ui32(A,rm,true):f32_to_i32(A,rm,true)));break;
        case 26: want=d?(u?ui32_to_f64(x):i32_to_f64(x)).v:
                        single((u?ui32_to_f32(x):i32_to_f32(x)).v);break;
        case 28: {
            if(!rm) {want=raw;break;}
            unsigned width=d?52:23,emax=d?2047:255;
            uint64_t fraction=a&((1ull<<width)-1);
            unsigned exponent=(a>>width)&emax;
            bool neg=(a>>(d?63:31))&1;
            unsigned index=exponent==emax ?
                 (fraction ? 8+(fraction>>(width-1)) : (neg ? 0 : 7)) :
                 (exponent ? (neg ? 1 : 6) : (fraction ? (neg ? 2 : 5) : (neg ? 3 : 4)));
            want=1u<<index;
            break;
        }
        case 30: want=single(x);break;
    }
    if(records){
        // Run the same raw values on the board. f0..f2 are sources,
        // f3 is the FP destination, x5 and x6 are the integer operands.
        if(fused) ins|=2u<<27;
        if(fused || op<6 || op==20) ins|=1u<<20;
        if(op==26 || op==30) ins|=5u<<15;
        ins|=(to_int?6u:3u)<<7;
        word(code,ins);
        word(code,0x00008067u); // ret
        for(uint64_t v:operands){word(records,v);word(records,v>>32);}
        word(records,want);word(records,want>>32);word(records,x);
        word(records,softfloat_exceptionFlags|(rm<<5)|(to_int?256:0));
    }
    ++tests;
    if(f.illegal || f.to_int!=to_int || f.value!=want || f.flags!=softfloat_exceptionFlags) {
        if(errors++<30) printf("op=%d d=%d rm=%d i=%08x a=%016lx b=%016lx c=%016lx x=%08x got=%016lx/%02x expected=%016lx/%02x\n",
            op,d,rm,ins,a,b,c,x,uint64_t(f.value),f.flags,want,softfloat_exceptionFlags);
    }
    return n;
}
// Sweep precise alignment and cancellation boundaries in all rounding modes.
// Keep these simulation-only cases separate from the board image layout.
static void boundaries(int d) {
    const unsigned shift=d ? 52 : 23;
    const uint64_t one=d ? 0x3ff0000000000000ULL : single(0x3f800000);
    const uint64_t two=one+(1ULL<<shift),three=two+(1ULL<<(shift-1));
    const uint64_t tiny=d ? 1ULL : single(1);
    for(int rm=0;rm<5;rm++) {
        for(int gap=-111;gap<=111;gap++) {
            uint64_t other=one+uint64_t(gap)*(1ULL<<shift);
            for(int fused=32;fused<36;fused++) {
                check(fused,d,rm,one+1,one-1,other,0,0);
                check(fused,d,rm,two-1,two-1,other+1,0,0);
            }
        }
        for(unsigned i=0;i<=shift;i++) {
            uint64_t a=tiny+(1ULL<<i)-1;
            check(3,d,rm,a,three,0,0,0);
            check(11,d,rm,a,0,0,0,0);
            check(33,d,rm,a,one+1,a,0,0);
        }
    }
    int div=check(3,d,0,one,three,0,0,0);
    int root=check(11,d,0,two,0,0,0,0);
    int fma=check(32,d,0,one,three,one,0,0,0);
    int early=check(32,d,0,one,three,one,0,0,1);
    printf("binary%d FMA with preview %d cycles after grant\n",d?64:32,early);
    if(early+4!=fma) ++errors;
    printf("binary%d start to done: 1/3 %d cycles, sqrt(2) %d, fma(1,3,1) %d\n",
           d?64:32,div,root,fma);
}
static void illegal(uint32_t ins, int frm) {
    auto& f=model();
    f.ins=ins; f.frm=frm; f.start=1; edge(); f.start=0;
    int n=0;
    do {edge();if(++n>400) exit(2);} while(!f.done);
    tests++;
    if(!f.illegal) {
        if(errors++<30) printf("reserved encoding accepted %08x frm=%d\n",ins,frm);
    }
}
int main(int argc,char **argv){
    auto& f=model();
    if(argc==4){
        code=fopen(argv[2],"wb");records=fopen(argv[3],"wb");
        if(!code || !records) return 3;
    }
    f.reset=1;edge();f.reset=0;
    softfloat_detectTininess=softfloat_tininess_afterRounding;
    int runs=argc>1?atoi(argv[1]):2000;
    for(int d=0;d<2;d++) for(int op:{0,1,2,3,4,5,8,11,20,24,26,28,30,32,33,34,35})
        for(int i=0;i<runs;i++){
            if(op==30 && d) break;
            int rm=i%(op==20||op==4?3:op==5?2:5);
            if(op==28) rm=d?1:i%2;
            if(op==30) rm=0;
            auto a=random_fp(op==8?!d:d),b=random_fp(d),c=random_fp(d);
            if((op==8?d:!d) && i%53==0) a&=0x7fffffffffffffffULL;
            if(!d && i%59==0) b&=0x7fffffffffffffffULL;
            if(!d && i%61==0) c&=0x7fffffffffffffffULL;
            uint32_t x=rng();int u=rng()&1;
            check(op,d,rm,a,b,c,x,u);
        }
    for(int fmt:{0,1}){
        uint32_t base=0x53u|(fmt<<25);
        for(int rm:{5,6}) illegal(base|(rm<<12),0);
        for(int frm:{5,6,7}) illegal(base|0x7000,frm);
        illegal(base|(11u<<27)|(1u<<20),0); // FSQRT with nonzero rs2
        illegal(base|(26u<<27)|(2u<<20),0); // RV64 conversion
        illegal(base|(8u<<27)|(fmt<<20),0); // identical input and output
        illegal(base|(4u<<27)|(3u<<12),0);
        illegal(base|(5u<<27)|(2u<<12),0);
        illegal(base|(20u<<27)|(3u<<12),0);
        illegal(base|(1u<<26),0);           // unsupported format
    }
    illegal(0xe2000053,0); illegal(0xf2000053,0); // RV64 moves
    if(!code) { boundaries(0); boundaries(1); }
    if(code && (fclose(code) || fclose(records))) return 3;
    printf("RV32F/D tests=%d mismatches=%d longest=%d cycles\n",tests,errors,longest);
    return errors!=0;
}
