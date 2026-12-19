# SPDX-License-Identifier: GPL-2.0
ifneq ($(KERNELRELEASE),)
obj-m += mcps.o
ccflags-y += -I$(src)/../../sw
else
KDIR ?= /lib/modules/$(shell uname -r)/build
CFLAGS ?= -O3 -Wall -Wextra -Werror -std=gnu11 -D_FILE_OFFSET_BITS=64
CPPFLAGS += -I../../sw
# Zynq-7000 hard-float PS. Leave host tests and other architectures alone.
ifneq (,$(filter arm%-gnueabihf,$(shell $(CC) -dumpmachine)))
CFLAGS += -mcpu=cortex-a9 -mfpu=neon -ftree-vectorize
endif
.PHONY: all module clean
all: module mcservice mcwindow mccompute mcverify mcmatrix mcmatrix-rv32m mcio
mcio: ../../sw/mcio.c
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@
module:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules
mcservice: mcservice.c mcgro.h ../../sw/mc_platform.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -pthread $< -o $@
mcwindow: mcwindow.c ../../sw/mc_platform.h
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@
libmorecore.o: libmorecore.c morecore.h ../../sw/mc_platform.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -c $< -o $@
libmorecore.a: libmorecore.o
	$(AR) rcs $@ $<
mccompute mcverify mcmatrix: %: %.c libmorecore.a morecore.h
	$(CC) $(CPPFLAGS) $(CFLAGS) $< libmorecore.a -o $@
# Controlled A/B measurement on the same bitstream, buffers and ABI.
mcmatrix-rv32m: mcmatrix.c libmorecore.c morecore.h ../../sw/mc_platform.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -DMC_DISABLE_DOT16 mcmatrix.c libmorecore.c -o $@
clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
	$(RM) mcservice mcwindow mccompute mcverify mcmatrix mcmatrix-rv32m mcio libmorecore.o libmorecore.a
endif
