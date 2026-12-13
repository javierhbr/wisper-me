"""Prepare the pinned, offline Whisper Small assets for Electron."""
import hashlib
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
OPENAI_VERSION = "20250625"
CHECKPOINT_SHA = "9ecf779972d90ba49c06d968637d720dd632c55bbf19d441fb42bf17a411e794"
GGML_SHA = "80345e749f165c908a4790f13191894c57bae4681872495cf0f4c302639c8076"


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
    ASSETS.mkdir(parents=True, exist_ok=True)
    cpp = unpack(download(
        "whisper-cpp.tar.gz", f"https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v{CPP_VERSION}",
        "7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445",
    ), BUILD / f"whisper.cpp-{CPP_VERSION}")
    openai = unpack(download(
        "openai-whisper.tar.gz", f"https://codeload.github.com/openai/whisper/tar.gz/refs/tags/v{OPENAI_VERSION}",
        "812e8a4b54e117c1bda827597f54886084bf062453ede274caf4699153b673f9",
    ), BUILD / f"whisper-{OPENAI_VERSION}")
    checkpoint = download(
        "small.pt", f"https://openaipublic.azureedge.net/main/whisper/models/{CHECKPOINT_SHA}/small.pt", CHECKPOINT_SHA,
    )
    model = ASSETS / "ggml-small.bin"
    if not model.is_file() or sha256(model) != GGML_SHA:
        converter = BUILD / "converter" / "bin" / "python"
        if not converter.is_file():
            subprocess.run([sys.executable, "-m", "venv", str(converter.parents[1])], check=True)
        subprocess.run([str(converter), "-m", "pip", "install", "torch==2.9.1", "numpy==2.2.6"], check=True)
        subprocess.run([
            str(converter), str(cpp / "models/convert-pt-to-ggml.py"),
            str(checkpoint), str(openai), str(BUILD),
        ], check=True)
        converted = BUILD / "ggml-model.bin"
        if sha256(converted) != GGML_SHA:
            raise ValueError("The converted Whisper Small FP16 weights did not match the expected SHA-256.")
        converted.replace(model)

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
    shutil.copyfile(openai / "LICENSE", ASSETS / "OpenAI-Whisper-LICENSE")
    print(f"Offline Whisper Small FP16 is ready in {ASSETS}.", flush=True)


if __name__ == "__main__":
    prepare()
