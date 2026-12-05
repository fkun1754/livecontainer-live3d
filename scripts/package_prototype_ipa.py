import os
import sys
import struct
import zipfile

IPA_SOURCE = r"C:\Users\fkun1\Downloads\com.vstar3d.ddd-3.5.44-Decrypted.ipa"
EXE_PATH = os.path.join("build", "Live3DPrototype")
INFO_PLIST = os.path.join("prototype", "Info.plist")
OUT_IPA = os.path.join("dist", "Live3DPrototype.ipa")

REQUIRED_ROOT_RESOURCES = {
    "Payload/Runner.app/v3dstar.metallib",
    "Payload/Runner.app/default.metallib",
    "Payload/Runner.app/fdsr.tflite",
    "Payload/Runner.app/flwa.tflite",
    "Payload/Runner.app/model.bmd",
    "Payload/Runner.app/newredblue.png",
    "Payload/Runner.app/adjust00.jpg",
    "Payload/Runner.app/adjust02.jpg",
    "Payload/Runner.app/adjust03.jpg",
    "Payload/Runner.app/adjust05.jpg",
    "Payload/Runner.app/adjust06.jpg",
}

def verify_macho_exec(path: str) -> None:
    with open(path, "rb") as f:
        magic, cputype, cpusubtype, filetype = struct.unpack("<IIII", f.read(16))
    assert magic == 0xFEEDFACF, f"Not 64-bit Mach-O: {hex(magic)}"
    assert cputype == 0x0100000C, f"Not arm64: {hex(cputype)}"
    assert filetype == 2, f"Not MH_EXECUTE (2): {filetype}"
    print(f"Verified executable: {path} ({os.path.getsize(path):,} bytes, arm64 MH_EXECUTE)")

def add_file_with_mode(zf: zipfile.ZipFile, arcname: str, data: bytes, mode: int = 0o644) -> None:
    zi = zipfile.ZipInfo(arcname)
    zi.compress_type = zipfile.ZIP_DEFLATED
    zi.external_attr = (mode & 0xFFFF) << 16
    zf.writestr(zi, data)

def main() -> None:
    verify_macho_exec(EXE_PATH)
    os.makedirs(os.path.dirname(OUT_IPA), exist_ok=True)

    app_prefix = "Payload/Live3DPrototype.app/"
    count = 0

    with zipfile.ZipFile(OUT_IPA, "w", compression=zipfile.ZIP_DEFLATED) as out_zip:
        # 1. Prototype arm64 executable (+x permission!) & Info.plist
        with open(EXE_PATH, "rb") as f:
            add_file_with_mode(out_zip, app_prefix + "Live3DPrototype", f.read(), 0o755)
            count += 1
        with open(INFO_PLIST, "rb") as f:
            add_file_with_mode(out_zip, app_prefix + "Info.plist", f.read(), 0o644)
            count += 1

        # 2. Untouched official S3dapi.framework, shaders, AI models, and TDBundle.bundle
        with zipfile.ZipFile(IPA_SOURCE, "r") as src_zip:
            for name in src_zip.namelist():
                if name.endswith("/"):
                    continue
                dst = None
                mode = 0o644
                if name in REQUIRED_ROOT_RESOURCES:
                    dst = app_prefix + os.path.basename(name)
                elif name.startswith("Payload/Runner.app/Frameworks/S3dapi.framework/"):
                    rel = name.replace("Payload/Runner.app/", "")
                    dst = app_prefix + rel
                    if rel.endswith("/S3dapi"):
                        mode = 0o755
                elif name.startswith("Payload/Runner.app/TDBundle.bundle/"):
                    rel = name.replace("Payload/Runner.app/", "")
                    dst = app_prefix + rel
                if dst:
                    add_file_with_mode(out_zip, dst, src_zip.read(name), mode)
                    count += 1

        # 3. Optional SeedConfig (pre-calibrated iPhone 16e para.json/showpara.json if pulled locally)
        seed_dir = r"C:\Users\fkun1\.gemini\antigravity-cli\brain\cff0cd66-e998-46fc-8103-5f4cddc4f6dc\scratch\vstar3d_docs"
        if os.path.isdir(seed_dir):
            for fn in ("showpara.json", "para.json", "words.json"):
                fp = os.path.join(seed_dir, fn)
                if os.path.isfile(fp):
                    with open(fp, "rb") as f:
                        add_file_with_mode(out_zip, app_prefix + "SeedConfig/" + fn, f.read(), 0o644)
                        count += 1
                    print(f"  Bundled SeedConfig/{fn}")

    print(f"Packaged {OUT_IPA}: {os.path.getsize(OUT_IPA):,} bytes ({count} files)")

if __name__ == "__main__":
    main()
