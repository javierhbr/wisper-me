import datetime
import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("cloud_signing", Path(__file__).resolve().parents[1] / "scripts/configure-cloud-signing.py")
cloud = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cloud)


class CloudSigningTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.app = self.root / "wisprM.app"
        (self.app / "Contents").mkdir(parents=True)
        self.info = self.app / "Contents/Info.plist"
        self.info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.wisprm.desktop", "WisprCloudKitEnabled": False}))
        self.profile = self.root / "mac.provisionprofile"
        self.profile.write_bytes(b"signed profile fixture")
        self.output = self.root / "entitlements.plist"
        self.values = {"Platform": ["OSX"], "ExpirationDate": datetime.datetime(2099, 1, 1), "Entitlements": {
            "com.apple.application-identifier": "TEAM.com.wisprm.desktop",
            "com.apple.developer.team-identifier": "TEAM",
            "com.apple.developer.icloud-container-identifiers": [cloud.CONTAINER],
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-environment": "Development"}}

    def configure(self):
        with patch.object(cloud.subprocess, "run") as run:
            run.return_value.stdout = plistlib.dumps(self.values)
            cloud.configure(self.app, self.profile, self.output)

    def testValidMacProfileEnablesCloudAndEmbedsProfile(self):
        self.configure()
        self.assertTrue(plistlib.loads(self.info.read_bytes())["WisprCloudKitEnabled"])
        self.assertEqual((self.app / "Contents/embedded.provisionprofile").read_bytes(), self.profile.read_bytes())
        signed = plistlib.loads(self.output.read_bytes())
        self.assertEqual(signed["com.apple.developer.icloud-container-identifiers"], [cloud.CONTAINER])
        self.assertTrue(signed["com.apple.security.device.audio-input"])

    def testInvalidProfilesLeaveCloudDisabledAndDoNotEmbedAnything(self):
        variants = [
            ("platform", lambda value: value.update(Platform=["iOS"])),
            ("expired", lambda value: value.update(ExpirationDate=datetime.datetime(2000, 1, 1))),
            ("wrong_app", lambda value: value["Entitlements"].update({"com.apple.application-identifier": "TEAM.other.com.wisprm.desktop"})),
            ("container", lambda value: value["Entitlements"].update({"com.apple.developer.icloud-container-identifiers": []})),
            ("service", lambda value: value["Entitlements"].update({"com.apple.developer.icloud-services": []})),
            ("environment", lambda value: value["Entitlements"].pop("com.apple.developer.icloud-container-environment"))]
        original = plistlib.dumps(self.values)
        for name, change in variants:
            with self.subTest(name=name):
                self.values = plistlib.loads(original); change(self.values)
                with self.assertRaises(ValueError): self.configure()
                self.assertFalse(plistlib.loads(self.info.read_bytes())["WisprCloudKitEnabled"])
                self.assertFalse(self.output.exists())
                self.assertFalse((self.app / "Contents/embedded.provisionprofile").exists())


if __name__ == "__main__": unittest.main()
