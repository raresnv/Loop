#!/usr/bin/env python3
"""Reject an IPA unless its signed main app is provisioned for Critical Alerts and includes LinX and Dexcom."""
import plistlib
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

ipa, identifier = sys.argv[1:]
key = "com.apple.developer.usernotifications.critical-alerts"
with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    with zipfile.ZipFile(ipa) as archive:
        archive.extractall(root)
    apps = list((root / "Payload").glob("*.app"))
    assert len(apps) == 1, "Expected one main app"
    app = apps[0]
    info = plistlib.loads((app / "Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == identifier, "Unexpected app identifier"
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    signature = subprocess.check_output(["codesign", "-d", "--entitlements", ":-", str(app)])
    entitlements = plistlib.loads(signature[signature.index(b"<?xml"):])
    profile = plistlib.loads(subprocess.check_output([
        "security", "cms", "-D", "-i", str(app / "embedded.mobileprovision")
    ]))
    assert entitlements.get(key) is True, "Critical Alerts absent from signature"
    assert profile["Entitlements"].get(key) is True, "Critical Alerts absent from profile"
    assert profile["Entitlements"]["application-identifier"] == entitlements["application-identifier"]
    assert entitlements["application-identifier"].endswith("." + identifier)
    print(f"Verified {identifier} {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}): signed Critical Alerts enabled")

    binary = (app / info["CFBundleExecutable"]).read_bytes()
    assert b"LinxHealthCGMManager" in binary and b"LinX Direct" in binary, "Missing LinX manager"
    assert b"linx-debug-simulator" not in binary, "LinX simulator present in device build"
    assert "com.loopkit.background-task.linx-direct.app-refresh" in info["BGTaskSchedulerPermittedIdentifiers"]
    assert {"fetch", "bluetooth-central"}.issubset(info["UIBackgroundModes"])
    plugins = []
    for path in (app / "Frameworks").glob("*.framework/Info.plist"):
        plugin = plistlib.loads(path.read_bytes())
        cgm = plugin.get("com.loopkit.Loop.CGMManagerIdentifier")
        if cgm:
            assert (path.parent / plugin["CFBundleExecutable"]).is_file(), f"Missing plugin binary for {cgm}"
            plugins.append(cgm)
    for cgm in ("DexG5Transmitter", "DexG6Transmitter", "G7CGMManager", "DexShareClient"):
        assert plugins.count(cgm) == 1, f"Expected exactly one {cgm} plugin"
    print("Verified signed app contains LinX Direct and Dexcom G5, G6, G7 and Share")
