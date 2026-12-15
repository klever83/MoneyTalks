import plistlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from check_privacy import check


class PrivacyTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.app = Path(temporary.name) / "MoneyTalks.app"
        self.app.mkdir()
        self.path = self.app / "PrivacyInfo.xcprivacy"
        self.source = Path(__file__).resolve().parents[1] / "MoneyTalks" / self.path.name

    def test_bundled_manifest(self):
        self.path.write_bytes(self.source.read_bytes())
        check(self.app)
        self.path.write_bytes(plistlib.dumps(plistlib.loads(self.source.read_bytes()), fmt=plistlib.FMT_BINARY))
        check(self.app)

    def test_dependency_does_not_replace_app_manifest(self):
        nested = self.app / "GRDB_GRDB.bundle"
        nested.mkdir()
        (nested / self.path.name).write_bytes(self.source.read_bytes())
        with self.assertRaises(ValueError):
            check(self.app)

    def test_invalid_plist(self):
        for data in (b"", b"not a plist", b"<?xml version='1.0'?><plist>", plistlib.dumps([])):
            with self.subTest(data=data), self.assertRaises(ValueError):
                self.path.write_bytes(data)
                check(self.app)

    def test_inbox_and_explicit_file_access(self):
        for reason in ("C617.1", "3B52.1"):
            with self.subTest(reason=reason):
                data = plistlib.loads(self.source.read_bytes())
                files = next(item for item in data["NSPrivacyAccessedAPITypes"]
                             if item["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryFileTimestamp")
                files["NSPrivacyAccessedAPITypeReasons"].remove(reason)
                self.path.write_bytes(plistlib.dumps(data))
                with self.assertRaises(ValueError):
                    check(self.app)

    def test_missing_or_changed_declaration(self):
        for key, value in (
            ("NSPrivacyTracking", True),
            ("NSPrivacyTracking", 0),
            ("NSPrivacyTrackingDomains", ["example.org"]),
            ("NSPrivacyCollectedDataTypes", [{}]),
            ("NSPrivacyAccessedAPITypes", []),
            ("NSPrivacyAccessedAPIType", "NSPrivacyAccessedAPICategoryDiskSpace"),
            ("NSPrivacyAccessedAPITypeReasons", []),
            ("NSPrivacyAccessedAPITypeReasons", ["CA92.1", "C617.1"]),
        ):
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                data = plistlib.loads(self.source.read_bytes())
                target = data if key in data else data["NSPrivacyAccessedAPITypes"][0]
                target[key] = value
                self.path.write_bytes(plistlib.dumps(data))
                check(self.app)
