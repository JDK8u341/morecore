# SPDX-License-Identifier: Apache-2.0
"""MoreCore OS 1.0.0 catalogue. Hashes identify the frozen AC880 Pro payload."""
from hashlib import sha256
from pathlib import Path

VERSION = "1.0.0"
PLATFORM = "hp26yz2"
BOARD = "ac880-pro"
RUNTIME = "morecore-os-1_0_0-ac880-pro"
REPORT = "morecore-qualification-hp26yz2-1_0_0"
BUNDLE = "MoreCore-OS-1.0.0-AC880-Pro"
MEASUREMENTS = "hp26yz2-1.0.0"
MANIFEST = "9dd4010efbbf44b9290bc4dab265e4d3cc61e2d958fe0a43667f68b8737cff9e"
BIT = "605c23cc210a8246b54e1275f1c470e8f3bf782e7ea9103f47a83212c68cd8b9"
NATIVE = "native-14.3.0-rc1"
ARCHIVES = {
    RUNTIME+".zip": "083aa008c83bcf9bf6f999d224769a1c84b48ae057cc83c8c34b81f3bbf9f8dd",
    "src-"+RUNTIME+".zip": "ca19bf3b3f40434114d720b9f511751c6d9375af9c59fbafd39777a2e0b1e852",
    "morecore-native-cxx-14.3.0-pgo.tar.gz": "5867fc25429c12aa946d0a37ae197dd9acc484e8ef9494ab105614553d2fdd87",
    "morecore-native-cxx-14.3.0-tune.tar.gz": "0338aaafee8928b2fd16afe0a5e7cfdab252b62e3fe18a3ab8e3224ccbfa17ad",
    "src-morecore-native-14.3.0-pgo.tar.gz": "15389fcd5d90d34938034dfe130b3b237b9ef09c78cb8ff01190eb78c9b730a1",
    "src-morecore-native-14.3.0-tune.tar.gz": "445106eaa8098995f5f9e1f96705ef539fe163cb41be8173059538e8ae14c419",
}
NOTEBOOK = "MoreCore-OS-1.0.ipynb"
BOOK_SHA = "62adc66b71281bfb13f86d42183d6df71f5fca24d39f02e7a61e10d62ae8ec5a"
BOOT_FILES = {
    "images/Image-25": "69b3ba9e8c9a137e51df87bd2cad7c167b187a769de286a7138cca61d7a1d6f5",
    "images/Image": "0e816baf11724f85ce7dbfceaf8011c842f52c49d1d5a646b9529a366125ce92",
    "images/upstream/Image": "45c53bddd9966dd5e88d328c82cdc62822c56bee789b044335790df90e44e3fd",
    "images/initramfs.cpio.gz": "20423ca5e99d21fa05f55bf0da1855aa3b31d6d68b5d6880cb087d66cf05440d",
    "morecore.bit": BIT,
}
PROGRAMS = {
    "mcgemm": "4cb9ecbf1e47471eef69f7c3163fce13c19c6f05213bc19b3f15152c2ea271f2",
    "dhrystone": "54cabac05da1ab7414e9baefc338f46949176db5b7c94d1614741af219b25d99",
    "mcclock": "24cf67ada1a64fb6d60e88e69f2b587077882f9770dba0fd3405bfcf6ad3c140",
    "interactive": "61de7fedebb86670445492e0af1defa0fe5705ea49c5d1a40f204077c7fcf259",
    "knn": "877c1470a377d7654c246cb5ab7cea4e267b0146bed2d3e8f204b2f7436fac67",
    "clock-offset": "b442c0e3ac5533500f04b5fe94be69a57450dfad23efae74ec38b97382737fa8",
}
TOOLS = {
    "gcc": "cbc58eeb294a37e0c2bf736de6cfad1b382f20c02e3418fbc968ad8090d2c16a",
    "cc1": "a49e4e345e1d71a4898e33ccf927846e8e27d27e5a5226f99fcc6b73a3b8104e",
    "as": "208ca541164bf356969abe94a1c537f1a61401f2508668b0c2640e31dd6b9e66",
    "ld": "a7d6c41fd2478fe3740710bae843926781e7e34acb4fcda7c0912bb4dc25c766",
    "make": "88c3df66ee309fc6e1e48a8ab96a5a47a72473a30a9345311760c4764864f95a",
}


def digest(file):
    with Path(file).open("rb") as src:
        worker = sha256()
        for block in iter(lambda: src.read(1 << 20), b""):
            worker.update(block)
        return worker.hexdigest()
