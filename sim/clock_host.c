// SPDX-License-Identifier: Apache-2.0
// Exercise the guest policy without ever changing the host's clock.
#define main mcclock_entry
#include "../sw/mcclock.c"
#undef main
#include <assert.h>

int main(void)
{
    struct tm leap = { .tm_year = 140, .tm_mon = 1, .tm_mday = 29 };
    assert(calendar(&leap) == 2214086400LL * NS);
    leap.tm_year = 139;
    assert(!calendar(&leap));
    leap.tm_year = 200;
    assert(!calendar(&leap));
    leap = (struct tm){ .tm_year = 199, .tm_mon = 11, .tm_mday = 31,
                        .tm_hour = 23, .tm_min = 59, .tm_sec = 59 };
    assert(calendar(&leap) == 4102444799LL * NS);
    assert(!plausible(4102444800LL * NS) && !plausible(0));
    const struct sample absent = {0}, image = { 1797379200LL * NS, 0, "image", false };
    struct sample ps = { 1850000000LL * NS, NS, "PS", true };
    struct sample rtc = { 1850000001LL * NS, NS, "RTC", true };
    struct sample setup = { 1850000002LL * NS, NS, "kernel", false };
    assert(choose(rtc, ps, absent, image).stamp == ps.stamp);
    assert(choose(absent, ps, setup, image).stamp == ps.stamp);
    assert(choose(absent, ps, absent, image).trusted);
    ps.trusted = false;
    assert(choose(rtc, ps, absent, image).stamp == rtc.stamp);
    assert(choose(absent, ps, setup, image).stamp == setup.stamp);
    assert(choose(absent, ps, absent, image).stamp == ps.stamp);
    assert(!choose(absent, ps, absent, image).trusted);
    rtc.stamp = 1;
    ps.stamp = 4102444800LL * NS;
    ps.trusted = true;
    assert(choose(rtc, ps, absent, image).stamp == image.stamp);
    assert(!choose(absent, absent, absent, image).trusted);
    puts("Clock policy PASS: source priority, invalid dates, leap years, 64-bit UTC");
    return 0;
}
