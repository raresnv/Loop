#!/bin/bash
# Exercise the shipping refresh callbacks on macOS with deterministic stores and pumps.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/linx-refresh.XXXXXX")
trap 'rm -rf "$work"' EXIT
source=Loop/Managers/DeviceDataManager.swift
{
  cat Scripts/linx-refresh-tests/Fixtures.swift
  sed -n '/^    private var linxMock/p' "$source"
  for method in processCGMReadingResult checkPumpDataAndLoop refreshLinxData refreshLinxMockPump alignLinxTimer updateLinxForegroundTimer; do
    sed -n "/^    private func $method(/,/^    }$/p" "$source"
  done
  sed -n '/^    func refreshLinxForWatchIfNeeded(/,/^    }$/p' "$source"
  echo '}'
  sed -n '/^final class LinxFileSignals {/,/^}$/p' Loop/Managers/LinxHealthCGMManager.swift
  sed -n '/^private final class LinxMinuteWake:/,/^}$/p' "$source" | sed '/^    private func count(/,/^    }$/c\
    private func count(_ event: String) {}
'
  cat Scripts/linx-refresh-tests/Scenarios.swift
} > "$work/main.swift"
xcrun swiftc -D LINX_F003_WAKE -module-cache-path "$work/cache" "$work/main.swift" -o "$work/check"
"$work/check"
