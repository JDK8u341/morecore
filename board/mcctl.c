// Native ARM-side loader. Use only with the MoreCore overlay loaded.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef MC_GP0_BASE
#define MC_GP0_BASE 0x40000000
#endif

static volatile uint32_t *reg;
enum {ID=0,CMD=1,ADDR=2,ONLINE=3,CHARIO=4,INDEX=5,VALUE=6,
      CYC_L=8,CYC_H=9,PC=10,INS=11,TVAL=12,CAUSE=13,DEBUG=14,MISS=15};
enum {CAL=1,BUSY=2,RUNNING=4,HALTED=8,ERR=16,TX=32,RX=64};
static uint8_t page[4096] __attribute__((aligned(64)));
static void fail(const char *what){perror(what);exit(1);}
static void die(const char *why){fprintf(stderr,"%s\n",why);exit(1);}
static double now(void){
    struct timespec ts;
    if(clock_gettime(CLOCK_MONOTONIC,&ts)) fail("clock");
    return ts.tv_sec+ts.tv_nsec*1e-9;
}
static uint64_t ticks(void){
    uint32_t h,l;
    do { h=reg[CYC_H];l=reg[CYC_L]; }while(h!=reg[CYC_H]);
    return ((uint64_t)h<<32)|l;
}
static void status(void) {
    unsigned debug=reg[DEBUG],dropped=debug>>21;
    printf("ID=%08x status=%02x online=%04x cycles=%" PRIu64 " PC=%08x ins=%08x cause=%08x tval=%08x debug=%08x console_dropped=%u%s L2miss=%u\n",
        reg[ID],reg[CMD],reg[ONLINE],ticks(),reg[PC],reg[INS],reg[CAUSE],reg[TVAL],debug,
        dropped,dropped==2047?"+":"",reg[MISS]);
}
// Time-sampled snapshots of the ordered service controller. This is a
// residency profile, not an instruction counter or a count of requests.
static void sample(unsigned n){
    unsigned hart[32]={0},req[16]={0},state[64]={0};
    unsigned userspace=0,active=0;
    if(!n || n>1000000) die("bad sample count");
    uint32_t start_miss=reg[MISS],x=71371;
    uint64_t t0=ticks();
    for(unsigned i=0;i<n;i++){
        uint32_t d=reg[DEBUG];
        state[d&63]++;
        if((d&63)!=5){
            active++;
            hart[(d>>10)&31]++;
            req[(d>>6)&15]++;
            userspace+=reg[PC]<0x80000000u;
        }
        x=x*1664525+1013904223; usleep(75+(x>>26));
    }
    printf("Samples=%u busy=%u user_pc=%u cycles=%" PRIu64 " L2miss=%u\n",
           n,active,userspace,ticks()-t0,reg[MISS]-start_miss);
    printf("hart"); for(int i=0;i<32;i++) if(hart[i])printf(" %d=%u",i,hart[i]);
    printf("\nrequest"); for(int i=0;i<16;i++) if(req[i])printf(" %d=%u",i,req[i]);
    printf("\nstate"); for(int i=0;i<64;i++) if(state[i])printf(" %d=%u",i,state[i]);
    puts("");
}
static void wait_idle(void){
    double end=now()+3;
    do {
        unsigned s=reg[CMD];
        if(s&ERR)die("MIG AXI response error");
        if(s&RUNNING)die("CPU owns DDR. Load the overlay again before loading another image.");
        if((s&(BUSY|CAL))==CAL)return;
    }while(now()<end);
    status();die("MIG not idle");
}
static void putpage(uint32_t addr){
    const uint32_t *p=(const uint32_t *)page;
    wait_idle();
    reg[ADDR]=addr;
    for(int i=0;i<1024;i++)reg[1024+i]=p[i];
    reg[CMD]=1;
    wait_idle();
}
static void checkpage(uint32_t addr){
    const uint32_t *p=(const uint32_t *)page;
    wait_idle();
    reg[ADDR]=addr;reg[CMD]=2;
    wait_idle();
    for(int i=0;i<1024;i++) {
        reg[INDEX]=i;
        uint32_t v=reg[VALUE];
        if(v!=p[i]){
            fprintf(stderr,"Readback failed at %08x, wrote %08x read %08x\n",addr+4*i,p[i],v);
            exit(1);
        }
    }
}
static void load(const char *file,uint32_t addr,uint32_t limit){
    FILE *in=fopen(file,"rb");
    if(!in)fail(file);
    if(fseek(in,0,SEEK_END))fail("seek");
    long len=ftell(in);
    if(len<=0 || (unsigned long)len>limit-addr)die("invalid image size");
    rewind(in);
    double t=now();
    for(long i=0;i<len;i+=4096){
        size_t n=len-i<4096?(size_t)(len-i):4096;
        memset(page,0,sizeof(page));
        if(fread(page,1,n,in)!=n)fail("read");
        putpage(addr+i);
        checkpage(addr+i);
    }
    fclose(in);
    printf("DDR verified %s @%08x %ld bytes (%.3fs)\n",file,addr,len,now()-t);
}
static void memory_test(void){
    unsigned a[18]={0};
    for(int i=1;i<=16;i++)a[i]=1u<<(11+i);
    a[17]=0xffff000;
    for(int pass=0;pass<2;pass++)for(int n=0;n<18;n++){
        unsigned x=0x7a997ea5^a[n];
        for(int j=0;j<4096;j++){
            x^=x<<13;x^=x>>17;x^=x<<5;page[j]=x;
        }
        if(!pass)putpage(a[n]);else checkpage(a[n]);
    }
    puts("DDR PASS, 18 distinct 4 KiB pages including A12..A27 and last page");
}
static void memory_full(void){
    wait_idle();
    double t=now();
    for(int pass=0;pass<2;pass++){
        unsigned x=0xcbe5210d;
        for(uint32_t addr=0;addr<0x10000000;addr+=sizeof(page)){
            for(unsigned j=0;j<sizeof(page)/4;j++){
                x^=x<<13;x^=x>>17;x^=x<<5;
                ((uint32_t *)page)[j]=x^addr;
            }
            if(!pass)putpage(addr);else checkpage(addr);
            if((addr&0x03ffffff)==0x03fff000)
                printf("%s %u MiB elapsed %.3f s\n",pass?"verified":"wrote",
                       (unsigned)((addr+sizeof(page))>>20),now()-t);
        }
    }
    puts("DDR FULL PASS, 256 MiB, 67108864 32-bit words");
}
static struct termios save;
static int tty;
static volatile sig_atomic_t stop;
static void restore(void){if(tty)tcsetattr(0,TCSANOW,&save);}
static void interrupted(int sig){(void)sig;stop=1;}
struct reply {
    const char *end,*begin,*failure;
    size_t end_at,begin_at,failure_at;
    int started,truncated;
};
static int token_byte(const char *s,size_t *pos,unsigned c){
    if(!s || !*s)return 0;
    *pos=c==(unsigned char)s[*pos]?*pos+1:(c==(unsigned char)s[0]);
    return !s[*pos];
}
static int reply_byte(struct reply *r,unsigned word){
    // Bit 9 belongs to the first valid byte following a gap. Old output
    // left behind before the command frame is allowed to have gaps.
    if(word&512){
        r->begin_at=r->end_at=r->failure_at=0;
        if(r->started)r->truncated=1;
    }
    unsigned c=word&255;
    if(!r->started && token_byte(r->begin,&r->begin_at,c))r->started=1;
    if(token_byte(r->failure,&r->failure_at,c))return -1;
    return token_byte(r->end,&r->end_at,c);
}
static int console(int timeout,const char *match,const char *begin){
    int lock=open("/run/lock/morecore-console",O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC,0600);
    if(lock<0)fail("console lock");
    if(flock(lock,LOCK_EX|LOCK_NB))die("MoreCore console in use. Detach the other terminal with Ctrl-].");
    double end=now()+timeout;
    struct reply reply={.end=match,.begin=begin};
    if(match && !strcmp(match,"MoreCore Linux ready"))
        reply.failure="MoreCore recovery: persistent root unavailable. RAM console only.";
    int in=1;
    if(isatty(0) && !tcgetattr(0,&save)){
        struct termios t=save;cfmakeraw(&t);
        tty=1;atexit(restore);tcsetattr(0,TCSANOW,&t);
    }
    signal(SIGINT,interrupted);signal(SIGTERM,interrupted);
    while(!stop) {
        // Drain a burst before doing a host write. A system call per byte
        // makes a live terminal unnecessarily slow at boot and under load.
        unsigned char buf[4096];
        size_t count=0;
        int activity=0,matched=0,gap=0;
        while(count<sizeof buf){
            unsigned c=reg[CHARIO];if(!(c&256))break;
            buf[count++]=c&255;activity=1;
            gap|=c&512;
            matched=reply_byte(&reply,c);
            if(matched)break;
        }
        if(count && fwrite(buf,1,count,stdout)!=count)fail("console output");
        if(gap)fprintf(stderr,"MoreCore: console output lost while TX FIFO was full\n");
        if(matched<0)return 126;
        if(matched)return reply.truncated?125:0;
        if(reg[CMD]&ERR)die("DDR bus error");
        if((reg[CMD]&HALTED) && !(reg[CMD]&TX) && !activity) {
            usleep(2000);
            if(!(reg[CMD]&TX))return match?2:0;
        }
        if(in && (reg[CMD]&RX)){
            struct pollfd p={0,POLLIN,0};
            if(poll(&p,1,0)>0){
                unsigned char c;
                if(read(0,&c,1)==1){
                    if(c==29)break;
                    reg[CHARIO]=c;activity=1;
                }else in=0;
            }
        }
        if(timeout && now()>end){putchar('\n');status();return 124;}
        if(!activity)usleep(500);
    }
    return 0;
}
int main(int argc,char **argv){
    if(argc<2)die("mcctl status | clock | sample [COUNT] | ddrtest | ddrfull | bare FILE | linux [DIR [KERNEL]] | console [TIMEOUT [MATCH [BEGIN]]] | stop");
    setbuf(stdout,NULL);
    int fd=open("/dev/mem",O_RDWR|O_SYNC);
    if(fd<0)fail("/dev/mem");
    void *p=mmap(NULL,8192,PROT_READ|PROT_WRITE,MAP_SHARED,fd,MC_GP0_BASE);
    if(p==MAP_FAILED)fail("GP0");
    reg=p;
    if((reg[ID]&0xffffff00)!=0x4d430200)die("Unexpected overlay ID");
    unsigned n=reg[ID]&255;
    if(!strcmp(argv[1],"status"))status();
    else if(!strcmp(argv[1],"sample"))sample(argc>2?atoi(argv[2]):10000);
    else if(!strcmp(argv[1],"clock")){
        if(!(reg[CMD]&RUNNING))die("Start a payload before measuring the PL counter");
        double t=now();uint64_t a=ticks();usleep(2000000);
        uint64_t b=ticks();double dt=now()-t;
        printf("PL cycles=%" PRIu64 " ARM monotonic=%.6f s clock=%.4f MHz\n",b-a,dt,(b-a)/dt/1e6);
    }else if(!strcmp(argv[1],"ddrtest"))memory_test();
    else if(!strcmp(argv[1],"ddrfull"))memory_full();
    else if(!strcmp(argv[1],"bare") && argc==3){
        load(argv[2],0x80000000,0x8e000000);reg[CMD]=4;
    }else if(!strcmp(argv[1],"linux")){
        if(argc>=3 && chdir(argv[2]))fail("images");
        const char *kernel=argc>3?argv[3]:"Image";
        char dtb[40];snprintf(dtb,sizeof(dtb),"mc%u%s.dtb",n,!strcmp(kernel,"Image-25")?"":"-100");
        load(kernel,0x80400000,0x8e000000);
        load("initramfs.cpio.gz",0x8e000000,0x8f000000);
        load(dtb,0x8f000000,0x90000000);
        reg[CMD]=5;
    }else if(!strcmp(argv[1],"console")){
        return console(argc>2?atoi(argv[2]):0,argc>3?argv[3]:NULL,argc>4?argv[4]:NULL);
    }else if(!strcmp(argv[1],"stop")){
        if(!(reg[CMD]&HALTED))die("Reset only after SBI shutdown");
        reg[CMD]=8;usleep(20000);wait_idle();
    }else die("unknown command");
    munmap(p,8192);close(fd);
    return 0;
}
