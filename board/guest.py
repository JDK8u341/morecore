#!/usr/bin/env python3
"""Send one non-interactive shell command to a running MoreCore Linux.

Run on ARM with an idle PL shell. This intentionally uses the same
console as mcctl, so detach any interactive session with Ctrl-] first.
"""
from pathlib import Path
import argparse
import os
import re
import secrets
import shlex
import subprocess
import sys

def _exchange(args, request, stream):
    if stream is None:
        p = subprocess.run(args, input=request, stdout=subprocess.PIPE)
        return p.returncode, p.stdout
    ready, payload = stream
    # Keep the same console lock across both phases. Send nothing from
    # the file until the guest has disabled echo and signaled readiness.
    chunks = bytearray()
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          bufsize=0) as p:
        p.stdin.write(request)  # one small command, shorter than PIPE_BUF
        while ready not in chunks:
            part = os.read(p.stdout.fileno(), 8192)
            if not part:
                return p.wait(), bytes(chunks)
            chunks.extend(part)
        tail, _ = p.communicate(payload)
        return p.returncode, bytes(chunks) + tail


def execute(command, timeout=120, *, _stream=None):
    if not (1 <= timeout <= 86400):
        raise ValueError("timeout must be between 1 and 86400 seconds")
    if any(ord(c)<32 or ord(c)==127 for c in command):
        raise ValueError("Use one printable command line")
    token = secrets.token_hex(8)
    # Split each sentinel into shell words so input echo cannot match it.
    start,end = "MCBEGIN"+token,"MCEND"+token
    request = ("printf '\\nMCBEGIN%s\\n' "+token+
               "; sh -c "+shlex.quote(command)+
               "; printf '\\nMCSTATUS%s=%d\\nMCEND%s\\n' "+token+' "$?" '+token+"\n")
    if len(request.encode())>920:
        raise ValueError("Command is too long for an interactive console")
    prefix=[] if os.geteuid()==0 else ["sudo","-n"]
    tool=Path(__file__).resolve().with_name("mcctl")
    status, output = _exchange(prefix+[str(tool),"console",str(timeout),end,start],
                               request.encode(), _stream)
    text=output.decode("utf-8",errors="replace").replace("\r","")
    match=re.search(start+r"\n(.*?)\nMCSTATUS"+token+r"=(\d+)\n"+end,text,re.S)
    if status == 125:
        raise RuntimeError("The PL console lost part of the reply. The command may have completed. "
                           "Check its effects before retrying.")
    if status or not match:
        raise RuntimeError("No complete reply. Check the MoreCore console and ARM permissions. "
                           "A timeout leaves the guest command running.\n"+text[-600:])
    return int(match[2]),match[1]

if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command")
    parser.add_argument("-t","--timeout",type=int,default=120)
    args=parser.parse_args()
    try:
        code,output=execute(args.command,args.timeout)
    except (OSError,RuntimeError,ValueError) as e:
        print(e,file=sys.stderr); sys.exit(125)
    sys.stdout.write(output)
    sys.exit(code)
