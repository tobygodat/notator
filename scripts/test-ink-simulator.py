#!/usr/bin/env python3
"""Run the Notator ink tests headlessly in a dedicated, simulator-only app."""
import fcntl
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "ios"
BUILD = IOS / "build/InkSimulator"
NAME = "Notator Ink Lab"
MODEL = "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-12-9-inch-6th-generation-16GB"


def device_id():
    inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "--json"]))
    runtimes = [
        runtime for runtime in inventory["runtimes"]
        if runtime["isAvailable"] and runtime["platform"] == "iOS"
        and any(model["identifier"] == MODEL for model in runtime["supportedDeviceTypes"])
    ]
    if not runtimes:
        raise SystemExit("Install an iOS Simulator runtime supporting iPad Pro 12.9-inch (6th generation).")
    latest = max(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"]
    for device in inventory["devices"].get(latest, []):
        if device["name"] == NAME and device["deviceTypeIdentifier"] == MODEL and device["isAvailable"]:
            return device["udid"]
    return subprocess.check_output(["xcrun", "simctl", "create", NAME, MODEL, latest], text=True).strip()


def run():
    udid = device_id()
    print(f"Running on {NAME} ({udid})", flush=True)
    subprocess.run([ROOT / "scripts/build-rust-ios.sh", "--sim-only", "--no-sync"], check=True, cwd=ROOT)
    for name in ("Tests", "Sources", "PrivacyInfo.xcprivacy", "project.yml", "ink-simulator.yml"):
        link = BUILD / name
        if not link.is_symlink():
            link.symlink_to(IOS / name)
        elif link.resolve() != (IOS / name).resolve():
            raise SystemExit(f"Unexpected simulator source link: {link}")
    shutil.copytree(IOS / "Assets.xcassets", BUILD / "Assets.xcassets", dirs_exist_ok=True)
    vendor = BUILD / "Vendor"
    vendor.mkdir(exist_ok=True)
    shutil.copyfile(ROOT / "target/aarch64-apple-ios-sim/release/libnotator_core.a", vendor / "libnotator_core.a")
    info = plistlib.loads((IOS / "Info.plist").read_bytes())
    info.pop("UIDeviceFamily", None)  # Xcode sets this from TARGETED_DEVICE_FAMILY.
    info.update(CFBundleIdentifier="$(PRODUCT_BUNDLE_IDENTIFIER)", CFBundleDisplayName=NAME)
    (BUILD / "Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["xcodegen", "generate", "--spec", "ink-simulator.yml"], cwd=BUILD, check=True)
    output = Path(tempfile.mkdtemp(prefix="run-", dir=BUILD))
    print(f"Test results in {output}", flush=True)
    results = output / "Ink.xcresult"
    subprocess.run([
        "xcodebuild", "test", "-quiet", "-project", "NotatorInkSimulator.xcodeproj",
        "-scheme", "InkSimulator", "-sdk", "iphonesimulator",
        "-destination", f"platform=iOS Simulator,id={udid}",
        "-derivedDataPath", "DerivedData", "-resultBundlePath", results,
        "-parallel-testing-enabled", "NO", "ENABLE_CODE_COVERAGE=NO",
        *[f"-only-testing:NotatorAppTests/{test}" for test in (
            "HandwritingReplayTests", "PredictionTests", "HandwritingTests", "InkSimulatorTests",
            "PDFRendererRegressionTests/testHandwritingReplayThroughCanvasAtBothRefreshRates",
            "PDFRendererRegressionTests/testStopHandwritingReplayMidStrokeRestoresExistingInk",
        )],
    ], cwd=BUILD, check=True)
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", results]
    ))
    devices = summary["devicesAndConfigurations"]
    if len(devices) != 1 or devices[0]["device"]["deviceId"] != udid or summary["skippedTests"]:
        raise SystemExit("Ink tests ran on an unexpected simulator or skipped a check.")
    print(f"{summary['passedTests']} tests passed on {NAME}")
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", results,
                    "--output-path", output / "attachments"], check=True, stdout=subprocess.DEVNULL)
    for test in json.loads((output / "attachments/manifest.json").read_text()):
        for attachment in test["attachments"]:
            name = attachment["suggestedHumanReadableName"].split("_")[0]
            if name == "TipTracking":
                shutil.copyfile(output / "attachments" / attachment["exportedFileName"], output / "tracking.json")
            if name.startswith("Replay-"):
                ext = ".json" if name.endswith("-report") else ".png"
                shutil.copyfile(output / "attachments" / attachment["exportedFileName"], output / (name + ext))
    for tool in ("pen", "pencil"):
        report = json.loads((output / f"Replay-{tool}-report.json").read_text())
        if not (output / f"Replay-{tool}.png").is_file():
            raise SystemExit(f"Missing {tool} render")
        print(f"{tool}: {report['handwriting']['samples']} points, {report['validationFailures']} validation failures")
    tracking = json.loads((output / "tracking.json").read_text())
    print(f"Tip gap p95 (screen points): Pen {tracking['pen']:.4f}, Pencil {tracking['pencil']:.4f}")
    print(f"Passed. Reports and Metal renders in {output}")
    print(f"Combined p95: {tracking['pen'] + tracking['pencil']:.6f}")


if __name__ == "__main__":
    BUILD.mkdir(parents=True, exist_ok=True)
    # Serialize access to the same simulator across concurrent worktrees.
    with (Path.home() / "Library/Caches/notator-ink-simulator.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        run()
