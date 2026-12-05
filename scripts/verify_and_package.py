import os
import struct
import zipfile

root_dir = os.path.join("dist", "Live3D")
dylib = os.path.join(root_dir, "Live3D.dylib")
data = open(dylib, "rb").read()
magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<IIIIIIII", data, 0)
print(f"Live3D.dylib: {len(data):,} bytes, magic={hex(magic)}, cputype={hex(cputype)} (arm64=0x100000c), filetype={filetype} (DYLIB=6)")

req = [
    os.path.join(root_dir, "Live3D.dylib"),
    os.path.join(root_dir, "S3dapi.framework", "S3dapi"),
    os.path.join(root_dir, "Live3DResources", "v3dstar.metallib"),
    os.path.join(root_dir, "Live3DResources", "default.metallib"),
    os.path.join(root_dir, "Live3DResources", "fdsr.tflite"),
    os.path.join(root_dir, "Live3DResources", "flwa.tflite"),
    os.path.join(root_dir, "Live3DResources", "model.bmd"),
    os.path.join(root_dir, "Live3DResources", "newredblue.png"),
    os.path.join(root_dir, "Live3DResources", "adjust00.jpg"),
]
print("\nBundle verification:")
all_ok = True
for p in req:
    ok = os.path.exists(p)
    if not ok:
        all_ok = False
    sz = os.path.getsize(p) if ok else 0
    print(f"  [{'OK     ' if ok else 'MISSING'}] {p} ({sz:,} bytes)")

assert all_ok, "Some required files are missing!"

zip_path = os.path.join("dist", "Live3D-LiveContainer-Tweak.zip")
with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
    for root, dirs, files in os.walk(root_dir):
        for fn in files:
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, "dist")
            zf.write(full, rel)
print(f"\nPackaged zip: {zip_path} ({os.path.getsize(zip_path):,} bytes)")
