#!/usr/bin/env python3
"""Fingerprint, validate, stage, and install exact iOS framework caches."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
CACHE_ROOT = ROOT / "build" / "experimental-framework-cache"
INPUT_ROOT = ROOT / "build" / "experimental-framework-cache-inputs"
CACHE_SCHEMA = 1

MINIMUXER = ROOT / "Dependencies" / "minimuxer"
IDEVICE = MINIMUXER / "DeviceGateway" / "idevice-source"
LIBTAILSCALE = ROOT / "Dependencies" / "libtailscale"

COMPONENTS: dict[str, dict[str, Any]] = {
    "idevice": {
        "framework_source": IDEVICE / "swift" / "IDevice.xcframework",
        "framework_destination": IDEVICE / "swift" / "IDevice.xcframework",
        "source_repositories": {
            "minimuxer": MINIMUXER,
            "idevice": IDEVICE,
        },
        "patch_roots": [MINIMUXER / "patches", IDEVICE / "patches"],
        "input_files": [
            ROOT / "scripts" / "prepare-experimental-build.sh",
            ROOT / "scripts" / "ci" / "framework_cache.py",
            MINIMUXER / "scripts" / "build-idevice-xcframework.sh",
            IDEVICE / "justfile",
            IDEVICE / "Cargo.toml",
            IDEVICE / "Cargo.lock",
            IDEVICE / "ffi" / "Cargo.toml",
            IDEVICE / "ffi" / "build.rs",
            IDEVICE / "swift" / "Package.swift",
        ],
        "tool_commands": {
            "xcode": ["xcodebuild", "-version"],
            "iphoneos_sdk": ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"],
            "swift": ["swift", "--version"],
            "clang": ["xcrun", "clang", "--version"],
            "rustc": ["rustc", "-Vv"],
            "cargo": ["cargo", "--version"],
            "bindgen": ["bindgen", "--version"],
            "just": ["just", "--version"],
        },
        "target": {
            "xcframework_slice": "ios-arm64",
            "rust_target": "aarch64-apple-ios",
        },
    },
    "tailscale": {
        "framework_source": ROOT / "build" / "tailscale" / "TailscaleKit.xcframework",
        "framework_destination": ROOT / "Dependencies" / "TailscaleKit.xcframework",
        "source_repositories": {"libtailscale": LIBTAILSCALE},
        "patch_roots": [ROOT / "scripts" / "tailscale" / "patches"],
        "input_files": [
            ROOT / "scripts" / "prepare-experimental-build.sh",
            ROOT / "scripts" / "ci" / "framework_cache.py",
            ROOT / "scripts" / "ci" / "timed-stage.sh",
            ROOT / "scripts" / "tailscale" / "build-tailscalekit.sh",
            ROOT / "scripts" / "tailscale" / "TAILSCALE_VERSION",
            ROOT / "scripts" / "tailscale" / "PrivacyInfo.xcprivacy",
            LIBTAILSCALE / "go.mod",
            LIBTAILSCALE / "go.sum",
            LIBTAILSCALE / "Makefile",
            LIBTAILSCALE / "swift" / "Makefile",
            LIBTAILSCALE / "swift" / "TailscaleKit.xcodeproj" / "project.pbxproj",
        ],
        "tool_commands": {
            "xcode": ["xcodebuild", "-version"],
            "iphoneos_sdk": ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"],
            "swift": ["swift", "--version"],
            "clang": ["xcrun", "clang", "--version"],
            "go": ["go", "version"],
            "make": ["make", "--version"],
        },
        "target": {
            "xcframework_slice": "ios-arm64",
            "goos": "ios",
            "goarch": "arm64",
        },
    },
}


def run_output(command: list[str], cwd: Path | None = None) -> str:
    result = subprocess.run(
        command,
        cwd=cwd,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    return result.stdout.strip()


def git_revision(path: Path) -> str:
    return run_output(["git", "-C", str(path), "rev-parse", "HEAD"])


def require_clean_repository(path: Path) -> None:
    status = run_output(
        ["git", "-C", str(path), "status", "--porcelain", "--untracked-files=all"]
    )
    if status:
        raise RuntimeError(f"Dependency checkout is dirty; refusing to fingerprint cache: {path}\n{status}")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def relative_path(path: Path) -> str:
    try:
        return path.relative_to(ROOT).as_posix()
    except ValueError:
        return path.as_posix()


def patch_hashes(roots: list[Path]) -> list[dict[str, str]]:
    patches: set[Path] = set()
    for root in roots:
        if root.is_file() and root.suffix == ".patch":
            patches.add(root)
        elif root.is_dir():
            patches.update(path for path in root.rglob("*.patch") if path.is_file())
    return [
        {"path": relative_path(path), "sha256": sha256_file(path)}
        for path in sorted(patches)
    ]


def toolchain_versions(commands: dict[str, list[str]]) -> dict[str, str]:
    versions: dict[str, str] = {}
    for name, command in commands.items():
        versions[name] = run_output(command)
    return versions


def input_manifest(component: str) -> dict[str, Any]:
    config = COMPONENTS[component]
    repositories: dict[str, str] = {}
    for name, path in config["source_repositories"].items():
        require_clean_repository(path)
        repositories[name] = git_revision(path)

    files: dict[str, str] = {}
    for path in config["input_files"]:
        if not path.is_file():
            raise FileNotFoundError(f"Required cache fingerprint input is missing: {path}")
        files[relative_path(path)] = sha256_file(path)

    manifest: dict[str, Any] = {
        "schema": CACHE_SCHEMA,
        "component": component,
        "runner": {
            "system": platform.system(),
            "release": platform.release(),
            "machine": platform.machine(),
        },
        "target": config["target"],
        "source_revisions": repositories,
        "patches": patch_hashes(config["patch_roots"]),
        "input_files": files,
        "toolchains": toolchain_versions(config["tool_commands"]),
    }

    if component == "tailscale":
        version_path = ROOT / "scripts" / "tailscale" / "TAILSCALE_VERSION"
        manifest["tailscale_version"] = version_path.read_text(encoding="utf-8").strip()
    return manifest


def canonical_json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def cache_key(component: str, manifest: dict[str, Any]) -> str:
    digest = hashlib.sha256(canonical_json(manifest).encode("utf-8")).hexdigest()
    return f"sidestore-ipa-framework-v{CACHE_SCHEMA}-{component}-{digest}"


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, sort_keys=True, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def expected_manifest_path(component: str) -> Path:
    return INPUT_ROOT / f"{component}.json"


def cache_directory(component: str) -> Path:
    return CACHE_ROOT / component


def cached_framework_path(component: str) -> Path:
    return cache_directory(component) / COMPONENTS[component]["framework_source"].name


def cached_manifest_path(component: str) -> Path:
    return cache_directory(component) / "manifest.json"


def expected_manifest(component: str) -> dict[str, Any]:
    path = expected_manifest_path(component)
    if not path.is_file():
        raise RuntimeError(f"Expected input manifest is missing: {path}; run fingerprint first")
    return json.loads(path.read_text(encoding="utf-8"))


def verify_xcframework(component: str, framework: Path) -> None:
    info_path = framework / "Info.plist"
    if not info_path.is_file():
        raise RuntimeError(f"XCFramework metadata is missing: {info_path}")
    with info_path.open("rb") as info_file:
        info = plistlib.load(info_file)

    libraries = info.get("AvailableLibraries")
    if not isinstance(libraries, list) or len(libraries) != 1:
        raise RuntimeError(f"Expected exactly one XCFramework slice at {framework}")
    library = libraries[0]
    if library.get("SupportedPlatform") != "ios":
        raise RuntimeError(f"Expected an iOS device slice, got {library.get('SupportedPlatform')!r}")
    if library.get("SupportedPlatformVariant") not in (None, ""):
        raise RuntimeError(
            f"Expected a physical-device slice, got variant {library.get('SupportedPlatformVariant')!r}"
        )
    if library.get("SupportedArchitectures") != ["arm64"]:
        raise RuntimeError(
            f"Expected only arm64 architecture, got {library.get('SupportedArchitectures')!r}"
        )

    library_id = library.get("LibraryIdentifier")
    library_path = library.get("LibraryPath")
    if not library_id or not library_path:
        raise RuntimeError(f"Malformed AvailableLibraries entry in {info_path}")
    binary_or_framework = framework / library_id / library_path
    if library_path.endswith(".framework"):
        framework_info = binary_or_framework / "Info.plist"
        with framework_info.open("rb") as info_file:
            framework_metadata = plistlib.load(info_file)
        executable = framework_metadata.get("CFBundleExecutable")
        if not executable:
            raise RuntimeError(f"Framework executable name is missing: {framework_info}")
        binary = binary_or_framework / executable
        if component == "tailscale" and not (binary_or_framework / "PrivacyInfo.xcprivacy").is_file():
            raise RuntimeError("TailscaleKit iOS framework is missing PrivacyInfo.xcprivacy")
    else:
        binary = binary_or_framework

    if not binary.is_file():
        raise RuntimeError(f"Framework binary is missing: {binary}")
    architectures = run_output(["xcrun", "lipo", "-archs", str(binary)]).split()
    if architectures != ["arm64"]:
        raise RuntimeError(f"Expected thin arm64 binary at {binary}, got {architectures!r}")


def install_cached_framework(component: str) -> None:
    destination = COMPONENTS[component]["framework_destination"]
    source = cached_framework_path(component)
    if not source.is_dir():
        raise RuntimeError(f"Cached framework is missing: {source}")

    temporary = destination.with_name(f".{destination.name}.install-{os.getpid()}")
    if temporary.exists():
        shutil.rmtree(temporary)
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source, temporary, symlinks=True)
    if destination.exists():
        shutil.rmtree(destination)
    temporary.replace(destination)
    verify_xcframework(component, destination)


def write_github_output(name: str, value: str) -> None:
    output_path = os.environ.get("GITHUB_OUTPUT")
    if output_path:
        with open(output_path, "a", encoding="utf-8") as output_file:
            output_file.write(f"{name}={value}\n")
    else:
        print(f"{name}={value}")


def fingerprint() -> None:
    keys: dict[str, str] = {}
    for component in COMPONENTS:
        manifest = input_manifest(component)
        write_json(expected_manifest_path(component), manifest)
        keys[f"{component}_key"] = cache_key(component, manifest)
    for name, value in keys.items():
        write_github_output(name, value)


def verify(component: str, cache_hit: bool) -> None:
    if not cache_hit:
        print(f"{component}: exact-key cache miss; framework will be built")
        write_github_output("valid", "false")
        return

    try:
        expected = expected_manifest(component)
        manifest_path = cached_manifest_path(component)
        if not manifest_path.is_file():
            raise RuntimeError(f"Cache hit without manifest: {manifest_path}")
        cached = json.loads(manifest_path.read_text(encoding="utf-8"))
        if cached != expected:
            raise RuntimeError("cache manifest does not match exact current inputs")
        verify_xcframework(component, cached_framework_path(component))
        install_cached_framework(component)
    except Exception as error:
        print(f"::warning::{component} cache rejected; rebuilding from pinned source ({type(error).__name__})")
        shutil.rmtree(cache_directory(component), ignore_errors=True)
        destination = COMPONENTS[component]["framework_destination"]
        if destination.is_symlink() or destination.is_file():
            destination.unlink(missing_ok=True)
        elif destination.exists():
            shutil.rmtree(destination)
        write_github_output("valid", "false")
        return

    print(f"{component}: exact-key cache verified and installed")
    write_github_output("valid", "true")


def stage(component: str) -> None:
    expected = expected_manifest(component)
    source = COMPONENTS[component]["framework_source"]
    if not source.is_dir():
        raise RuntimeError(f"Newly built framework is missing: {source}")
    verify_xcframework(component, source)

    cache_dir = cache_directory(component)
    if cache_dir.exists():
        shutil.rmtree(cache_dir)
    cache_dir.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source, cached_framework_path(component), symlinks=True)
    write_json(cached_manifest_path(component), expected)

    cached = json.loads(cached_manifest_path(component).read_text(encoding="utf-8"))
    if cached != expected:
        raise RuntimeError(f"Staged {component} manifest changed unexpectedly")
    verify_xcframework(component, cached_framework_path(component))
    install_cached_framework(component)
    print(f"{component}: framework staged, verified, and installed")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("fingerprint", help="compute exact framework cache keys")

    verify_parser = subparsers.add_parser("verify", help="validate and install a restored cache")
    verify_parser.add_argument("component", choices=sorted(COMPONENTS))
    verify_parser.add_argument("--cache-hit", default="false")

    stage_parser = subparsers.add_parser("stage", help="validate and stage a newly built framework")
    stage_parser.add_argument("component", choices=sorted(COMPONENTS))

    args = parser.parse_args()
    try:
        if args.command == "fingerprint":
            fingerprint()
        elif args.command == "verify":
            verify(args.component, args.cache_hit.lower() == "true")
        elif args.command == "stage":
            stage(args.component)
        return 0
    except (OSError, RuntimeError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        print(f"framework_cache.py: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
