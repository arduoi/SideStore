import copy
import importlib.util
import plistlib
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("framework_cache.py")
SPEC = importlib.util.spec_from_file_location("framework_cache", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
cache: Any = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cache)


class FrameworkCacheTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.old_cache_root = cache.CACHE_ROOT
        self.old_input_root = cache.INPUT_ROOT
        self.old_component = copy.deepcopy(cache.COMPONENTS["idevice"])
        cache.CACHE_ROOT = self.root / "cache"
        cache.INPUT_ROOT = self.root / "inputs"
        cache.COMPONENTS["idevice"]["framework_source"] = self.root / "source" / "IDevice.xcframework"
        cache.COMPONENTS["idevice"]["framework_destination"] = self.root / "installed" / "IDevice.xcframework"
        cache.write_json(cache.expected_manifest_path("idevice"), {"revision": "current"})

    def tearDown(self) -> None:
        cache.CACHE_ROOT = self.old_cache_root
        cache.INPUT_ROOT = self.old_input_root
        cache.COMPONENTS["idevice"] = self.old_component
        self.temp.cleanup()

    def make_framework(self, path: Path, architectures: list[str] | None = None) -> None:
        slice_dir = path / "ios-arm64"
        slice_dir.mkdir(parents=True)
        (slice_dir / "libidevice_ffi.a").write_bytes(b"test archive")
        info = {
            "AvailableLibraries": [
                {
                    "LibraryIdentifier": "ios-arm64",
                    "LibraryPath": "libidevice_ffi.a",
                    "SupportedArchitectures": architectures or ["arm64"],
                    "SupportedPlatform": "ios",
                }
            ]
        }
        with (path / "Info.plist").open("wb") as output:
            plistlib.dump(info, output)

    def test_exact_manifest_and_arm64_framework_are_installed(self) -> None:
        cache_dir = cache.cache_directory("idevice")
        cache_dir.mkdir(parents=True)
        cache.write_json(cache.cached_manifest_path("idevice"), {"revision": "current"})
        self.make_framework(cache.cached_framework_path("idevice"))

        with patch.object(cache, "run_output", return_value="arm64"), patch.object(
            cache, "write_github_output"
        ) as output:
            cache.verify("idevice", cache_hit=True)

        output.assert_called_once_with("valid", "true")
        self.assertTrue(cache.COMPONENTS["idevice"]["framework_destination"].is_dir())

    def test_cache_miss_requests_source_build(self) -> None:
        with patch.object(cache, "write_github_output") as output:
            cache.verify("idevice", cache_hit=False)

        output.assert_called_once_with("valid", "false")

    def test_idevice_cache_key_changes_with_minimuxer_revision(self) -> None:
        self.assertIn("minimuxer", cache.COMPONENTS["idevice"]["source_repositories"])
        manifest: dict[str, Any] = {
            "schema": cache.CACHE_SCHEMA,
            "component": "idevice",
            "source_revisions": {"minimuxer": "old-revision", "idevice": "same-revision"},
        }
        updated_manifest = copy.deepcopy(manifest)
        updated_manifest["source_revisions"]["minimuxer"] = "patched-revision"

        self.assertNotEqual(
            cache.cache_key("idevice", manifest),
            cache.cache_key("idevice", updated_manifest),
        )

    def test_stale_manifest_is_rejected_before_install(self) -> None:
        cache_dir = cache.cache_directory("idevice")
        cache_dir.mkdir(parents=True)
        cache.write_json(cache.cached_manifest_path("idevice"), {"revision": "stale"})
        self.make_framework(cache.cached_framework_path("idevice"))

        with patch.object(cache, "write_github_output") as output:
            cache.verify("idevice", cache_hit=True)

        output.assert_called_once_with("valid", "false")
        self.assertFalse(cache.COMPONENTS["idevice"]["framework_destination"].exists())
        self.assertFalse(cache.cache_directory("idevice").exists())

    def test_bad_cached_architecture_is_rejected_and_rebuilt(self) -> None:
        cache_dir = cache.cache_directory("idevice")
        cache_dir.mkdir(parents=True)
        cache.write_json(cache.cached_manifest_path("idevice"), {"revision": "current"})
        self.make_framework(cache.cached_framework_path("idevice"), architectures=["arm64", "x86_64"])

        with patch.object(cache, "write_github_output") as output:
            cache.verify("idevice", cache_hit=True)

        output.assert_called_once_with("valid", "false")
        self.assertFalse(cache.COMPONENTS["idevice"]["framework_destination"].exists())
        self.assertFalse(cache.cache_directory("idevice").exists())

    def test_simulator_or_universal_slice_is_rejected(self) -> None:
        framework = self.root / "universal.xcframework"
        self.make_framework(framework, architectures=["arm64", "x86_64"])

        with self.assertRaisesRegex(RuntimeError, "only arm64"):
            cache.verify_xcframework("idevice", framework)


if __name__ == "__main__":
    unittest.main()
