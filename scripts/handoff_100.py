#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check upgrade, rollback, restored identity, fresh installation and the final handoff."""
import argparse
from pathlib import Path
import re
from release_100 import BIT, MANIFEST, VERSION, BOOK_SHA, TOOLS, PROGRAMS, BOOT_FILES, digest
from pl_stress_results import BOOT, SHA, controller, group, read
from score import check

RC_MANIFEST = "d581341046893e8f436088e6a85e715bb89340e5028fa167f7f5e045157ef031"
RC_ROOT = "f2712dc84df616ca43148a20a91385d0bb3e6262a92039d6361c63f61f77e4ce"
FP = "FP PASS ilp32d"
M = "RV32M PASS 26 CPUs"
OFF = ("MoreCore storage offline", "reboot: Power down")
DISK = ("MEMORY_RETURNED", "Pass 5: Checking group summary information","DISK_CHECKED")
CLOCK = ("Clock source PS\n","PS disk mounted on /persist.", "MoreCore Linux ready")


def ordered(text, *tokens):
    start = 0
    for token in tokens:
        pos = text.find(token,start)
        check(pos>=0, f"missing or misplaced record {token}")
        start = pos+len(token)


def identity(text):
    return re.findall(rf"^{BOOT}$", text, re.M)


def check_transitions(logs, runtime):
    check(digest(runtime/"SHA256SUMS")==MANIFEST and digest(runtime/"morecore.bit")==BIT
          and digest(runtime/"images/initramfs.cpio.gz")==BOOT_FILES["images/initramfs.cpio.gz"],
          "wrong handoff package")
    original = read(logs/"rollback-source.log")
    match = re.match(rf"^({SHA})  (/persist/\.mc-rollback\.[a-zA-Z0-9]+)\n"
                     rf"({SHA})  /run/ssh/host.pub\n({BOOT})\nVERSION_ID=0\.2\.0-rc2\n", original)
    check(match, "rollback seed")
    _,path,key,boot = match.groups()
    marker=path+": OK"
    ssh="/run/ssh/host.pub: OK"
    status=controller(read(logs/"short/status-a.log"),runtime)
    check(len(status)==1 and status[0][1]==key, "original host key did not survive")
    incoming=read(logs/"host.log")
    check(all(f"{h}  SHA256SUMS" in incoming for h in (RC_MANIFEST,MANIFEST)) and
          all(f"{h}  images/initramfs.cpio.gz" in incoming for h in
              (RC_ROOT, BOOT_FILES["images/initramfs.cpio.gz"])) and
          BIT+"  morecore.bit" in incoming and "HOST100_PASS" in incoming,"release preflight")
    upgrade=read(logs/"upgrade.log")
    starts=identity(upgrade)
    check(len(starts)==len(set(starts))==4 and starts[0]==boot and starts[-1]==status[0][0],
          "upgrade boot identities")
    ordered(upgrade,boot,marker,ssh,"IDLE_NO_SSH","STOPPING",*OFF,*DISK,
            "Linux morecore 6.6.76 #1",M,"VERSION_ID="+VERSION, FP, "PTE PASS 26 CPUs",
            "PL GEMM scalar reference PASS",starts[1],"LOCAL_PASS_upstream",*OFF,
            "Linux morecore 6.6.76-morecore #1",M,"VERSION_ID="+VERSION,FP,"PTE PASS 26 CPUs",
            "PL GEMM scalar reference PASS", starts[2],"LOCAL_PASS_morecore",*OFF,*CLOCK,
            marker,ssh,starts[-1],"VERSION_ID="+VERSION,M,FP,"UPGRADE_OK")
    current = starts[-1]
    seen = set(starts)
    ssh_upgrade = read(logs/"ssh-upgrade.log")
    ordered(ssh_upgrade,marker,ssh,current,PROGRAMS["mcclock"],PROGRAMS["mcgemm"],
            PROGRAMS["dhrystone"],"VERSION_ID="+VERSION)
    for i in range(1,5):
        row=read(logs/"short"/f"group{i}.log")
        ident,boots,public,initial,_=group(row,runtime)
        check(ident==str(i) and initial==current and public==key and not boots & seen,
              "interrupted or repeated restart sequence")
        current=controller(row,runtime)[-1][0]
        seen.update(boots)
    net=controller(read(logs/"short/private.log"),runtime)
    check(len(seen)==24 and all(g[:2]==(current,key) for g in net), "wrong network guest")
    rollback = read(logs/"rollback.log")
    previous = identity(rollback)
    check(len(previous)==2 and previous[0]==current and previous[1] not in seen,
          "unexpected old release boot")
    ordered(rollback,previous[0],marker,ssh,"IDLE_NO_SSH","STOPPING",*OFF,*DISK,
            BIT+"  morecore.bit",RC_ROOT+"  images/initramfs.cpio.gz",RC_MANIFEST+"  SHA256SUMS",*CLOCK,
            marker,ssh,previous[1],"VERSION_ID=0.2.0-rc2",M,FP,"ROLLBACK_OLD_OK")
    seen.add(previous[1])
    peer=read(logs/"old-ssh.log")
    check(all(s in peer for s in (previous[1],marker,ssh,"VERSION_ID=0.2.0-rc2",M,FP,"SSH_CHECK_PASS")),
          "old version SSH")
    clean = read(logs/"fresh.log")
    isolated = identity(clean)
    check(len(isolated)==2 and isolated[0]==previous[1] and isolated[1] not in seen,
          "unexpected first-install boot")
    ordered(clean,previous[1],marker,ssh,"IDLE_NO_SSH","STOPPING",*OFF,*DISK,
            "ISOLATED_DISK","Created /var/lib/morecore/pl-data.ext4 (64 MiB)",
            "SETUP_CLEAN_DISK_PASS","SERVICE_MOUNT_PASS",*CLOCK,"ISOLATED_SERVICE_PASS",
            "VERSION_ID="+VERSION,M,FP,isolated[1],"CLEAN_SSH_PASS",*OFF,
            "Preserving /var/lib/morecore/pl-data.ext4 (67108864 bytes)",
            "REPEAT_SETUP_PRESERVED","ORIGINAL_DISK_KEY_MAC_UNCHANGED","FIRST_INSTALL_PASS")
    persistent=re.findall(rf"^({SHA})  clean-sample$", clean, re.M)
    check(len(persistent)==2 and len(set(persistent))==1, "new disk SSH data mismatch")
    seen.add(isolated[1])
    restored=read(logs/"restore.log")
    restored_ids=identity(restored)
    check(len(restored_ids)==1 and restored_ids[0] not in seen,
          "restored boot ID")
    end = restored_ids[0]
    ordered(restored,BIT+"  morecore.bit",BOOT_FILES["images/initramfs.cpio.gz"]+"  images/initramfs.cpio.gz",
            MANIFEST+"  SHA256SUMS","Pass 5:",*CLOCK,
            marker,ssh,end,"VERSION_ID="+VERSION,M,FP,"RESTORED_OK")
    final=controller(read(logs/"status-restored.log"),runtime)
    check(len(final)==1 and final[0][:2]==(end,key),"final identity or SSH public key")
    for filename in ("restored-local.log","restored-short.log"):
        text=read(logs/filename)
        check(all(s in text for s in (end,marker,ssh,"VERSION_ID="+VERSION,M,FP,
              "SSH_CHECK_PASS","Source     PS","PS normal=512 MiB HP0=64 MiB free=64512 KiB")),
              "name resolution, SSH or full configuration")
    live=read(logs/"handoff.log")
    check(all(s in live for s in ("MoreCore OS 1.0.0","26 x RV32IMAFD","256 MiB PL + 512 MiB PS",
              "63 MiB free / 64 MiB HP0","rootfs","/persist", "Source     PS",
              PROGRAMS["mcclock"],PROGRAMS["dhrystone"],PROGRAMS["mcgemm"],
              "riscv32-linux-musl","14.3.0", "HANDOFF_OK", end, TOOLS["gcc"])), "handoff state")
    notebook = read(logs/"notebook.log")
    ordered(notebook,BOOK_SHA,"MoreCore OS 1.0.0",M,"PL GEMM scalar reference PASS",
            "矩阵阶数 416","NOTEBOOK_EXAMPLES_PASS","NOTEBOOK_PASS")
    offset=read(logs/"offset.log")
    ordered(offset,PROGRAMS["clock-offset"],end,"Source     PS","sample=1 ",
            "sample=31 ","best_span_ns=","OFFSET_OK")
    ordered(read(logs/"activate.log"),"activate.sh: OK","riscv32-linux-musl",
            "14.3.0","GNU Make","ACTIVATE_OK")
    ordered(read(logs/"login.log"),"morecore-native-cxx-14.3.0-pgo/bin/gcc","14.3.0","LOGIN_PASS")
    ordered(read(logs/"final-gcc.log"),"PL_C_42","double-float ABI","GCC_LIVE_PASS")
    smoke=read(logs/"final-kit.log")
    ordered(smoke,end,"g++ -O2","cache miss","g++ -O2","cache hit (direct)",
            "1cfbe38ea4f890e0de8de2106e74b0eb3b2d607d441f42a0333a9d9df70f0e14  greet",
            "a12dafd60ac4b1988fc205aab8cc63c8aa49dbadfc492c7ceb20fac7cfb54d18  cpp",
            "double-float ABI","double-float ABI","C 42","C++ 42","greet: OK","cpp: OK","KIT_100_PASS")
    check(re.findall(r"^cache hit \(direct\) +(\d+)$", smoke, re.M)==["0","2"],
          "fresh compiler cache, second build reuse")
    print("PASS rc2 -> 1.0.0 -> rc2 -> isolated fresh installation -> 1.0.0, data, PS clock, SSH, Notebook")


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("logs",type=Path)
    cli.add_argument("runtime",type=Path)
    args=cli.parse_args()
    check_transitions(args.logs,args.runtime)
