"""Finds the native row's patch sites in a new Netflix build.

    python -I tools/find_sites.py <reference.ipa> <new.ipa>

<reference.ipa> is the stock IPA that tools/gen_offsets.py currently describes (its
LC_UUID must match). For each site, the code around it in the reference build is
searched for in the new build, with branch targets, page addresses and load/add
immediates masked. A site counts as found only when its code matches in exactly one
place. Prints the values to put into gen_offsets.py; changes nothing.

How 26.9.0 was found from 26.7.0 (2026-12-14): STORE, PICK_STORE, PICK_PLAYGRAPH and
PG_GETTER matched once each; PLAYGRAPH is the second `bl PG_GETTER` before
PICK_PLAYGRAPH; each PICK target is its site + 4; CAVE stayed free; SLOTS moved to
the end of the new __DATA minus 0x100."""
import pathlib
import re
import struct
import sys
import zipfile

EXE = "Payload/Argo.app/Argo"
GEN = pathlib.Path(__file__).resolve().parent / "gen_offsets.py"


def current():
    text = GEN.read_text()
    get = lambda k: re.search(rf"^{k} = (\S+)", text, re.M).group(1)
    return {k: int(get(k), 16) for k in ("CAVE", "SLOTS", "SITE_STORE", "SITE_PLAYGRAPH", "SITE_PICK_STORE",
                                          "SITE_PICK_PLAYGRAPH", "PG_GETTER")}, get("UUID").strip('"')


def macho(d):
    ncmds, sizeofcmds = struct.unpack_from("<2I", d, 16)
    pos, info = 32, {"first": len(d), "end": 32 + sizeofcmds}
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", d, pos)
        if cmd == 0x1B:
            info["uuid"] = d[pos + 8:pos + 24].hex()
        if cmd == 0x2C and struct.unpack_from("<I", d, pos + 16)[0]:
            raise SystemExit("executable is encrypted")
        if cmd == 0x19:
            name = d[pos + 8:pos + 24].rstrip(b"\0")
            info[name] = struct.unpack_from("<4Q", d, pos + 24)
            for s in range(struct.unpack_from("<I", d, pos + 64)[0]):
                at = pos + 72 + 80 * s
                addr, ssize = struct.unpack_from("<2Q", d, at + 32)
                off = struct.unpack_from("<I", d, at + 48)[0]
                if off:
                    info["first"] = min(info["first"], off)
                if name == b"__DATA":
                    info["data_used_end"] = max(info.get("data_used_end", 0), addr + ssize)
        pos += size
    return info


def norm(w):
    if (w >> 26) in (0x05, 0x25):
        return w & 0xFC000000                      # b, bl
    if (w & 0x9F000000) == 0x90000000:
        return w & 0x9F00001F                      # adrp
    if (w & 0xFF000010) == 0x54000000:
        return w & 0xFF00001F                      # b.cond
    if (w & 0x7E000000) == 0x34000000:
        return w & 0xFF00001F                      # cbz, cbnz
    if (w & 0xFFC00000) in (0x91000000, 0xF9400000):
        return w & 0xFFC003FF                      # add imm, ldr x imm
    return w


def find(old, new_words, rva):
    for half in (24, 16, 10, 6):
        sig = [norm(w) for w in struct.unpack_from(f"<{2 * half}I", old, rva - 4 * half)]
        hits = [4 * (i + half) for i in range(len(new_words) - len(sig))
                if new_words[i] == sig[0] and new_words[i:i + len(sig)] == sig]
        if hits:
            return hits, half
    return [], 0


def bl_to(d, start, stop, target):
    out = []
    for pc in range(start, stop, 4):
        w = struct.unpack_from("<I", d, pc)[0]
        if w >> 26 == 0x25:
            off = w & 0x3FFFFFF
            off -= (1 << 26) if off & (1 << 25) else 0
            if pc + 4 * off == target:
                out.append(pc)
    return out


