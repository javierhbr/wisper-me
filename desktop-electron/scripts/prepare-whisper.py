"""Build whisper.cpp for the checked-out, offline Whisper Small model."""
import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".whisper-build"
ASSETS = BUILD / "assets"
CPP_VERSION = "1.9.6"


def sha256(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def download(filename, url, digest):
    destination = BUILD / filename
    if destination.is_file() and sha256(destination) == digest:
        return destination
    scratch = destination.with_suffix(destination.suffix + ".part")
    print(f"Downloading {filename} from {url}", flush=True)
    try:
        with urllib.request.urlopen(url, timeout=60) as source, scratch.open("wb") as output:
            shutil.copyfileobj(source, output, length=1024 * 1024)
        if sha256(scratch) != digest:
            raise ValueError(f"SHA-256 mismatch for {filename}")
        scratch.replace(destination)
        return destination
    finally:
        scratch.unlink(missing_ok=True)


def unpack(archive, directory):
    if not directory.is_dir():
        with tarfile.open(archive) as source:
            source.extractall(BUILD, filter="data")
    return directory


def prepare():
    if sys.platform != "darwin" or platform.machine() != "arm64":
        raise SystemExit("Build the Electron Whisper assets on Apple Silicon macOS.")
    if sys.version_info < (3, 12):
        raise SystemExit("Whisper asset preparation requires Python 3.12 or newer.")
    manifest = json.loads((ROOT / "src/whisper-model.json").read_text(encoding="utf-8"))
    model = ROOT / "models" / manifest["filename"]
    if not model.is_file() or model.stat().st_size != manifest["bytes"]:
        raise SystemExit("Whisper Small weights are missing. Run git lfs pull from the repository.")
    if sha256(model) != manifest["sha256"]:
        raise SystemExit("Whisper Small SHA-256 mismatch. Restore the tracked model with Git LFS.")
    ASSETS.mkdir(parents=True, exist_ok=True)
    cpp = unpack(download(
        "whisper-cpp.tar.gz", f"https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v{CPP_VERSION}",
        "7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445",
    ), BUILD / f"whisper.cpp-{CPP_VERSION}")
    native = BUILD / "native"
    subprocess.run([
        "cmake", "-S", str(cpp), "-B", str(native), "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0",
        "-DBUILD_SHARED_LIBS=OFF", "-DGGML_NATIVE=OFF",
        "-DGGML_METAL_EMBED_LIBRARY=ON", "-DWHISPER_CURL=OFF", "-DWHISPER_BUILD_TESTS=OFF",
        "-DWHISPER_BUILD_EXAMPLES=ON",
    ], check=True)
    subprocess.run([
        "cmake", "--build", str(native), "--config", "Release", "--target", "whisper-cli", "--parallel", "6",
    ], check=True)
    shutil.copy2(native / "bin/whisper-cli", ASSETS / "whisper-cli")
    shutil.copyfile(cpp / "LICENSE", ASSETS / "whisper.cpp-LICENSE")
    print(f"Offline Whisper Small FP16 is ready at {model}.", flush=True)


if __name__ == "__main__":
    prepare()
