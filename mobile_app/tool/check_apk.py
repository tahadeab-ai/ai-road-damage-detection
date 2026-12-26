"""Check release size, manifest flags and known SDK markers with Android build-tools."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from zipfile import ZipFile


def check(apk):
    size = apk.stat().st_size
    print(f"{apk.name}: {size:,} bytes")
    sdk = Path(os.environ.get("ANDROID_HOME", os.environ.get("ANDROID_SDK_ROOT", "")))
    aapt = shutil.which("aapt") or max((sdk / "build-tools").glob("*/aapt"))
    manifest = subprocess.check_output(
        [aapt, "dump", "xmltree", apk, "AndroidManifest.xml"], text=True
    )
    errors = []
    if size >= 30_000_000:
        errors.append("APK exceeds the ARM64 download budget")
    for flag in ("allowBackup", "usesCleartextTraffic", "debuggable"):
        match = re.search(rf"android:{flag}\(.*?\)=\(type 0x12\)(0x[0-9a-f]+)", manifest)
        if (not match and flag != "debuggable") or (match and int(match[1], 16)):
            errors.append(f"Expected {flag} to be false")
    for permission in ("RECORD_AUDIO", "READ_EXTERNAL_STORAGE", "WRITE_EXTERNAL_STORAGE",
                       "REQUEST_INSTALL_PACKAGES"):
        if f"android.permission.{permission}" in manifest:
            errors.append(f"Unexpected permission {permission}")
    with ZipFile(apk) as archive:
        abis = {name.split("/")[1] for name in archive.namelist()
                if name.startswith("lib/") and name.endswith(".so")}
        if abis != {"arm64-v8a"}:
            errors.append(f"Expected only ARM64 native libraries, got {sorted(abis)}")
        for name in archive.namelist():
            if not re.fullmatch(r"classes\d*\.dex", name):
                continue
            dex = archive.read(name)
            for prefix in (b"google/android/gms", b"google/mlkit", b"google/firebase",
                           b"facebook/appevents", b"appsflyer", b"adjust/sdk"):
                if b"Lcom/" + prefix + b"/" in dex:
                    errors.append(f"{name} references {prefix.decode()}")
    if errors:
        raise SystemExit("\n".join(errors))


if __name__ == "__main__":
    check(Path(sys.argv[1]))