def main(ref_ipa, new_ipa):
    ref, uuid = current()
    old = zipfile.ZipFile(ref_ipa).read(EXE)
    new = zipfile.ZipFile(new_ipa).read(EXE)
    oi, ni = macho(old), macho(new)
    if oi["uuid"] != uuid:
        raise SystemExit(f"{ref_ipa} is not the build gen_offsets.py describes ({oi['uuid']} != {uuid})")
    text_end = ni[b"__TEXT"][3]
    new_words = [norm(w) for w in struct.unpack_from(f"<{text_end // 4}I", new, 0)]
    found, ok = {}, True
    for key in ("SITE_STORE", "SITE_PICK_STORE", "SITE_PICK_PLAYGRAPH", "PG_GETTER"):
        hits, half = find(old, new_words, ref[key])
        same = hits and struct.unpack_from("<I", old, ref[key]) == struct.unpack_from("<I", new, hits[0])
        print(f"{key}: {[hex(h) for h in hits]} (window +/-{half} words, same word: {bool(same)})")
        if len(hits) != 1 or not same:
            ok = False
        else:
            found[key] = hits[0]
    if ok:
        gap = ref["SITE_PICK_PLAYGRAPH"] - ref["SITE_PLAYGRAPH"]
        old_bls = bl_to(old, ref["SITE_PICK_PLAYGRAPH"] - 0x2000, ref["SITE_PICK_PLAYGRAPH"], ref["PG_GETTER"])
        new_bls = bl_to(new, found["SITE_PICK_PLAYGRAPH"] - 0x2000, found["SITE_PICK_PLAYGRAPH"], found["PG_GETTER"])
        print(f"bl PG_GETTER before PICK_PLAYGRAPH: reference {[hex(x) for x in old_bls]}, new {[hex(x) for x in new_bls]}")
        index = old_bls.index(ref["SITE_PLAYGRAPH"]) if ref["SITE_PLAYGRAPH"] in old_bls else -1
        if index < 0 or len(old_bls) != len(new_bls):
            print("SITE_PLAYGRAPH: could not be matched; find it by hand")
            ok = False
        else:
            found["SITE_PLAYGRAPH"] = new_bls[index]
            print(f"SITE_PLAYGRAPH: {hex(found['SITE_PLAYGRAPH'])} (reference gap 0x{gap:X}, "
                  f"new gap 0x{found['SITE_PICK_PLAYGRAPH'] - found['SITE_PLAYGRAPH']:X})")
    for key in ("SITE_PICK_STORE", "SITE_PICK_PLAYGRAPH"):
        if key in found:
            first = struct.unpack_from("<I", new, found[key] + 4)[0]
            print(f"{key} target {hex(found[key] + 4)} first word {first:08X} (expected D100C3FF)")
            ok &= first == 0xD100C3FF
    base = ni[b"__TEXT"][0]
    data_vm, data_vsize = ni[b"__DATA"][:2]
    slots = data_vm + data_vsize - 0x100 - base
    print(f"SLOTS: 0x{slots:X} (last __DATA section ends 0x{ni['data_used_end'] - base:X})")
    ok &= ni["data_used_end"] - base <= slots
    cave_free = ni["end"] + 0x60 <= ref["CAVE"] and ref["CAVE"] + 0x100 <= ni["first"] and not any(new[ref["CAVE"]:ref["CAVE"] + 0x100])
    print(f"CAVE 0x{ref['CAVE']:X} still free: {cave_free} (load commands end 0x{ni['end']:X}, first section 0x{ni['first']:X})")
    ok &= cave_free
    print()
    if not ok:
        raise SystemExit("not every site was found once; do not build from these values")
    print("Put these into tools/gen_offsets.py, then run it:")
    print(f'UUID = "{ni["uuid"]}"')
    print(f"SLOTS = 0x{slots:X}")
    for key in ("SITE_STORE", "SITE_PLAYGRAPH", "SITE_PICK_STORE", "SITE_PICK_PLAYGRAPH", "PG_GETTER"):
        print(f"{key} = 0x{found[key]:X}")
    print(f"PICK_STORE_TARGET = 0x{found['SITE_PICK_STORE'] + 4:X}")
    print(f"PICK_PLAYGRAPH_TARGET = 0x{found['SITE_PICK_PLAYGRAPH'] + 4:X}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    main(*sys.argv[1:])
