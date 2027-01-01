#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/loop-live-activity.XXXXXX")
trap 'rm -rf "$work"' EXIT
# Run the shipping Codable implementation on macOS, without ActivityKit or HealthKit.
# ActivityAttributes requires Codable, and LoopKit's trend is an Int-backed enum.
{
    echo 'import Foundation'
    sed -n '/^public enum GlucoseTrend:/,/public var symbol:/p' ../LoopKit/LoopKit/GlucoseKit/GlucoseTrend.swift | sed '$d'
    echo '}'
    echo 'extension GlucoseTrend: Codable {}'
    sed '/^import /d; s/: ActivityAttributes {/: Codable {/' 'Loop/Managers/Live Activity/GlucoseActivityAttributes.swift'
} > "$work/Attributes.swift"
xcrun swiftc -module-cache-path "$work/cache" "$work/Attributes.swift" LoopCore/LiveActivitySettings.swift Scripts/live-activity-tests/main.swift -o "$work/check"
"$work/check"
