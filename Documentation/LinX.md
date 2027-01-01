# LinX Direct in Loop 3.14.15

LinX Direct is an experimental CGM option. It reads data supplied by the LinX iPhone app. It has no Bluetooth sensor driver. Existing Dexcom G5, G6 / ONE and G7 / ONE+ selections keep their plugin identifiers. Loop uses one CGM manager at a time.

## Choosing a source

In a test installation, open the CGM picker and choose **LinX Direct**. Use one of these paths.

- **Files** — Choose **Choose LinX Folder** and select the folder exposed by the LinX app in Files. Choose **Select My LinX Stream**. Check the wearer, sensor, database, latest value and time against the LinX app before tapping **Use LinX**. If the folder contains multiple people, do not use an unidentified stream. A database export only updates when its contents change.
- **Apple Health** — Leave the folder unset. Choose **Allow Health Access** and **Refresh Diagnostics**. Check the source name and bundle. Use **Trust Latest Health Source** to pin the matching LinX app, then **Use LinX**. Health identifies the writing app and does not establish who wore the sensor.

To change from a saved folder to Apple Health, remove the LinX CGM and add it again without choosing a folder. To return to Dexcom, select the appropriate Dexcom plugin through the normal CGM setup.

## How readings enter Loop

The database reader opens SQLite files read-only. It saves a folder bookmark and stream selection. A missing stream, expired permission or unreadable database cannot trigger a fallback to Health. Verify the selected stream again after a sensor change, database rollover or app reinstall.

The Apple Health path observes blood glucose, filters by source and stores accepted HealthKit samples with their original UUIDs. While LinX is selected, the general HealthKit importer ignores other apps' glucose additions so they cannot bypass this check. On other CGMs the standard importer receives its usual samples. Changing CGM does not remove previously stored history.

Database refresh runs on setup, foreground activation, normal pump heartbeats and opportunistic iOS background app refresh. The requested minimum delay is one minute with a virtual pump and five minutes otherwise. Neither guarantees delivery. A background-only cold launch without initialized managers retries later. The LinX test-data generator is compiled only for Debug simulator builds with debug features enabled.

## LinX Direct timestamp validation (build 80)

Some rows in a LinX history can have different values recorded within milliseconds after a gap. Treating them as a time series can produce extreme momentum predictions. After identifying the selected stream, the reader collapses identical duplicates and excludes conflicting values at the same time. It excludes both ends of each interval shorter than ten seconds, including chains across a second boundary. This is a conservative input filter for the one-minute LinX feed. It does not reconstruct missing times or choose a value from a burst. The same minimum interval applies after the latest saved sample across reads. Stream diagnostics show the number of excluded timestamps in the inspected rows. A gap can remain until a separate valid reading arrives.

The filter is specific to the folder import. It does not edit history, the model, other CGMs or pump settings. For a test with a simulated pump, replay a compressed burst after a gap and check that all affected rows are excluded, then verify the next distinct measurements enter with their original timestamps. Check the subsequent Loop graph and a newly uploaded Nocturne curve. The absence of an extreme on a normal feed alone does not test the burst case.

## Direct reader with the simulated pump

The built-in MockPumpManager supplies no Bluetooth heartbeat. With this pump and a selected LinX Direct folder stream, Loop also polls the folder once a minute while the app is active. Foreground activation and iOS background refresh still use the same reader. iOS determines when background tasks run.

With a selected folder and simulated pump, a passive Bluetooth discovery or system connection event for the CGM service (181F) prompts a read of the selected database only. Passive discovery does not initiate a connection. Radio data is never used as glucose. A radio event allows two seconds for LinX to write a sample. The minute timer, radio, Health and watch callbacks retry once after four seconds if no sample was stored. A watch request can prompt a read only when the last sample is at least a minute old or missing. Changes observed from other Health apps may also prompt a read without importing those samples.

The 60-second timer runs in common run-loop modes. Its next check targets four seconds after the next expected reading. If that time has passed, Loop schedules a check one second later. On iOS 26, a Live Activity scan callback can service an overdue timer even when no standard Bluetooth CGM service is connected. The callback never supplies a glucose value. A due check overlapping an upload is coalesced and rechecked when it finishes, unless the deadline has advanced, the reader has stopped or the execution grant expired. A timer alone cannot wake a suspended process. A short, bounded background task covers the normal upload and prediction cycle. Local diagnostic counters in Library/Caches/LinxMinuteWake.json contain no sensor IDs or glucose values.

When the Live Activity is active on iOS 26, the scan also checks for LinX/Aidex names and manufacturer-prefixed broadcasts without a service list. These are wake hints, not proof of sensor identity. No advertising data or peripheral IDs are retained. The scan can increase battery usage. On iOS 26 or later, keep Bluetooth enabled and start the Loop Live Activity in the foreground for repeated Bluetooth discoveries while locked. Delivery can still be delayed if advertisements are absent or coalesced, the Live Activity ends, the LinX database is inaccessible or stale, or iOS suspends Loop. Test with the phone locked for several minutes. Compare the original timestamps with individual server receipt times, not just the number of backfilled readings.

