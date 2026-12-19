#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Install the pinned RV32 development archive on the PL.
# Only use trusted local input. Never overwrite an existing installation.
set -eu
umask 077
test "$#" = 1 || { echo "usage: sh install-kit.sh ARCHIVE_OR_VERIFIED_DIRECTORY" >&2; exit 2; }
test "$(uname -m)" = riscv32 && test "$(id -u)" = 0 ||
    { echo "Run on PL Linux as root" >&2; exit 2; }
mountpoint -q /persist && mountpoint -q /root && test /root -ef /persist/root ||
    { echo "Check the persistent disk and /root bind mount" >&2; exit 2; }
input=$(realpath "$1")
name=$(basename "$input" .tar.gz)
case "$name" in
    morecore-native-cxx-14.3.0-pgo)
        archive=5867fc25429c12aa946d0a37ae197dd9acc484e8ef9494ab105614553d2fdd87
        manifest=b3e43b736c87c20a5d3f05da45ce485aa04f9cd9f9dbcfb0e61c6905c9442e33
        ;;
    morecore-native-cxx-14.3.0-tune)
        archive=0338aaafee8928b2fd16afe0a5e7cfdab252b62e3fe18a3ab8e3224ccbfa17ad
        manifest=b9c1ea18f150e1412b1a816db9a2d98a56f427c70180841f26449c6d60a5906f
        ;;
    *) echo "Unsupported kit name" >&2; exit 2 ;;
esac
target=/persist/$name
test ! -e "$target" && test ! -L "$target" ||
    { echo "Already exists: $target" >&2; exit 1; }
test "$(df -k /persist | awk 'END {print $4}')" -ge 229376 ||
    { echo "Need 224 MiB free on /persist" >&2; exit 1; }
if test -f "$input"; then
    test "$(sha256sum <"$input" | cut -d' ' -f1)" = "$archive"
else
    test -d "$input" && test "$(basename "$input")" = "$name"
    test "$(sha256sum <"$input/SHA256SUMS" | cut -d' ' -f1)" = "$manifest"
fi
stage=$(mktemp -d /persist/.mc-kit.XXXXXXXX)
echo "Staging $name in $stage"
if test -d "$input"; then
    cp -a "$input" "$stage/"
else
    tar xzf "$input" -C "$stage"
fi
(
    cd "$stage/$name"
    test "$(sha256sum < SHA256SUMS | cut -d' ' -f1)" = "$manifest"
    sha256sum -c SHA256SUMS > ../verified
    test "$(find . -type f | wc -l)" -eq "$((1+$(wc -l < SHA256SUMS)))"
    test "$(find . -type l | wc -l)" -eq 8
    test "$(readlink bin/cc)" = gcc && test "$(readlink bin/c++)" = g++ || exit 1
    for x in cc gcc c++ g++; do test "$(readlink "cache-bin/$x")" = ../bin/ccache; done
    for x in include lib; do test "$(readlink "usr/$x")" = "../$x"; done
    test "$(bin/gcc -dumpmachine)" = riscv32-linux-musl
    test "$(bin/g++ -dumpfullversion)" = 14.3.0
    test -x bin/mc-make
    echo "Verified $(wc -l < ../verified) files and 8 symbolic links"
)
rm "$stage/verified"
sync
mv -nT "$stage/$name" "$target"
test ! -e "$stage/$name"
rmdir "$stage"
sync
echo "Installed $target"
echo "export PATH=$target/bin:\$PATH"
