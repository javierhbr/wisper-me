#!/usr/bin/env python3
"""Prepare a provisioned CloudKit Mac build; never use CloudKit with ad-hoc signing."""
import datetime
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

CONTAINER = "iCloud.com.javierhbr.wisprm"


def configure(app: Path, profile: Path, output: Path):
    decoded = subprocess.run(["security", "cms", "-D", "-i", str(profile)],
                             check=True, capture_output=True).stdout
    values = plistlib.loads(decoded)
    entitlements = values["Entitlements"]
    info_file = app / "Contents/Info.plist"
    info = plistlib.loads(info_file.read_bytes())
    bundle_id = info["CFBundleIdentifier"]
    identifier = entitlements.get("com.apple.application-identifier", "")
    if "OSX" not in values.get("Platform", []):
        raise ValueError("A macOS provisioning profile is required.")
    team = entitlements.get("com.apple.developer.team-identifier", "")
    if not team or identifier != team + "." + bundle_id:
        raise ValueError("The provisioning profile does not match the Mac bundle identifier.")
    if values["ExpirationDate"] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None):
        raise ValueError("The provisioning profile has expired.")
    if CONTAINER not in entitlements.get("com.apple.developer.icloud-container-identifiers", []):
        raise ValueError("The provisioning profile does not authorize the shared iCloud container.")
    if "CloudKit" not in entitlements.get("com.apple.developer.icloud-services", []):
        raise ValueError("The provisioning profile does not authorize CloudKit.")
    keys = ["com.apple.application-identifier", "com.apple.developer.team-identifier",
            "com.apple.developer.icloud-container-environment"]
    signed = {key: entitlements[key] for key in keys if key in entitlements}
    signed.update({"com.apple.security.device.audio-input": True,
                   "com.apple.developer.icloud-container-identifiers": [CONTAINER],
                   "com.apple.developer.icloud-services": ["CloudKit"]})
    if signed.get("com.apple.developer.icloud-container-environment") not in ("Development", "Production"):
        raise ValueError("The provisioning profile must specify its iCloud container environment.")
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(plistlib.dumps(signed))
    shutil.copyfile(profile, app / "Contents/embedded.provisionprofile")
    info["WisprCloudKitEnabled"] = True
    info_file.write_bytes(plistlib.dumps(info))


if __name__ == "__main__":
    configure(*(Path(value) for value in sys.argv[1:]))
