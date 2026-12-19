TARGET = riscv32-linux-musl
BINUTILS_VER = 2.44
GCC_VER = 14.3.0
MUSL_VER = 1.2.5
GMP_VER = 6.3.0
MPC_VER = 1.3.1
MPFR_VER = 4.2.2
LINUX_VER =
LINUX_SRCDIR = $(MC_LINUX_SOURCE)
COMMON_CONFIG += --disable-nls --disable-shared --disable-werror
BINUTILS_CONFIG += --with-arch=rv32imafd_zicsr_zifencei --with-abi=ilp32d --disable-gdb --disable-sim --disable-gprofng --disable-gold --without-zstd --without-debuginfod
GCC_CONFIG += --with-arch=rv32imafd_zicsr_zifencei --with-abi=ilp32d --with-tune=rocket --disable-lto --enable-checking=release --disable-libcc1 --disable-libquadmath --disable-libitm --disable-libstdcxx-pch --enable-threads=posix --enable-libgomp --without-isl --without-zstd
MUSL_CONFIG += --disable-shared
ifeq ($(NATIVE),)
COMMON_CONFIG += CFLAGS="-O1 -g0" CXXFLAGS="-O1 -g0"
else
COMMON_CONFIG += CFLAGS="-O2 -g0" CXXFLAGS="-O2 -g0" LDFLAGS="-static -s"
endif
