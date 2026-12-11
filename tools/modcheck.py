#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Offline 'modinfo'-style ABI check of 32-bit ARM kernel modules (.ko).

For each module: print vermagic/depends, compare vermagic with a reference
(stock Debian) module, and check every __versions entry (CRC + symbol)
against Module.symvers of the target kernel. Also cross-checks CRCs of
symbols that the reference module imports too. Exit 1 on any mismatch.

Usage: modcheck.py --symvers Module.symvers --ref stock.ko mod.ko [mod.ko ...]
Treats all inputs as data (no execution); run with python3 -I.
"""
import argparse
import struct
import sys


def sections(data):
    if data[:4] != b"\x7fELF" or data[4] != 1 or data[5] != 1:
        raise ValueError("not an ELF32 little-endian file")
    e_shoff, = struct.unpack_from("<I", data, 0x20)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 0x2E)
    shdrs = []
    for i in range(e_shnum):
        shdrs.append(struct.unpack_from("<IIIIIIIIII", data, e_shoff + i * e_shentsize))
    stroff = shdrs[e_shstrndx][4]
    out = {}
    for sh in shdrs:
        nm = data[stroff + sh[0]:data.index(b"\0", stroff + sh[0])].decode()
        out[nm] = (sh, data[sh[4]:sh[4] + sh[5]] if sh[1] != 8 else b"")
    return out


def modinfo(secs):
    raw = secs.get(".modinfo", (None, b""))[1]
    info = {}
    for ent in raw.split(b"\0"):
        if b"=" in ent:
            k, v = ent.decode(errors="replace").split("=", 1)
            info.setdefault(k, []).append(v)
    return info


def versions(secs):
    raw = secs.get("__versions", (None, b""))[1]
    out = {}
    for off in range(0, len(raw), 64):  # struct modversion_info on 32-bit
        crc, = struct.unpack_from("<I", raw, off)
        name = raw[off + 4:off + 64].split(b"\0", 1)[0].decode()
        out[name] = crc
    return out


def undefined_symbols(secs):
    symtab = secs.get(".symtab")
    strtab = secs.get(".strtab")
    if not symtab or not strtab:
        return set()
    raw, strs = symtab[1], strtab[1]
    und = set()
    for off in range(0, len(raw), 16):
        st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", raw, off)
        if st_shndx == 0 and st_name and (st_info >> 4) in (1, 2):  # GLOBAL/WEAK, UND
            und.add(strs[st_name:strs.index(b"\0", st_name)].decode())
    return und


def load(path):
    with open(path, "rb") as f:
        return sections(f.read())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--symvers", required=True)
    ap.add_argument("--ref", required=True, help="stock module from the kernel image package")
    ap.add_argument("modules", nargs="+")
    a = ap.parse_args()

    symvers = {}
    with open(a.symvers) as f:
        for line in f:
            p = line.rstrip("\n").split("\t")
            if len(p) >= 3:
                symvers[p[1]] = (int(p[0], 16), p[2])

    ref = load(a.ref)
    ref_magic = modinfo(ref).get("vermagic", ["?"])[0]
    ref_vers = versions(ref)
    print(f"reference {a.ref.split('/')[-1]}: vermagic='{ref_magic}', {len(ref_vers)} versioned imports")

    bad = 0
    for path in a.modules:
        secs = load(path)
        info = modinfo(secs)
        vers = versions(secs)
        magic = info.get("vermagic", ["<none>"])[0]
        print(f"\n== {path}")
        for k in ("name", "vermagic", "depends", "license", "retpoline", "intree"):
            if k in info:
                print(f"  {k:9s} {info[k][0]}")
        ok_magic = magic == ref_magic
        print(f"  vermagic {'MATCHES' if ok_magic else 'DIFFERS FROM'} reference")
        bad += not ok_magic
        mism, missing, cross = [], [], 0
        for sym, crc in sorted(vers.items()):
            sv = symvers.get(sym)
            if sv is None:
                missing.append(sym)
            elif sv[0] != crc:
                mism.append(f"{sym} module={crc:#010x} symvers={sv[0]:#010x}")
            if sym in ref_vers:
                cross += 1
                if ref_vers[sym] != crc:
                    mism.append(f"{sym} module={crc:#010x} stock-module={ref_vers[sym]:#010x}")
        und = undefined_symbols(secs)
        unversioned = sorted(s for s in und if s not in vers and s not in ("__this_module",))
        not_exported = sorted(s for s in und if s not in symvers and s != "__this_module")
        print(f"  __versions: {len(vers)} entries, {len(vers) - len(missing) - sum(1 for m in mism if 'symvers=' in m)} match Module.symvers,"
              f" {cross} also cross-checked against the stock module")
        for m in mism:
            print(f"  CRC MISMATCH {m}")
        for m in missing:
            print(f"  NOT IN Module.symvers: {m}")
        if unversioned:
            print(f"  undefined but unversioned: {', '.join(unversioned)}")
        if not_exported:
            print(f"  undefined and not exported by the kernel: {', '.join(not_exported)}")
        sig = b"~Module signature appended~\n"
        with open(path, "rb") as f:
            signed = f.read().endswith(sig)
        print(f"  signature: {'present' if signed else 'none (loads with taint, MODULE_SIG_FORCE is off)'}")
        bad += len(mism) + len(missing) + len(not_exported) + len(unversioned)
    print(f"\nRESULT: {'OK' if not bad else f'{bad} problem(s)'}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
