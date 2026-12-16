#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify the native PL DDR port and all electrical settings after ip.tcl."""
from pathlib import Path
import argparse
import hashlib
import re
import xml.etree.ElementTree as ET


def require(ok, problem):
    if not ok:
        raise ValueError(problem)


def signature(root):
    return [(el.tag,el.attrib,(el.text or "").strip()) for el in root.iter()]


def profile(source,generated):
    checked = hashlib.sha256(source.read_bytes()).hexdigest()
    require(checked=="fd68c9cfad798380382b7089175c596811cb9d30e2dbb0f10b13fea8d8977703",
            "Unexpected AC880 source profile")
    ref=ET.parse(source).getroot()
    controller=ref.find(".//Controller")
    controller.find("PortInterface").text="NATIVE"
    controller.find("BankMachineCnt").text="4"
    controller.remove(controller.find("AXIParameters"))
    found=ET.parse(generated).getroot()
    require(signature(ref)==signature(found),"Generated MIG settings differ from the selected profile")
    return len(signature(ref))


def ports(stub,top):
    match=re.findall(r"^\s*(input|output|inout)\s*(?:\[(\d+):0\])?\s*(\w+)",stub,re.M)
    actual={k:(direction,1+int(msb or 0)) for direction,msb,k in match}
    block=top.split("mig_7series_0 dram(",1)[1].split(");",1)[0]
    used={a:b.strip() for a,b in re.findall(r"\.(\w+)\(([^)]+)\)",block)}
    missing={k for k in actual if actual[k][0]!="output"}-used.keys()
    require(not missing,f"Unconnected MIG inputs {sorted(missing)}")
    require(not (used.keys()-actual.keys()),f"Unknown MIG ports {sorted(used.keys()-actual.keys())}")
    for k,w in dict(ddr3_dq=16,ddr3_dqs_p=2,ddr3_dqs_n=2,ddr3_ba=3,ddr3_addr=14,
                    ddr3_dm=2,app_wdf_data=128,app_wdf_mask=16,app_rd_data=128,
                    app_cmd=3,app_en=1,app_rdy=1,app_wdf_rdy=1,app_wdf_wren=1,
                    app_wdf_end=1,app_rd_data_valid=1,app_rd_data_end=1).items():
        require(k in used and actual[k][1]==w,f"MIG port width mismatch at {k}")
    address_width=actual["app_addr"][1]
    expected={27:"app_addr",28:"{1'b0,app_addr}"}
    require(address_width in expected and used["app_addr"].replace(' ','')==expected[address_width],
            f"Wrong MIG address mapping for a {address_width}-bit port")
    for k,v in dict(sys_rst="locked",sys_clk_i="ref_clk",app_wdf_end="app_wdf_wren",
                    app_wdf_mask="16'b0",app_sr_req="1'b0",app_zq_req="1'b0",app_ref_req="1'b0").items():
        require(used.get(k)==v,f"Unexpected connection at {k}")
    return len(used),address_width


def settings(rtl):
    params=dict(re.findall(r'^\s*parameter\s+(\w+)\s*=\s*"?([.\w]+)',rtl,re.M))
    check=dict(BANK_WIDTH='3',ROW_WIDTH='14',COL_WIDTH='10',RANKS='1',
               DQ_WIDTH='16',DQS_WIDTH='2',DATA_WIDTH='16',tCK='2500',
               ECC='OFF',nCK_PER_CLK='4',nBANK_MACHS='4',MEM_ADDR_ORDER='BANK_ROW_COLUMN',
               ORDERING='STRICT',BURST_MODE='8',BURST_TYPE='SEQ',RST_ACT_LOW='1')
    for k,v in check.items():
        require(params.get(k)==v,f"Generated parameter {k} is {params.get(k)}, expected {v}")
    return len(check)


def main():
    root=Path(__file__).resolve().parents[1]
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ip",type=Path,
        default=root/"build/vivado_n/mc/mc.gen/sources_1/ip/mig_7series_0")
    parser.add_argument("--board",type=Path,default=root/"board")
    args=parser.parse_args()
    ip=args.ip/"mig_7series_0"
    size=profile(args.board/"mig_b.prj",ip/"mig.prj")
    n=settings((ip/"user_design/rtl/mig_7series_0_mig.v").read_text())
    count,width=ports((args.ip/"mig_7series_0_stub.v").read_text(),(args.board/"top.sv").read_text())
    print(f"AC880 PL DDR3 PASS {size} XML elements, {n} RTL parameters, {count} port connections")
    print(f"Native address bus {width} bits, 27 word-address bits, 256 MiB, 128-bit UI")


if __name__=="__main__":
    main()
