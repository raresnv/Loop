# Below-60 glucose alerts

## Black-screen startup correction — 6 December 2026

After installing build 64, the user reported Loop remaining on a black screen
instead of returning to the iPhone Home Screen. The new Home-screen banner's
`viewDidLayoutSubviews` callback called `updateUrgentAlarmHeader`, which assigned
`tableHeaderView = nil` even when no banner was installed. UITableView invalidates
layout on that assignment, causing another callback and repeated invalidation.

An isolated native UIKit simulator app executes the production banner-controller
methods and the actual notifier, SwiftUI banner and audio components. It uses its
own app container, with no glucose store, dosing engine or real patient data.
[The failing reproduction](https://github.com/raresnv/LoopWorkspace/actions/runs/47657220334),
job `146106334148`, detected more than 250 layout passes and did not complete the
startup/active/stopped sequence. Build 64 should be rolled back to working build
62 until the corrected release is installed; keep the app installed to retain data.

The fix in Loop `0b8c5090` removes the header only when that exact banner view is
currently installed. Idle layout becomes a no-op, and Stop removes the banner
once. Alert thresholds, acknowledgement timing and audio behavior are unchanged.

[The native regression passed after the fix](https://github.com/raresnv/LoopWorkspace/actions/runs/47658674452),
job `146110947088`: startup, the active Stop banner and stopped layout remained
responsive with **5 layout passes**. All 107 policy/alarm/playback/volume checks
also pass. This isolated UIKit test is now required before every normal Release
archive. It does not substitute for launching the full app on the affected iPhone.
No replacement will upload when this native regression fails.

Internal-only release mode avoids submitting another external beta review while
older build 62 remains waiting for review. After processing, the workflow reads
the exported IPA's actual version/build and verifies readiness and existing-group
membership through Apple's API. It does not add testers, change permissions,
expire older builds or withdraw their reviews.

### Startup-fix release: Loop 3.14.15 (65)

- [Release pipeline](https://github.com/raresnv/LoopWorkspace/actions/runs/47658674452)
  passed, including native UIKit regression job `146110947088` and signed build
  job `146112964488`. The native gate tested Loop
  `0b8c50907da8c7257ad1d9bb0c4241d59ee8540a` and completed with 5 layout passes.
- The archive checkout used the same Loop commit and workspace
  `6235f3377ba657b705b779a5124f02cb9583908b`. Workflow-head metadata remains
  `7ea6637`; the later workspace commit only updated the release notes before the
  archive job checked out the branch. All 107 checks passed again before archive.
- The exported IPA was verified as **3.14.15 (65)** with Critical Alerts in its
  signature and provisioning profile at 14:23 UTC on 6 December 2026. Upload
  completed at 14:26 UTC, Apple processing at 14:40 UTC and internal distribution
  at 14:40 UTC. No external review was submitted for this hotfix.
- The final read-only API check verified build
  `2c1dfe19-d7f9-491a-a7f9-d9d6e49ee35a` as **VALID**, **IN_BETA_TESTING**, and
  included in the existing **Internal Testers** group, which has access to all
  builds. The external state remains **READY_FOR_BETA_SUBMISSION**. Existing build
  62's **WAITING_FOR_REVIEW** status was not changed.
- Install build 65 over the existing app and confirm that Home opens. Then start
  **Play Continuous Test Alarm (Loud)** from Alert Management → Urgent Low Glucose
  and verify the alarm and Stop control. Native component verification passed;
  launching the full app on the affected iPhone still requires this user check.
- PR #1 remains a draft pending the affected-device launch check and explicit
  approval to promote the implementation to main. No default branch was updated.

## Release-version correction — 6 December 2026

The affected iPhone reported **3.14.15 (62)** and **Play Test Alert (Loud)**,
with one notification sound and no Stop button. This was the notification-only
implementation, not a failed continuous player. The automatic main-branch run
[47623812254](https://github.com/raresnv/LoopWorkspace/actions/runs/47623812254)
published build 62 from Loop `d47e0c882447b635979dce8ba71f1c86d744de90`.
The later continuous-alarm build 63 was published under the lower marketing
version **3.14.13**, leaving a release-version mismatch for the installed app.

The replacement workspace incorporates the current main branch's **3.14.15**
version and all its dependency pins and workspace updates, keeps the continuous
Loop implementation, and sets a minimum release build number of **64**. The alarm
release changes the Loop submodule pin and Fastlane's build floor and release
notes. The workspace also provides a read-only check of existing internal
TestFlight access, without rebuilding or changing testers. The alarm port does
not alter glucose or insulin-dosing source code. This avoids relabeling the older
workspace while discarding updates already present in the user's build 62.

[LoopWorkspace PR #1](https://github.com/raresnv/LoopWorkspace/pull/1) prepares the
same implementation for automatic main-branch releases. It remains unmerged until
explicit approval to update main. Publishing a feature-branch build alone does
not change the source used by future scheduled main-branch builds.

### Corrected release: Loop 3.14.15 (64)

- [Signed release run](https://github.com/raresnv/LoopWorkspace/actions/runs/47652870312),
  build job `146093057713`, used workspace
  `76624bc39c2473f160cdf3479dfdcdac0f93e62c` and Loop
  `b2ca082fcf2c618091442edbb5312a7445721f8f` (same app code as build 63).
- All 107 tests passed again: 44 notifier/policy tests in each configuration and
  19 playback/volume tests. The full Release archive passed. The exported IPA was
  verified as **3.14.15 (64)** with Critical Alerts in its signature and profile.
- On 6 December 2026, signing verification completed at 13:14 UTC, upload at
  13:17 UTC and Apple processing at 13:32 UTC. The final external-distribution
  step failed because another build in this version was already in beta review;
  this was not an archive, signing or processing failure.
- [Read-only Apple API verification](https://github.com/raresnv/LoopWorkspace/actions/runs/47655958380),
  job `146102280954`, succeeded at 13:36 UTC. Build
  `4bc3ceaa-9d5c-43bc-9502-cdb65c5f8084` is **VALID**, its internal state is
  **IN_BETA_TESTING**, and the existing **Internal Testers** group contains it
  with access to all builds. No testers or group permissions were changed.
- The external state remains **READY_FOR_BETA_SUBMISSION**. The blocking older
  build **3.14.15 (62)** is **WAITING_FOR_REVIEW**; it was not expired or withdrawn.
  Internal testers can install build 64 independently of that external review.
- Apple's delivery email listed Mac/Apple Vision Pro HealthKit-compatibility
  warnings (ITMS-90863/ITMS-90984) and stated that delivery succeeded. HealthKit's
  device requirement was preserved. No iPhone validation failure was reported.
- After updating from build 62, confirm **3.14.15 (64)** and the new **Play
  Continuous Test Alarm (Loud)** label. Starting it should show the active-alarm
  panel and **Stop Test Alarm**. Repeat the one-minute, zero-media-volume test
  and verify Stop restores the previous volume. Physical-device checks remain.

## Maximum media volume and playback recovery — 6 December 2026

Ported the maximum-volume behavior confirmed by the user in LoopFollow build 11.
Real urgent-low alarms and the continuous test request 100% system media volume,
verify the observed output volume, and restore the previous volume on Stop or
Mute. Recovery preserves the original volume snapshot. Stop cancels queued
volume checks and playback recovery. The in-app Mute Alerts setting still applies.

The player now checks actual playback and retries after session loss, including
when iOS never delivers an interruption-ended event. Playback and volume issues
reach the active-alarm UI without waiting for another glucose reading. The same
production recovery and volume controllers and regression cases are used in both
apps. Loop has no ordinary-alarm media-volume override requiring snapshot handoff.
No glucose, insulin dosing, threshold or five-minute acknowledgement logic changes.

AVAudioSession.outputVolume is read-only. The MPVolumeView/UISlider request is
verified against actual output volume (at least 98%), with three bounded attempts
and a visible manual-volume instruction if refused. iOS and the current output
route can limit or reject the request; physical-iPhone testing remains necessary.
No private system-volume setter or silent audio keepalive is used.

After updating, set media volume to zero and start **Play Continuous Test Alarm
(Loud)** in Alert Management → Urgent Low Glucose. Confirm maximum volume and at
least one minute of repeating sound, then press Stop and confirm zero volume is
restored. Repeat from a nonzero starting volume, with Mute Alerts, phone lock,
Silent Mode, Sleep Focus and the intended Bluetooth/headphone route. System logs
use the `UrgentLowAudio` prefix; verified volume has its own actual-value entry.

### Maximum-volume release: Loop 3.14.13 (63)

- Loop source: `d8d80656a63507cde1b8ebbc2fa7fbf6c50307c3`; release workspace:
  `e8776a2ad4ebeab48b9c4ded99ee610c56286e4e`.
- [Hosted regression and iPhone-SDK checks](https://github.com/raresnv/Loop/actions/runs/47640138054)
  passed: 44 notifier/policy tests in each build configuration and 19 playback and
  volume-controller tests, for 107 executions. The iOS backend typecheck passed
  with an iOS 16.2 target. The Xcode project passed plist validation locally.
- [Signed TestFlight release](https://github.com/raresnv/LoopWorkspace/actions/runs/47640162520),
  build job `146053026292`, checked out the exact Loop commit above and repeated
  all 107 tests. The full Release archive passed; the exported IPA was verified as
  **3.14.13 (63)** with Critical Alerts in its signature and provisioning profile.
- On 6 December 2026, signing verification completed at 10:58 UTC, Apple upload at
  11:01 UTC, and processing and tester distribution at 11:09 UTC. No external
  tester notification emails were requested (`notify_external_testers: false`).
- The user confirmed the companion LoopFollow build 11 worked before requesting
  this port. Loop's physical-iPhone volume, continuous playback, locked-phone and
  restoration checks still need to be performed after installing build 63.

## Continuous alarm — 5 December 2026

A fresh reading strictly below 60 mg/dL starts a looping app-owned sound alongside
its Critical Alert notification. The alarm stays active through recovery until
explicitly stopped. Use **Stop Alarm (5 min)** on Home, in urgent-low settings, or
as an expanded notification action. Opening or dismissing a notification does not
acknowledge the alarm. Old notification actions cannot stop a later episode.

Stop starts a five-minute pause measured from acknowledgement. Only a new, fresh
low reading after that pause can restart the alarm. Recovery does not shorten the
pause. Active episodes and acknowledgement pauses persist across launches; an
unacknowledged alarm resumes after app settings are loaded. Mute silences active
playback; unmuting can resume it. Disabling the feature cancels playback. The
separate continuous test has its own Stop action and does not change glucose,
insulin, alarm history, or the real alarm's acknowledgement pause.

The continuous player uses media volume and the current output route, including
headphones/Bluetooth. It uses AVAudioPlayer's indefinite loop and the existing
audio background mode. It attempts to resume after an ended interruption, audio
route change, media-services reset or foregrounding when still requested. It
cannot guarantee sound while iOS interrupts/suspends/terminates the app, after
force-quit, at zero media volume, or without incoming sensor data for a new alarm.
The separately delivered Critical Alert notification retains its own sound and
permission requirements. This feature does not use a silent audio keepalive.

Physical-iPhone checks before relying on this build:

1. Raise media volume; select the intended audio output. Start **Play Continuous
   Test Alarm (Loud)** in urgent-low settings. Confirm it continues through
   multiple repetitions with the phone locked, Silent Mode and Sleep Focus on.
2. Expand the notification and press **Stop Test Alarm**; confirm sound stops.
   Repeat and stop from Home and from settings. Test the desired Bluetooth route.
3. Test an incoming call and return to the app; check interruption/resumption.
   Repeat with Mute enabled and with the feature disabled while sounding.
4. Observe a real low without injecting glucose into the dosing app: recovery
   should leave the alarm active until Stop. After Stop, confirm no restart before
   five minutes and restart only on a fresh new low reading after the pause.

Implementation verification before release:

- 41 behavioral tests pass with each of the standard and Critical Alert flags
  in each app (164 executions total), using fake sound and notification delivery.
- The actual notifier, policy and AVAudioPlayer implementation typecheck against
  the iPhoneOS SDK for arm64/iOS 16.2. Project files, Ruby release scripts and
  whitespace checks pass.
- Local full app builds are blocked by sandboxed Xcode workspace services
  (`is not a workspace file`); direct SwiftUI typechecking is blocked by its
  macro plugin sandbox. Full Release archives and production signing passed through the existing
  GitHub TestFlight workflows for both apps; see the release results below.
- No physical-iPhone audible test has been performed by this implementation.

### Continuous-alarm TestFlight release

- Loop **3.14.13 (61)** was built by
  [GitHub run 47531314956](https://github.com/raresnv/LoopWorkspace/actions/runs/47531314956)
  from workspace `09a0f6d`, pinning Loop `6f1210f9`. The full Release archive
  passed. The exported IPA's code signature and provisioning profile both contain
  Critical Alerts. Upload completed at 14:53 UTC on 5 December; processing and
  distribution completed at 15:01 UTC.
- App Store Connect shows **Approved** and **Testing** in Internal Testers.
  [Build 61 in App Store Connect](https://appstoreconnect.apple.com/teams/24bb299b-1637-46dc-a1c0-acbde89e9955/apps/6807124662/testflight/ios/b1e7a16a-415c-4585-8299-0e45a032e542).
- Companion LoopFollow **8.0.0 (9)** is also approved and Testing, from
  [run 47531292133](https://github.com/raresnv/LoopFollow/actions/runs/47531292133).
- Neither iPhone app was installed or tested audibly by the agent. Update from
  TestFlight and use the continuous test and physical-device checklist above.

### Scheduled releases from main

The 13 December 2026 scheduled build 66 used Loop `d47e0c88`, which only had
the notification-based alert. The 20 December promotion brings the build 65
continuous alarm and startup fix into `raresnv/Loop` on `main`. Scheduled
releases use the exact Loop commit recorded in `raresnv/LoopWorkspace` on
`main`. Moving a Loop branch alone does not update that reference.

When an upstream release changes the Loop submodule, merge the new Loop code
with the custom source and update the workspace reference after testing.
The startup check requires the build 65 fix in the pinned Loop history.

Current behavior supersedes the notification-only recovery behavior described
in the original implementation notes below. No dosing or glucose-storage code
has been changed.


The Urgent Low Glucose section in Alert Management enables a local alert for a
fresh sensor reading **strictly below 60 mg/dL** (about 3.3 mmol/L). The default is
on. The alert does not change glucose data, predictions, safety limits, or dosing.

Only the newest received reading is considered. Readings more than five minutes
old, future-dated readings, manual/display-only samples, non-finite values, and
nonpositive values do not trigger an alert. Historical/out-of-order readings and
duplicate timestamps cannot retrigger it. There are no predicted or scheduled
future glucose alarms in this feature.

New low notifications retain their five-minute repeat limit. Once continuous
playback is active, recovery does not clear or stop the alarm; explicit Stop is
required and starts its own five-minute acknowledgement pause. Duplicate suppression
and the repeat limit persist across app launches. Scheduling failures and denied
notification permission remain retryable on another evaluation. A delayed
authorization callback is discarded if a newer reading has recovered or the
feature has been disabled. No notification is posted once its reading is stale.

The app's Mute Alerts setting silences this alarm too. Ordinary CGM alarms remain
independent. Keep them enabled while testing this addition.

## Signing and permission

Standard builds use a normal sound and Time Sensitive interruption level. They
**cannot guarantee sound through Silent Mode or Focus**. No signing capabilities
are added to standard builds.

For genuine Critical Alerts:

1. Obtain Apple's Critical Alerts entitlement for the Apple Developer team and
   the main app identifier being signed. A different app or developer team's
   entitlement is insufficient. Approval cannot be granted by changing code.
2. Enable the approved capability and refresh the provisioning profile.
3. In the repository root, run:

   ```sh
   python3 Scripts/configure-critical-alerts.py enable
   ```

   This creates ignored local entitlement/config files, preserving all existing
   entitlements. The additional entitlement applies to the main app only, not to
   its watch app, widgets, or frameworks. The normal Xcode/GitHub build can then
   be used, provided these local files are present in the build checkout. For a
   GitHub build, run this command in the workflow **after checkout and before
   signing/building**; it must run in the Loop submodule directory. Do not commit
   generated signing overrides or assume a local override is uploaded to GitHub.
4. Rebuild/install, open Alert Management → Urgent Low Glucose, and tap Enable
   Alert Permissions. Accept iOS's Critical Alerts permission. Existing users
   also need this step; prior ordinary-notification permission is insufficient.
5. Check that the status says Enabled. Use Play Test Alert (Loud), then verify
   actual notification delivery on a physical iPhone with Silent Mode and Sleep
   Focus enabled and the phone locked. Test notifications do not inject glucose
   or change insulin settings.

If critical permission is disabled, delivery falls back to a standard
notification. The status screen reports that limitation. Apple approval and an
enabled iPhone permission are both required for bypassing Silent Mode/Focus.

To return to standard signing:

```sh
python3 Scripts/configure-critical-alerts.py disable
```

## Apple entitlement request — 24 November 2026

Submitted through Apple's Critical Alert Notifications Entitlement Request form
while signed in as the Account Holder for Overtex Core Solutions SRL.

| Field | Submitted value |
| --- | --- |
| Developer team | `WVNWL3N9G8` |
| Main app Bundle ID | `com.WVNWL3N9G8.loopkit.Loop` |
| Request ID | `39545YAAVH` |
| App type | Healthcare |
| Frequency selection | Rarely; event-driven lows, with repeats at most every five minutes during a continuing low |
| Status | Assigned by Apple; capability enabled on 5 December 2026 |
| Companion LoopFollow request | `DF458GPQ9R` for `com.WVNWL3N9G8.LoopFollow` |

The application describes our independently signed open-source build, the
strictly below-60 trigger, freshness and duplicate checks, repeat limit, recovery,
user permissions, mute/disable controls, and standard-notification fallback. It
discloses that the app needs to be running and receiving CGM data and does not
claim to represent the upstream maintainers.

On 5 December 2026, Apple's Capability Requests page showed **Assigned** for
request `39545YAAVH`. Critical Alerts was enabled and saved on
`com.WVNWL3N9G8.loopkit.Loop`. The existing App Store profile was regenerated using
its existing distribution certificate. The downloaded profile and Xcode's refreshed
development profile both contain
`com.apple.developer.usernotifications.critical-alerts = true`. Local Critical
Alerts signing is now enabled for this original checkout.

## Verification

`bash Scripts/test-critical-alerts.sh` compiles the actual notifier and policy
against macOS UserNotifications and tests them with a fake notification center,
clock, and in-memory persistence. It runs both standard and critical build flags.
No real notifications are sent and no glucose or user preferences are changed.

These tests cover threshold/freshness boundaries, invalid values, duplicate and
out-of-order readings, recovery/rearming, persistence, repeat limits, failed
delivery/retry, revoked permission, mute behavior, asynchronous callback races,
and isolated test notifications. They do not prove iPhone background execution,
CGM delivery, audible playback, or successful production signing.

Loop must still be running/receiving CGM data to detect new lows. A terminated
app or disconnected sensor cannot generate a new sensor-triggered alert. Test on
a physical iPhone before relying on it.

## Verification in the original project — 24 November 2026

The changes from prepared commit `5b093a01` have been applied to
`/Users/raresn/Development/loop-dexcom/LoopWorkspace/Loop`. All 13 transferred
files matched the prepared commit before this verification note was updated.
The changes are uncommitted; the original Git revision and existing untracked
`build/` directory were preserved. The prepared checkout remains unchanged.

- All 24 behavioral tests passed in each of the standard and
  `CRITICAL_ALERTS_ENABLED` configurations (48 test executions in this project).
- The actual policy and notifier typechecked against the installed iPhoneOS SDK
  for arm64/iOS 16.2 in both configurations.
- Every added or modified Swift file passed syntax parsing, the Xcode project
  passed property-list validation, and `git diff --check` passed.
- The signing tool passed isolated enable/disable and repeated-enable checks.
  It preserved every original entitlement and refused to overwrite unrelated
  configuration or entitlement files. At that time, no signing overrides were enabled in the
  original project; Apple approval and production signing were unverified. See
  the 5 December update below.
- Full workspace builds were attempted but Xcode rejected the workspace with
  `is not a workspace file` while system services were restricted. A direct
  project build progressed to dependency resolution, then failed because the
  Swift package cache was not writable and `github.com` could not be resolved
  to download missing packages. Neither attempt reached app compilation.
- The settings view's direct iOS typecheck was blocked by
  `sandbox-exec: sandbox_apply: Operation not permitted` when Xcode launched the
  SwiftUI macro plugin. Its UI typecheck is still unverified.

To continue the complete unsigned build from a local terminal with Xcode services
and package downloads available:

```sh
cd /Users/raresn/Development/loop-dexcom/LoopWorkspace
xcodebuild -workspace LoopWorkspace.xcworkspace -scheme Loop \
  -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/loop-critical-alerts-build \
  CODE_SIGNING_ALLOWED=NO build
```

An unsigned build does not validate provisioning or audible delivery. No signed
build was installed and no physical-iPhone audible test was performed. Follow
the signing and permission steps above before verifying Silent Mode/Focus bypass.

## Approval and signing update — 5 December 2026

- Enabled the approved Critical Alerts capability for team `WVNWL3N9G8` and the
  main app Bundle ID. Regenerated the existing App Store profile
  `match AppStore com.WVNWL3N9G8.loopkit.Loop` (profile ID `Y2Q2W8ZH29`, UUID
  `afcf5f58-f524-4627-afc3-c37ae99cfd53`, expires 31 August 2027). No certificate
  was created or revoked.
- Ran `python3 Scripts/configure-critical-alerts.py enable`. The generated,
  ignored files preserve the original entitlements and set
  `CRITICAL_ALERTS_ENABLED`. The ignored `LoopOverride.xcconfig` selects the
  approved team. These local files are not uploaded to GitHub.
- Xcode automatically refreshed the development profile (UUID
  `1d4686f0-eaf8-4a28-92e5-f748ecdab0cb`); its entitlements include Critical Alerts.
- Reran all 24 behavioral tests in each build configuration: 48 executions,
  zero failures.

- Xcode 27.2 fetched the missing dependencies. The **LoopWorkspace** scheme in
  `LoopWorkspace.xcworkspace` successfully built for Any iOS Device (arm64), Debug
  configuration. Use this workspace scheme: the standalone `Loop` scheme does
  not build its external framework dependencies.
- The full build required compatibility fixes, retained as uncommitted changes:
  Loop and LoopKit watchOS deployment targets are now 9.0, since Xcode 27 no
  longer accepts watchOS 6.1/7.1 or armv7k; TrueTime's iOS targets are now 15.0,
  since Xcode 27 no longer accepts iOS 12. Loop's own iOS minimum stays 16.2.
  `FavoriteFoodDetailView` initializes its `State` backing storage directly to
  resolve the current Swift compiler's stored-property initialization error.
  These changes do not alter glucose data or dosing logic.
- Xcode extracted the new alert strings into `Loop/Localizable.xcstrings`.
- The final build log confirms `CRITICAL_ALERTS_ENABLED` and the actual notifier,
  policy, and settings view sources. The resulting `Loop.app` contains the
  expected app/team identifiers and Critical Alerts entitlement in both its code
  signature and its embedded development profile (expires 5 December 2027).
  `codesign --verify --deep --strict` passed.

The signed app is in Xcode's DerivedData under
`LoopWorkspace-akzkunzdurfxmwfsdrfkepxwlnbg/Build/Products/Debug-iphoneos/Loop.app`.
No app has been installed by this verification, and the physical-iPhone permission
and audible Silent Mode/Focus test remain outstanding.

## TestFlight release source — 5 December 2026

The TestFlight port is based on Loop commit `813f07c`, pinned by
`raresnv/LoopWorkspace` commit `a0c4a7d`, the current Loop 3.14.13 baseline.
The Critical Alerts patch applies cleanly to that baseline. The direct SwiftUI
State initialization fix is also included for compatibility with the current
Swift compiler. The original local checkout remains intact.

The workspace's release branch pins this Loop commit from `raresnv/Loop`, enables
Critical Alerts after checkout, refreshes the existing Match provisioning
profiles, and verifies the exported IPA before upload. Manual release builds do
not run upstream synchronization.
