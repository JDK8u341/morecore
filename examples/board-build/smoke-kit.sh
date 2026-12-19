#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Smoke test of a relocatable MoreCore development kit.
set -eu
kit=$(CDPATH= cd -- "${1:?kit}" && pwd)
where=${2:?fresh directory}
mkdir -m 700 "$where"
cd "$where"
export LC_ALL=C MC_CACHE=1 MC_CACHE_DIR="$PWD/cache" MC_JOBS=2 TMPDIR="$PWD"
set -- greet
if test -x "$kit/bin/g++"; then set -- greet cpp; fi
cat > greet.c <<'EOF'
#include <stdio.h>
#include <stdint.h>
#include <pthread.h>
#include <stdlib.h>
static void *task(void *p) {
    *(int *)p = 6 * 7;
    return NULL;
}
int main(void) {
    int answer=0;
    pthread_t tid;
    if (pthread_create(&tid, NULL, task, &answer) || pthread_join(tid, NULL)) return 1;
    printf("C %d\n", answer);
    return answer != 42;
}
EOF
cat > cpp.cpp <<'EOF'
#include <algorithm>
#include <iostream>
#include <vector>
int main() {
    std::vector<int> v{19,23,1};
    std::sort(v.begin(),v.end());
    std::cout << "C++ " << v[1]+v[2] << '\n';
    return v[1]+v[2] != 42;
}
EOF
cat > Makefile <<'EOF'
all: greet cpp
greet: greet.o
	$(CC) -static -pthread $< -o $@
cpp: cpp.o
	$(CXX) -static $< -o $@
clean:
	rm -f greet cpp greet.o cpp.o
EOF
for n in 1 2;do
    "$kit"/bin/mc-make -s clean
    "$kit"/bin/mc-make CFLAGS=-O2 CXXFLAGS=-O2 "$@"
    sha256sum "$@" >"checks$n"
    CCACHE_DIR="$MC_CACHE_DIR" "$kit/bin/ccache" -s
done
cmp checks1 checks2
sha256sum "$@"
for f in "$@";do
    "$kit/bin/readelf" -h "$f" | grep '0x4, double-float ABI'
    if "$kit/bin/readelf" -l "$f"|grep -q interpreter; then exit 1;fi
done
if test "$(uname -m)" = riscv32;then
    ./greet
    if test -x ./cpp; then ./cpp; fi
fi
