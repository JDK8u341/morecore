// An ordinary compiled C program using the hardware ilp32d calling convention.
#include <stdint.h>
#include <math.h>
#include <stdio.h>
#include <fenv.h>

#ifndef __riscv_float_abi_double
#error fpcheck requires ilp32d
#endif

static volatile double two=2.,one=1.,zero=0.,half_ulp=0x1p-53,small=0x1p-1022;
static volatile double x=0x1.0000000000001p0,y=0x1.ffffffffffffep-1;
static volatile float xf=0x1.000002p0f,yf=0x1.fffffcp-1f;
static int errors;
#define CHECK(c) do { if(!(c)) {printf("FP mismatch at line %d\n",__LINE__); errors++;} } while(0)

__attribute__((noipa)) static double fused(double a,double b,double c){
    return __builtin_fma(a,b,c);
}
__attribute__((noipa)) static float fusedf(float a,float b,float c){
    return __builtin_fmaf(a,b,c);
}
__attribute__((noipa)) static double sum(double a,double b){return a+b;}
__attribute__((noipa)) static double ratio(double a,double b){return a/b;}
__attribute__((noipa)) static float product(float a,float b){return a*b;}
int main(void){
    CHECK(fesetround(FE_TONEAREST)==0);
    double root=sqrt(two);
    CHECK(root==0x1.6a09e667f3bcdp0);
    CHECK(sqrtf((float)two)==0x1.6a09e6p0f);
    CHECK(fused(x,y,-1.)==-0x1p-104);
    CHECK(fusedf(xf,yf,-1.f)==-0x1p-46f);
    CHECK(product(xf,yf)==1.f);
    CHECK(ratio(small,two)==0x1p-1023);
    CHECK(sum(one,half_ulp)==1.);
    CHECK(fesetround(FE_UPWARD)==0);
    CHECK(fegetround()==FE_UPWARD);
    CHECK(sum(one,half_ulp)==0x1.0000000000001p0);
    CHECK(fesetround(FE_TONEAREST)==0);
    CHECK(feclearexcept(FE_ALL_EXCEPT)==0);
    CHECK(isinf(ratio(one,zero)));
    CHECK(fetestexcept(FE_ALL_EXCEPT)==FE_DIVBYZERO);
    CHECK(isnan(ratio(zero,zero)));
    CHECK(fetestexcept(FE_ALL_EXCEPT)==(FE_DIVBYZERO|FE_INVALID));
    CHECK(feclearexcept(FE_ALL_EXCEPT)==0);
    printf("FP %s ilp32d sqrt(2)=%.16f fused_s=%a fused_d=%a\n",
           errors ? "FAIL":"PASS",root,(double)fusedf(xf,yf,-1.f),fused(x,y,-1.));
    return errors!=0;
}
