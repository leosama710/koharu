#!/usr/bin/env python3
"""Fetch the pinned prebuilt runtime and generate resources from their owners."""
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import urllib.request
import zipfile

APP = Path(__file__).resolve().parents[1]
REPO = APP.parents[1]
VENDOR = APP / "Vendor"
VENDOR.mkdir(exist_ok=True)


def download_runtime(url, path, expected_sha256):
    with tempfile.TemporaryDirectory(dir=VENDOR) as directory:
        cached = path.exists()
        candidate = path if cached else Path(directory) / path.name
        if not cached:
            urllib.request.urlretrieve(url, candidate)
        checksum = hashlib.sha256()
        with candidate.open("rb") as archive:
            for chunk in iter(lambda: archive.read(1024 * 1024), b""):
                checksum.update(chunk)
        if checksum.hexdigest() != expected_sha256:
            raise SystemExit(f"Runtime checksum mismatch: {path}. Remove it and run again.")
        if not cached:
            candidate.replace(path)


VERSION = "b12024"
SHA256 = "b7005ad25dab07d273794afc7ac24d55aeac1b52376301907c5fb4762e42545d"
ARCHIVE = VENDOR / f"llama-{VERSION}-xcframework.zip"
download_runtime(
    f"https://github.com/ggml-org/llama.cpp/releases/download/{VERSION}/{ARCHIVE.name}",
    ARCHIVE,
    SHA256,
)
# ditto preserves framework symlinks; zipfile.extractall does not.
subprocess.run(["ditto", "-x", "-k", str(ARCHIVE), str(VENDOR)], check=True)

# Official prebuilt stable-diffusion.cpp wrapper: includes Metal and iOS slices.
SD_VERSION = "v0.3.0"
SD_SHA256 = "3b83a0c21a00f6418890b679ea45b00c20d012da0a57fe989635b793e09f096a"
sd_archive = VENDOR / f"stable-diffusion-native-apple-xcframework-{SD_VERSION}.zip"
download_runtime(
    f"https://github.com/leehack/stable-diffusion-native/releases/download/{SD_VERSION}/{sd_archive.name}",
    sd_archive,
    SD_SHA256,
)
subprocess.run(["ditto", "-x", "-k", str(sd_archive), str(VENDOR / "sd-native")], check=True)

# The original Swift package and its binary URL are unavailable. The mirror
# preserves Microsoft's bindings commit, and Microsoft's NuGet release has the
# same-version C/C++ framework for iOS devices and simulators.
ORT_VERSION = "1.24.2"
ORT_COMMIT = "b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2"
ORT_SHA256 = "782564d3d68e87269ea1812cc94710ad06fe014faf093f01a6f89d0bd58719d3"
ort_package = VENDOR / "onnxruntime-spm"
if not ort_package.exists():
    ort_archive = VENDOR / f"microsoft.ml.onnxruntime.{ORT_VERSION}.nupkg"
    download_runtime(
        f"https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/{ORT_VERSION}/{ort_archive.name}",
        ort_archive,
        ORT_SHA256,
    )
    with tempfile.TemporaryDirectory(dir=VENDOR) as directory:
        package = Path(directory) / "package"
        mirror = "https://github.com/masicai/onnxruntime-swift-package-manager.git"
        subprocess.run(["git", "init", "--quiet", str(package)], check=True)
        subprocess.run(
            ["git", "-C", str(package), "fetch", "--depth", "1", mirror, ORT_COMMIT],
            check=True,
        )
        commit = subprocess.check_output(
            ["git", "-C", str(package), "rev-parse", "FETCH_HEAD"], text=True,
        ).strip()
        if commit != ORT_COMMIT:
            raise SystemExit(f"Unexpected ONNX Runtime bindings commit: {commit}")
        subprocess.run(
            ["git", "-C", str(package), "checkout", "--quiet", "--detach", commit],
            check=True,
        )
        shutil.rmtree(package / ".git")
        with zipfile.ZipFile(ort_archive) as archive:
            member = "runtimes/ios/native/onnxruntime.xcframework.zip"
            with archive.open(member) as source, (package / Path(member).name).open("wb") as target:
                shutil.copyfileobj(source, target)
        # The app uses only the upstream Objective-C bindings. The extensions
        # and their independent runtime are not dependencies of that product.
        (package / "Package.swift").write_text("""// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "onnxruntime",
    platforms: [.iOS(.v15)],
    products: [.library(name: "onnxruntime", type: .static, targets: ["OnnxRuntimeBindings"])],
    targets: [
        .binaryTarget(name: "onnxruntime", path: "onnxruntime.xcframework.zip"),
        .target(
            name: "OnnxRuntimeBindings",
            dependencies: ["onnxruntime"],
            path: "objectivec",
            exclude: ["ReadMe.md", "format_objc.sh", "test", "docs",
                      "ort_checkpoint.mm", "ort_checkpoint_internal.h",
                      "ort_training_session_internal.h", "ort_training_session.mm",
                      "include/ort_checkpoint.h", "include/ort_training_session.h",
                      "include/onnxruntime_training.h"],
            cxxSettings: [.define("SPM_BUILD")],
            linkerSettings: [.linkedFramework("CoreML"), .linkedLibrary("c++")]
        )
    ],
    cxxLanguageStandard: .cxx17
)
""")
        package.replace(ort_package)

language_source = (REPO / "crates/koharu-translator/src/language.rs").read_text()
languages = re.findall(r'to_string\s*=\s*"([^"]+)"(?:(?!to_string).)*?props\(tag\s*=\s*"([^"]+)"\)', language_source, re.S)
if not languages:
    raise SystemExit("Could not read the authoritative translation language catalog")
(APP / "Resources/languages.json").write_text(json.dumps([
    {"tag": tag, "name": name} for name, tag in languages
], indent=2, ensure_ascii=False) + "\n")
with tempfile.TemporaryDirectory() as directory:
    icons = Path(directory) / "koharu.iconset"
    subprocess.run(["iconutil", "--convert", "iconset", str(REPO / "crates/koharu/icons/icon.icns"), "--output", str(icons)], check=True)
    shutil.copyfile(icons / "icon_512x512@2x.png", APP / "Resources/Assets.xcassets/AppIcon.appiconset/Icon.png")
subprocess.run(["xcodegen", "generate", "--spec", "project.yml"], cwd=APP, check=True)
print(f"Generated project; {len(languages)} target languages; llama.cpp {VERSION}, diffusion {SD_VERSION}, and ONNX Runtime {ORT_VERSION}.")
