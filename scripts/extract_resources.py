import os
import sys
import zipfile
import shutil

REQUIRED_FILES = [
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
]

REQUIRED_PREFIXES = [
    "Payload/Runner.app/Frameworks/S3dapi.framework/",
    "Payload/Runner.app/TDBundle.bundle/",
]

def extract_resources(ipa_path: str, out_dir: str) -> None:
    res_dir = os.path.join(out_dir, "Live3DResources")
    os.makedirs(res_dir, exist_ok=True)
    os.makedirs(os.path.join(out_dir, "SharedConfig"), exist_ok=True)

    extracted = 0
    with zipfile.ZipFile(ipa_path, "r") as z:
        names = z.namelist()
        for name in names:
            if name.endswith("/"):
                continue
            rel = None
            if name in REQUIRED_FILES:
                rel = os.path.basename(name)
            elif name.startswith("Payload/Runner.app/Frameworks/S3dapi.framework/"):
                rel = name.replace("Payload/Runner.app/Frameworks/", "")
            elif name.startswith("Payload/Runner.app/TDBundle.bundle/"):
                rel = name.replace("Payload/Runner.app/", "")
            if rel:
                dst = os.path.join(res_dir, rel)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as f:
                    f.write(z.read(name))
                extracted += 1

    print(f"Extracted {extracted} resource files into: {res_dir}")

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: python scripts/extract_resources.py <path-to-decrypted.ipa> [out_dir]")
        sys.exit(1)
    ipa = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) >= 3 else os.path.join("dist", "Live3D")
    extract_resources(ipa, out)
