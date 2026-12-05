import os
import sys
import zipfile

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

def extract_resources(ipa_path: str, out_dir: str) -> None:
    res_dir = os.path.join(out_dir, "Live3DResources")
    os.makedirs(res_dir, exist_ok=True)
    os.makedirs(os.path.join(out_dir, "Live3DConfig"), exist_ok=True)

    extracted = 0
    with zipfile.ZipFile(ipa_path, "r") as z:
        for name in z.namelist():
            if name.endswith("/"):
                continue
            dst = None
            if name in REQUIRED_FILES:
                dst = os.path.join(res_dir, os.path.basename(name))
            elif name.startswith("Payload/Runner.app/Frameworks/S3dapi.framework/"):
                # Place S3dapi.framework right beside Live3D.dylib so LiveContainer's
                # Sign button & TweakLoader automatically sign and load it!
                rel = name.replace("Payload/Runner.app/Frameworks/", "")
                dst = os.path.join(out_dir, rel)
            elif name.startswith("Payload/Runner.app/TDBundle.bundle/"):
                rel = name.replace("Payload/Runner.app/", "")
                dst = os.path.join(res_dir, rel)
            if dst:
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as f:
                    f.write(z.read(name))
                extracted += 1

    print(f"Extracted {extracted} resource files into: {out_dir}")

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: python scripts/extract_resources.py <path-to-decrypted.ipa> [out_dir]")
        sys.exit(1)
    ipa = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) >= 3 else os.path.join("dist", "Live3D")
    extract_resources(ipa, out)