A successful import of new samples can trigger one ordinary mock-pump cycle. The newest saved sample must be current, the same managers must still be selected, and the normal 4.2-minute minimum between triggers applies. Startup and import share that check. The cycle uses the existing pump sync, prediction and remote upload paths. No extra polling or trigger is enabled for physical pumps, the Health import path, or other CGMs.

Run `bash Scripts/test-linx-refresh.sh` on macOS to exercise the production refresh callbacks with stand-ins for iOS services. For device validation, check for a second completed cycle and a new remote prediction after the initial launch without restarting Loop. A successful launch alone cannot verify the refresh path.

## Event-driven LinX and recovered measurements (build 83)

LinX may insert several rows in a single transaction after a connection gap. For a saved stream identified by the legacy `createTime` column, Loop retains the same source selection but reads measurement dates exclusively from `time`. Missing, invalid and future measurement dates are skipped. Neither `createTime` nor `updateTime` is used as a replacement. Multiple genuine measurements with identical glucose at different minutes retain separate identifiers. The spacing and source checks above apply to measurement times before new samples enter the store. On launch the reader waits for GlucoseStore to load the cached latest date. With no saved or observed date it starts with just the most recent valid sample. The app does not rewrite previous timestamps. An upgrade from a build using write times can otherwise reimport older rows with different sync identifiers.

For a selected folder and simulated pump the reader watches the SQLite database and its write-ahead log. A commit can trigger a read even shortly after an earlier unsuccessful check. A write during an upload is coalesced and rechecked. A HealthKit blood glucose change can also prompt a read without using HealthKit values. The user-started continuous task and its progress UI have been removed. There is no background audio for synchronization. The default configuration does not connect to a sensor.

iOS can suspend the process and delay file events. A write containing several older measurements allows recovery of their original times but cannot retroactively deliver them live. The server receipt timestamp is the test of timely delivery. Test with the phone locked and without watch interaction.

Run `bash Scripts/test-linx-session-realtime.sh` for a real-time SQLite/WAL event test on macOS. This test simulates the iOS execution grant and uses no recurring session. Run `bash Scripts/test-linx-reconnect-momentum.sh` to exercise the LoopKit momentum code with synthetic timestamps. The reconnect fixture in LinxDirectDatabaseReaderTests checks a batch of 24 distinct minutes, a subsequent reading, invalid dates, sensor isolation and conflicting times.

## Event timing (build 84)

When a read finds no new measurement and a database change arrives during the four-second retry window, the reader advances that same retry to 100 ms after the event. An accepted Health signal can also prompt a check in the foreground. File writes in one burst share the pending read. The original task deadline and the single fallback retry remain in place. A Health signal never supplies a glucose value in folder mode.

The LinX app must remain running to receive sensor data. A widget process alone does not demonstrate that LinX is collecting samples. An event can only advance an import while iOS grants execution to Loop. Separately compare the measurement time, availability in the source and server arrival before reporting a delay as upload latency.

## Optional F003 signal (local build 85)

Only the local test build uses the Swift condition LINX_F003_WAKE. Standard builds leave this setting off. With the simulated pump and selected LinX folder, the test build tries to subscribe to F003 (notify) under 181F on one already-connected peripheral named LinX or AiDEX. A name match cannot authenticate a sensor. The selected folder stream remains the only source of readings. The callback never accesses the notification payload. There are no control point, measurement history or calibration requests.

A notification requests a read after one second. A commit or Health change may advance the existing retry. If the link drops, attachment waits for an existing system connection. If the subscription fails, the local link is released. If notifications or fresh saves stall for 150 seconds, the app requests release on its next execution opportunity and disables attachment for the remainder of this reader instance. The watchdog is subject to iOS suspension. Running two clients can interfere with the vendor app, including delayed reconnects. A notification alone is insufficient to confirm successful collection.

For validation compare individual server receipt times against measurement times under lock. Check the pulse and stored counters separately. On interference, restore the verified build 84 package and reopen the LinX app and Loop. Do not rely on this experimental configuration for therapy.

## Device verification before use

Use an isolated test installation without a live pump. Compare timestamps, units, trend, stream identity and missing-data behavior with the LinX app. Verify locked-screen updates, cold launches, relaunch after a folder permission change, denied Health access and switching back to Dexcom. Check that the same sample does not appear twice in Health, Loop or a configured remote service. Diagnostics may contain personal information.

Run the LoopWorkspace scheme with the LinxDirectDatabaseReaderTests and LinxHealthSourceTrustTests test classes in LoopTests. The database tests use temporary SQLite fixtures. Hardware behavior and background delivery require separate verification.
