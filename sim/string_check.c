/* SPDX-License-Identifier: Apache-2.0 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

extern int mc_strcmp(const unsigned char *,const unsigned char *);
extern unsigned char *mc_strcpy(unsigned char *,const unsigned char *);
extern void *mc_memcpy(void *,const void *,size_t);
static unsigned long compares,copies,seed=827;
static unsigned byte(void){
    seed=seed*1664525u+1013904223u;
    return seed>>24;
}
static void test(unsigned char *a,unsigned char *b) {
    unsigned i=0;
    while (a[i] && a[i]==b[i]) ++i;
    int expected=(int)a[i]-(int)b[i],y=mc_strcmp(a,b);
    if(expected!=y) {
        printf("FAIL comparison %lu at offset %u, got %d expected %d\n",compares,i,y,expected);
        exit(1);
    }
    ++compares;
}
static void copy_test(unsigned char *s,unsigned char *d,unsigned n,int string){
    unsigned size=n+string;
    d[-1]=d[size]=193;
    if ((string ? mc_strcpy(d,s) : mc_memcpy(d,s,n))!=d) exit(2);
    if(d[-1]!=193 || d[size]!=193) exit(3);
    for(unsigned j=0;j<size;j++) if(d[j]!=s[j]) exit(4);
    ++copies;
}
int main(void) {
    size_t page=sysconf(_SC_PAGESIZE);
    unsigned char *m=mmap(0,page*6,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    if(m==MAP_FAILED || mprotect(m+page,page,PROT_NONE) || mprotect(m+3*page,page,PROT_NONE) ||
       mprotect(m+5*page,page,PROT_NONE)) return 5;
    unsigned char *x=m,*y=m+2*page,*d=m+4*page+128;
    for(unsigned i=0;i<8;++i) x[i]=y[i]=113;
    for(unsigned k=0;k<4;++k){
        for(unsigned a=0;a<=255;++a)for(unsigned b=0;b<=255;++b) {
            x[k]=a; y[k]=b;
            test(x,y);
        }
        x[k]=y[k]=79;
    }
    for(unsigned n=0;n<1024;++n)
        for(unsigned i=0;i<4;i++) for(unsigned j=0;j<4;j++){
            unsigned char *a=x+page-n-1-i,*b=y+page-n-1-j;
            for(unsigned k=0;k<n;k++) a[k]=b[k]=byte()|1;
            a[n]=b[n]=0;
            for(unsigned k=1;k<=i;++k) a[n+k]=byte();
            for(unsigned k=1;k<=j;++k) b[n+k]=byte();
            test(a,b);test(b,a);test(a,a);
            copy_test(a,d+j,n,1);
            copy_test(a,d+j,n,0);
            if(n) {
                b[(byte()*257u+byte())%n]=byte();
                test(a,b); test(b,a);
            }
        }
    printf("RV32 string PASS comparisons=%lu copies=%lu page=%zu\n",compares,copies,page);
    return 0;
}
