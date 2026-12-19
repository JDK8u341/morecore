#!/bin/bash
# Build the PL-only SSH server. No passwords or host keys in the image.
set -euo pipefail
source "$(dirname "$0")/env.sh"
images=${MC_IMAGES:-$MC/images}
archive=dropbear-2026.95.tar.bz2
sha=931b8ed5e8f5493951af656bf0e52164e7cc49a073f8942fabb580472680ad36
mkdir -p "$images"
cd "$B"
if [[ ! -f $archive ]]; then
    if [[ -f ${MC_MIRROR:-$MC/sources}/$archive ]]; then
        cp "${MC_MIRROR:-$MC/sources}/$archive" "$archive"
    else
        curl --fail --location --retry 3 -o "$archive.part" "https://matt.ucc.asn.au/dropbear/releases/$archive"
        echo "$sha  $archive.part" | sha256sum -c -
        mv "$archive.part" "$archive"
    fi
fi
echo "$sha  $archive" | sha256sum -c -
# Do not link stale .o files from an earlier toolchain or localoptions.h.
work=$(mktemp -d "$B/dropbear-build.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
tar -xf "$archive" -C "$work" --strip-components=1
cd "$work"
cat >localoptions.h <<'EOF'
#define DROPBEAR_SVR_PASSWORD_AUTH 0
#define DROPBEAR_SVR_PAM_AUTH 0
#define DROPBEAR_SVR_PUBKEY_AUTH 1
#define DROPBEAR_SVR_LOCALTCPFWD 0
#define DROPBEAR_SVR_REMOTETCPFWD 0
#define DROPBEAR_SVR_AGENTFWD 0
#define DROPBEAR_SVR_LOCALSTREAMFWD 0
#define DROPBEAR_SVR_REMOTESTREAMFWD 0
#define DROPBEAR_SVR_X11FWD 0
#define DEFAULT_ROOT_PATH "/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin:/usr/local/sbin"
#define DEFAULT_PATH "/usr/bin:/bin:/usr/local/bin"
EOF
export CC="$B/bin/mc-gcc" AR=${CROSS_COMPILE}ar RANLIB=${CROSS_COMPILE}ranlib
export CFLAGS="-Os -fno-strict-aliasing -ffunction-sections -fdata-sections"
export LDFLAGS="-Wl,--gc-sections"
./configure --host=riscv32-linux-musl --enable-static --disable-zlib \
    --disable-syslog --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp \
    --disable-wtmpx --disable-loginfunc --disable-pututline --disable-pututxline
make -j"$J" PROGRAMS="dropbear dropbearkey scp" MULTI=1
"${CROSS_COMPILE}strip" -o "$images/dropbearmulti" dropbearmulti
cp LICENSE "$images/dropbear.LICENSE"
qemu-riscv32 "$images/dropbearmulti" dropbear -V
