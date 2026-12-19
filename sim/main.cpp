#include "Vmc_soc.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <vector>
#include <string>
#include <cassert>

static uint64_t current_cycle=0;
double sc_time_stamp() {return static_cast<double>(current_cycle);}

// Synchronous line model of the PL DDR bridge. There is no ISA simulator
// here. All instructions, translations, cache hits and misses execute in RTL.
static uint32_t ram[1u<<26], rd[16], wr[16];
static unsigned long long setting(const char *s, unsigned long long d) {
    return getenv(s) ? strtoull(getenv(s),nullptr,0) : d;
}
int main(int argc,char **argv) {
    Verilated::commandArgs(argc,argv);
    Vmc_soc m;
#ifdef MC_HP0
    m.host_event=0;
#endif
    m.entry=setting("ENTRY",0x80000000);
    for(int i=1;i<argc;i++){
        if(argv[i][0]=='+') continue; // Verilog plusarg
        char *name=nullptr;
        unsigned long addr=strtoul(argv[i],&name,0);
        assert(*name==':' && addr>=0x80000000 && addr<0x90000000);
        auto f=fopen(name+1,"rb");
        if(!f){perror(name+1);return 1;}
        auto n=fread(reinterpret_cast<unsigned char*>(ram)+(addr&0xfffffff),1,0x90000000-addr,f);
        assert(!ferror(f) && feof(f)); fclose(f);
        fprintf(stderr,"%s 0x%08lx %zu bytes\n",name+1,addr,n);
    }
    const uint64_t max=setting("CYCLES",3000000),trace=setting("TRACE",~0ull);
    const int latency=setting("LATENCY",10);
    const unsigned spread=setting("LATENCY_SPREAD",0);
    uint32_t random_delay=setting("LATENCY_SEED",1);
    assert(latency>0 && spread<1000000);
    int delay=0;
    bool error=false;
    uint32_t written=0,reads=0,stores=0,prev=0;
    m.clk=0;m.reset=1;m.dram_done=0;m.dram_rdata=0;
    m.tx_ready=1;m.rx_valid=0;m.rx_data=0;
    std::string output;
    auto report=[&](uint64_t i) {
        fprintf(stderr,"t=%llu debug=%08x online=%04x pc=%08x ins=%08x last=%08x tval=%08x misses=%u R=%u W=%u\n",
            (unsigned long long)i,m.debug,m.online,m.pc,m.ins,m.last_cause,m.badaddr,m.misses,reads,stores);
    };
    for(uint64_t i=0;i<max;i++) {
        current_cycle=i;
        m.clk=0;m.reset=i<16;
        m.dram_done=delay==1; if(delay) --delay;
        m.dram_rdata=rd[m.dram_ridx];m.eval();
        if(!m.reset && m.dram_we){wr[m.dram_widx]=m.dram_wdata; written|=1<<m.dram_widx;}
        if(!m.reset && m.dram_start){
            assert(delay==0);
            delay=latency;
            if(spread) {
                random_delay=random_delay*1664525u+1013904223u;
                delay+=random_delay%spread;
            }
            assert(m.dram_addr < (1u<<22)); // model has only the local 256 MiB
            uint32_t *line=ram+(m.dram_addr<<4);
            if(m.dram_store){
                assert(written==65535); written=0; memcpy(line,wr,64);stores++;
            } else {memcpy(rd,line,64);reads++;}
        }
        if(!m.reset && m.tx_valid) {
            putchar(m.tx_data);fflush(stdout);output+=char(m.tx_data);
            if(output.find("MoreCore Linux ready")!=std::string::npos) {report(i);m.final();return 0;}
            if(output.find("FAIL")!=std::string::npos || output.find("Kernel panic")!=std::string::npos) error=true;
            if(output.size()>512) output.erase(0,256);
        }
        if(i>=trace && ((m.debug&63)==7 || (m.debug&63)==13 || (m.debug&63)==17)) report(i);
        if(m.last_cause!=prev && setting("FAULTS",0)) report(i);
        prev=m.last_cause;
        if(i && i%10000000==0) report(i);
        if(!m.reset && m.halt) {report(i); m.final(); return error ? 1 : 0;}
        m.clk=1;m.eval();
    }
    report(max); m.final();return 124;
}
