from pathlib import Path
import json
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from run_ui_smoke import check_result, destination, smoke, temporary_device


def runtime(version, model="iPhone 17 Pro", platform="iOS", available=True):
    return {"version": version, "isAvailable": available, "identifier": "iOS-" + version,
            "platform": platform, "supportedDeviceTypes": [{"name": model, "identifier": "phone"}]}


class SmokeTests(unittest.TestCase):
    def test_latest_compatible_iphone(self):
        candidates = [runtime("18.9"), runtime("18.10"), runtime("20.0", model="iPad"),
                      runtime("21.0", available=False), runtime("22.0", platform="watchOS")]
        self.assertEqual(destination(candidates), ("phone", "iOS-18.10"))
        with self.assertRaises(RuntimeError):
            destination([runtime("17.5"), runtime("18.3", model="iPad")])

    @patch("run_ui_smoke.run")
    def test_device_requires_own_name_and_id(self, run):
        device = "92FD88D0-4C27-4E20-B10E-1304532DE210"
        for value in ("booted", "all", "", device):
            run.reset_mock()
            run.side_effect = [value, json.dumps({"devices": {"runtime": [{"name": "old", "udid": device}]}})]
            with self.assertRaises((ValueError, RuntimeError)), temporary_device("phone", "runtime"):
                self.fail("Существующее устройство не должно использоваться")
            self.assertTrue(all(call.args[2] in ("create", "list") for call in run.call_args_list))

    @patch("run_ui_smoke.uuid.uuid4", return_value="token")
    @patch("run_ui_smoke.run")
    def test_delete_own_device_on_failure(self, run, _):
        device = "92FD88D0-4C27-4E20-B10E-1304532DE210"
        info = {"devices": {"runtime": [{"name": "MoneyTalks Smoke token", "udid": device}]}}
        for booted in (True, False):
            run.reset_mock()
            run.side_effect = [device, json.dumps(info), None if booted else subprocess.TimeoutExpired("boot", 90),
                               None, None]
            with self.assertRaises(subprocess.SubprocessError), temporary_device("phone", "runtime") as identifier:
                self.assertEqual(identifier, device)
                raise subprocess.CalledProcessError(1, ["test"])
            self.assertEqual([call.args[2:] for call in run.call_args_list[-2:]],
                             [("shutdown", device), ("delete", device)])

    @patch("run_ui_smoke.uuid.uuid4", return_value="token")
    @patch("run_ui_smoke.run")
    def test_timeout_checks_ownership_again_before_cleanup(self, run, _):
        device = "92FD88D0-4C27-4E20-B10E-1304532DE210"
        for name, delete in [("MoneyTalks Smoke token", True), ("other", False)]:
            run.reset_mock()
            info = {"devices": {"runtime": [{"name": name, "udid": device}]}}
            run.side_effect = [device, subprocess.TimeoutExpired("list", 60), json.dumps(info), None]
            with self.assertRaises(subprocess.TimeoutExpired), temporary_device("phone", "runtime"):
                self.fail("После таймаута не запускаем тест")
            steps = [call.args[2] for call in run.call_args_list]
            self.assertEqual(steps, ["create", "list", "list"] + (["delete"] if delete else []))
            if delete:
                self.assertEqual(run.call_args.args[3], device)

    @patch("run_ui_smoke.run")
    def test_preserve_existing_results(self, run):
        with tempfile.TemporaryDirectory() as work:
            result = Path(work) / "Smoke.xcresult"
            result.mkdir()
            with self.assertRaises(ValueError):
                smoke(Path(work), result)
            run.assert_not_called()
            self.assertTrue(result.exists())

    def test_skip_and_empty_are_not_success(self):
        result = {"result": "Passed", "passedTests": 1, "totalTestCount": 1}
        check_result(result)
        for override in ({"result": "Failed"}, {"passedTests": 0}, {"totalTestCount": 0}, {"totalTestCount": 2}):
            with self.assertRaises(RuntimeError):
                check_result({**result, **override})
