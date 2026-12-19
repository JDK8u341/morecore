// SPDX-License-Identifier: Apache-2.0
// Exercise the exact reader used on the PS without opening /dev/mem.
#define main mcctl_program
#include "../board/mcctl.c"
#undef main
#include <assert.h>

static int feed(struct reply *r,const char *str,int gap)
{
    for(;*str;++str){
        unsigned c=(unsigned char)*str|256|(gap?512:0);
        gap=0;
        int rc=reply_byte(r,c);
        if(rc){
            assert(!str[1]);
            return rc;
        }
    }
    return 0;
}

int main(void)
{
    struct reply r={.begin="MCBEGINabc",.end="MCENDabc"};
    assert(!feed(&r,"old bytes MCBE",0));
    assert(!feed(&r,"GINabc",1) && !r.started);
    assert(!feed(&r,"\nMCBEGINabc\r\n",0) && r.started);
    assert(feed(&r,"ok\r\nMCENDabc",0) && !r.truncated);
    r=(struct reply){.begin="MCBEGINabc",.end="MCENDabc"};
    assert(!feed(&r,"MCBEGINabc",1) && r.started && !r.truncated);
    assert(!feed(&r,"hello MCEN",0));
    assert(!feed(&r,"Dabc",1) && r.truncated);
    assert(feed(&r," MCENDabc",0) && r.truncated);
    r=(struct reply){.end="Linux ready"};
    assert(!feed(&r,"Linux re",0));
    assert(!feed(&r,"ady",1));
    assert(feed(&r,"Linux ready",0) && !r.truncated);
    r=(struct reply){.end="Linux ready",.failure="recovery mode"};
    assert(!feed(&r,"recovery ",0));
    assert(!feed(&r,"mode",1));
    assert(feed(&r,"recovery mode",0)==-1);
    r=(struct reply){0};
    assert(!feed(&r,"interactive",1) && !r.truncated);
    puts("CONSOLE HOST PASS old backlog, framing, lost payload, split marker, interactive");
}
