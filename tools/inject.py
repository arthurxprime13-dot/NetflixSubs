"""Copies an IPA, adding NXExpiry.dylib and one load command for it.

    python tools/inject.py <source.ipa> <NXExpiry.dylib> <new.ipa>

Refuses to overwrite. The result has to be signed again (Impactor, Sideloadly)."""
import pathlib
import plistlib
import re
import struct
import sys
import zipfile

NAME = "NXExpiry.dylib"
INSTALL_NAME = ("@rpath/" + NAME).encode()


def add_load_command(binary):
    d = bytearray(binary)
    magic, _, _, filetype, ncmds, sizeofcmds = struct.unpack_from("<6I", d, 0)
    if magic != 0xFEEDFACF or filetype != 2:
        raise SystemExit("not a thin arm64 executable")
    pos, first, rpaths, loads = 32, len(d), [], []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", d, pos)
        if cmd == 0x2C and struct.unpack_from("<I", d, pos + 16)[0]:
            raise SystemExit("executable is encrypted")
        if cmd == 0x19:
            for s in range(struct.unpack_from("<I", d, pos + 64)[0]):
                off = struct.unpack_from("<I", d, pos + 72 + 80 * s + 48)[0]
                if off:
                    first = min(first, off)
        if cmd in (0xC, 0x80000018, 0x8000001F, 0x8000001C):
            at = pos + struct.unpack_from("<I", d, pos + 8)[0]
            (rpaths if cmd == 0x8000001C else loads).append(bytes(d[at:pos + size]).split(b"\0")[0])
        pos += size
    if INSTALL_NAME in loads:
        raise SystemExit("this executable already loads " + NAME)
    if b"@executable_path/Frameworks" not in rpaths:
        raise SystemExit("@rpath does not reach Frameworks")
    length = (24 + len(INSTALL_NAME) + 1 + 7) & ~7
    end = 32 + sizeofcmds
    if end + length > first or any(d[end:end + length]):
        raise SystemExit("no room for the load command")
    command = struct.pack("<6I", 0xC, length, 24, 2, 0x10000, 0x10000) + INSTALL_NAME
    d[end:end + length] = command.ljust(length, b"\0")
    struct.pack_into("<2I", d, 16, ncmds + 1, sizeofcmds + length)
    return bytes(d)


def main(source, dylib, target):
    if pathlib.Path(target).exists():
        raise SystemExit(f"{target} exists; refusing to overwrite")
    library = pathlib.Path(dylib).read_bytes()
    if library[:4] != b"\xcf\xfa\xed\xfe" or b"[NXExpiry]" not in library:
        raise SystemExit("not a built NXExpiry.dylib")
    with zipfile.ZipFile(source) as src:
        info_name = next(n for n in src.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))
        app = info_name.rsplit("/", 1)[0] + "/"
        executable_name = app + plistlib.loads(src.read(info_name))["CFBundleExecutable"]
        added = app + "Frameworks/" + NAME
        if added in src.namelist():
            raise SystemExit("this IPA already holds " + NAME)
        executable = add_load_command(src.read(executable_name))
        with zipfile.ZipFile(target, "x", zipfile.ZIP_DEFLATED, compresslevel=6) as out:
            for item in src.infolist():
                out.writestr(item, executable if item.filename == executable_name else src.read(item))
            entry = zipfile.ZipInfo(added, (2026, 12, 9, 0, 0, 0))
            entry.create_system, entry.external_attr = 3, 0o100755 << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            out.writestr(entry, library)
    print("wrote", target)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    main(*sys.argv[1:])
