#!/bin/bash
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
probe_root="$(mktemp -d "${TMPDIR:-/tmp}/loop-startup-probe.XXXXXX")"
app="$probe_root/StartupProbe.app"
mkdir -p "$app"
python3 - "$repo_root" "$probe_root" <<'PY'
import sys, pathlib, plistlib
repo, work = map(pathlib.Path,sys.argv[1:])
s=(repo/'Loop/View Controllers/StatusTableViewController.swift').read_text()
a=s.index('    private var urgentAlarmHeader:')
b=s.index('    override func viewDidLoad()',a)
header=s[a:b]
header=header.replace('        super.viewDidLayoutSubviews()','''        layoutPasses += 1
        if layoutPasses > 250 {
            finish("FAIL: alarm header causes repeated layout (over 250 passes)", code: 2)
        }
        super.viewDidLayoutSubviews()''')
program='''import UIKit
import SwiftUI
import Combine

func finish(_ message: String, code: Int32 = 0) {
    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("probe-result.txt")
    try! message.write(to: url, atomically: true, encoding: .utf8)
    NSLog("%@", message)
    exit(code)
}

final class ProbeController: UITableViewController {
    var layoutPasses = 0
    private var cancellables = Set<AnyCancellable>()
HEADER
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        configureUrgentAlarmHeader()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            guard view.window != nil else { finish("FAIL: window is not visible", code: 2); return }
            guard !UrgentLowGlucoseNotifier.shared.isAlarmActive else { finish("FAIL: unexpected initial alarm", code: 2); return }
            NSLog("PROBE: inactive startup is responsive after %d layouts", layoutPasses)
            UrgentLowGlucoseNotifier.shared.update(milligramsPerDeciliter: 50, date: Date())
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                guard tableView.tableHeaderView != nil else { finish("FAIL: active alarm has no header", code: 2); return }
                UrgentLowGlucoseNotifier.shared.acknowledge()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                    guard tableView.tableHeaderView == nil else { finish("FAIL: stopped alarm header remains", code: 2); return }
                    finish("PASS: native UIKit startup, active Stop banner and stopped layout are responsive (layouts=\\(layoutPasses))")
                }
            }
        }
    }
}

@main
final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = ProbeController(style: .plain)
        self.window = window
        window.makeKeyAndVisible()
        return true
    }
}
'''.replace('HEADER',header)
(work/'StartupProbe.swift').write_text(program)
info=dict(CFBundleIdentifier='com.loopkit.startupProbe',CFBundleExecutable='StartupProbe',CFBundleName='StartupProbe',CFBundlePackageType='APPL',CFBundleVersion='1',CFBundleShortVersionString='1.0',MinimumOSVersion='18.0',LSRequiresIPhoneOS=True,UIDeviceFamily=[1])
with (work/'StartupProbe.app/Info.plist').open('wb') as f: plistlib.dump(info,f)
PY
source_root="$repo_root/Loop/Managers/Alerts"
cp "$source_root/UrgentLowGlucoseAlarm.wav" "$app/"
xcrun swiftc -parse-as-library -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -target "$(uname -m)-apple-ios18.0-simulator" -module-cache-path "$probe_root/cache" \
  "$source_root/UrgentLowGlucosePolicy.swift" "$source_root/UrgentLowGlucoseNotifier.swift" \
  "$source_root/UrgentLowGlucosePlaybackRecovery.swift" "$source_root/UrgentLowGlucoseVolumeOverride.swift" \
  "$source_root/UrgentLowGlucoseAlarmSound.swift" "$source_root/UrgentLowGlucoseSettingsSection.swift" \
  "$probe_root/StartupProbe.swift" -o "$app/StartupProbe"
codesign --force --sign - "$app"
xcrun simctl list runtimes --json > "$probe_root/runtimes.json"
xcrun simctl list devicetypes --json > "$probe_root/types.json"
runtime_id=$(python3 -c 'import json,sys; print([r["identifier"] for r in json.load(open(sys.argv[1]))["runtimes"] if r.get("isAvailable") and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")][-1])' "$probe_root/runtimes.json")
device_type=$(python3 -c 'import json,sys; print([r["identifier"] for r in json.load(open(sys.argv[1]))["devicetypes"] if r["name"].startswith("iPhone")][-1])' "$probe_root/types.json")
probe_device=$(xcrun simctl create "Loop startup regression" "$device_type" "$runtime_id")
trap 'xcrun simctl shutdown "$probe_device" >/dev/null 2>&1 || true; xcrun simctl delete "$probe_device" >/dev/null 2>&1 || true; rm -rf "$probe_root"' EXIT
xcrun simctl boot "$probe_device"
xcrun simctl bootstatus "$probe_device" -b
xcrun simctl install "$probe_device" "$app"
xcrun simctl launch "$probe_device" com.loopkit.startupProbe
container=$(xcrun simctl get_app_container "$probe_device" com.loopkit.startupProbe data)
for attempt in $(seq 1 30); do
  if [[ -f "$container/Documents/probe-result.txt" ]]; then
    cat "$container/Documents/probe-result.txt"
    if head -c 4 "$container/Documents/probe-result.txt" | rg -q '^PASS'; then exit 0; else exit 1; fi
  fi
  sleep 1
done
xcrun simctl spawn "$probe_device" log show --last 1m --style compact --predicate 'process == "StartupProbe"' | tail -35
printf '\nFAIL: startup probe did not finish in 30 seconds\n'
exit 1
