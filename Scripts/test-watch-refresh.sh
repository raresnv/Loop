#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/loop-watch-refresh.XXXXXX")
trap 'rm -rf "$work"' EXIT
{
cat <<'SWIFT'
import Foundation
struct WatchContextRequestUserInfo {}
enum Failure: Error { case unavailable }
struct Context {}
final class WCSession {
    static let `default` = WCSession()
    var online = false
    var sends = 0
    var reply: ((Result<Context, Failure>) -> Void)?
    func sendContextRequestMessage(_ info: WatchContextRequestUserInfo, completionHandler: @escaping (Result<Context, Failure>) -> Void) throws {
        guard online else { throw Failure.unavailable }
        sends += 1
        reply = completionHandler
    }
}
final class Manager {
    var updates = 0
    func updateContext(_ context: Context) { updates += 1 }
SWIFT
sed -n '/^    private var contextRequestInFlight/p; /^    func requestContextUpdate(/,/^    }$/p' 'WatchApp Extension/Managers/LoopDataManager.swift'
cat <<'SWIFT'
}
let sut = Manager()
let session = WCSession.default
var completions = 0
var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "PASS" : "FAIL", name)
    if !ok { failures += 1 }
}
func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.06)) }
sut.requestContextUpdate { completions += 1 }
drain()
check("startup before activation completes the call", completions == 1 && sut.updates == 0)
session.online = true
sut.requestContextUpdate { completions += 1 }
sut.requestContextUpdate()
check("activation and reachability coalesce", session.sends == 1)
session.reply?(.success(Context()))
drain()
check("fresh context delivered on reconnect", sut.updates == 1 && completions == 2)
sut.requestContextUpdate { completions += 1 }
session.reply?(.failure(.unavailable))
drain()
check("transport failure ends request", completions == 3 && sut.updates == 1)
sut.requestContextUpdate()
session.reply?(.success(Context()))
drain()
check("later retry works", sut.updates == 2)
exit(failures == 0 ? 0 : 1)
SWIFT
} > "$work/main.swift"
xcrun swiftc -module-cache-path "$work/cache" "$work/main.swift" -o "$work/check"
"$work/check"
