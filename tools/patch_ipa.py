"""Builds a new IPA: the stock Netflix IPA + the native-row patch + NXSubs.dylib.

    python tools/patch_ipa.py <stock.ipa> <NXSubs.dylib> <new.ipa> [--share-documents]

Keep Netflix's Info.plist unchanged unless file sharing was requested.
Refuses to overwrite anything. Sign without injecting NXSubs.dylib again."""
import pathlib, plistlib, re, struct, sys, zipfile

APP = "Payload/Argo.app/"
DYLIB_NAME = b"@rpath/NXSubs.dylib"

def offsets():
    text = pathlib.Path(__file__).resolve().parent.parent.joinpath("NXNativeOffsets.h").read_text()
    d = dict(re.findall(r"#define (NX_\w+) (\{[^}]*\}|\w+)", text))
    return {k: ([int(x, 0) for x in v.strip("{} ").split(",")] if v[0] == "{" else int(v, 0)) for k, v in d.items()}

def patch(binary, o):
    d = bytearray(binary)
    magic, _, _, filetype, ncmds, sizeofcmds = struct.unpack_from("<6I", d, 0)
    if magic != 0xFEEDFACF or filetype != 2:
        raise SystemExit("not a thin arm64 executable")
    pos, uuid, segments, first_section, loads = 32, None, {}, len(d), []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", d, pos)
        if cmd == 0x1B:
            uuid = list(d[pos + 8:pos + 24])
        if cmd == 0x2C and struct.unpack_from("<I", d, pos + 16)[0]:
            raise SystemExit("executable is encrypted")
        if cmd == 0x19:
            name = bytes(d[pos + 8:pos + 24]).rstrip(b"\0")
            segments[name] = struct.unpack_from("<4Q", d, pos + 24)
            for s in range(struct.unpack_from("<I", d, pos + 64)[0]):
                at = pos + 72 + 80 * s
                addr, ssize = struct.unpack_from("<2Q", d, at + 32)
                off = struct.unpack_from("<I", d, at + 48)[0]
                if off:
                    first_section = min(first_section, off)
                if name == b"__DATA":
                    base = segments[b"__TEXT"][0]
                    if addr < base + o["NX_RVA_SLOTS"] + 24 and base + o["NX_RVA_SLOTS"] < addr + ssize:
                        raise SystemExit("data slots overlap a section")
        if cmd in (0xC, 0x80000018, 0x8000001F):
            at = pos + struct.unpack_from("<I", d, pos + 8)[0]
            loads.append(bytes(d[at:pos + size]).split(b"\0")[0])
        pos += size
    if uuid != o["NX_ARGO_UUID"]:
        raise SystemExit("LC_UUID differs: this is not the build NXNativeOffsets.h was made for")
    if DYLIB_NAME in loads:
        raise SystemExit("this executable already loads NXSubs.dylib; start from the stock IPA")
    text_vm = segments[b"__TEXT"][0]
    data_vm, data_vsize = segments[b"__DATA"][:2]
    if not data_vm <= text_vm + o["NX_RVA_SLOTS"] <= data_vm + data_vsize - 24:
        raise SystemExit("data slots are outside __DATA")
    cave, words = o["NX_RVA_CAVE"], o["NX_CAVE_WORDS"]
    # RVA equals file offset inside __TEXT (its file offset is 0).
    if any(d[cave:cave + 4 * len(words)]) or cave + 4 * len(words) > first_section:
        raise SystemExit("code cave is not free")
    for name in ("STORE", "PLAYGRAPH", "PICK_STORE", "PICK_PLAYGRAPH"):
        rva, old = o[f"NX_RVA_{name}"], o[f"NX_OLD_{name}"]
        found = struct.unpack_from("<I", d, rva)[0]
        if found != old:
            raise SystemExit(f"{name}: expected {old:08X} at 0x{rva:X}, found {found:08X}")
        struct.pack_into("<I", d, rva, o[f"NX_NEW_{name}"])
    struct.pack_into(f"<{len(words)}I", d, cave, *words)
    length = (24 + len(DYLIB_NAME) + 1 + 7) & ~7
    end = 32 + sizeofcmds
    if end + length > cave or any(d[end:end + length]):
        raise SystemExit("no room for the load command")
    command = struct.pack("<6I", 0xC, length, 24, 2, 0x10000, 0x10000) + DYLIB_NAME
    d[end:end + length] = command.ljust(length, b"\0")
    struct.pack_into("<2I", d, 16, ncmds + 1, sizeofcmds + length)
    return bytes(d)

def main(source, dylib, target, share_documents=False):
    if pathlib.Path(target).exists():
        raise SystemExit(f"{target} exists; refusing to overwrite")
    o = offsets()
    library = pathlib.Path(dylib).read_bytes()
    if library[:4] != b"\xcf\xfa\xed\xfe" or b"native row installed" not in library:
        raise SystemExit("this NXSubs.dylib has no native row; build the native-row sources first")
    with zipfile.ZipFile(source) as src:
        executable = patch(src.read(APP + "Argo"), o)
        with zipfile.ZipFile(target, "x", zipfile.ZIP_DEFLATED, compresslevel=6) as out:
            for item in src.infolist():
                if item.filename == APP + "Argo":
                    out.writestr(item, executable)
                elif share_documents and item.filename == APP + "Info.plist":
                    info_raw = src.read(item)
                    info = plistlib.loads(info_raw)
                    info["UIFileSharingEnabled"] = info["LSSupportsOpeningDocumentsInPlace"] = True
                    fmt = plistlib.FMT_BINARY if info_raw.startswith(b"bplist") else plistlib.FMT_XML
                    out.writestr(item, plistlib.dumps(info, fmt=fmt))
                else:
                    out.writestr(item, src.read(item))
            entry = zipfile.ZipInfo(APP + "Frameworks/NXSubs.dylib", (2026, 12, 3, 0, 0, 0))
            entry.create_system, entry.external_attr = 3, 0o100755 << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            out.writestr(entry, library)
    print("wrote", target)

if __name__ == "__main__":
    if len(sys.argv) != 4 and sys.argv[4:] != ["--share-documents"]:
        raise SystemExit(__doc__)
    main(*sys.argv[1:4], share_documents=len(sys.argv) == 5)
