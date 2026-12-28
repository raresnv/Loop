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

Database refresh runs on setup, foreground activation, normal pump heartbeats and opportunistic iOS background app refresh. The requested five-minute interval does not guarantee delivery. A background-only cold launch without initialized managers retries later. The LinX test-data generator is compiled only for Debug simulator builds with debug features enabled.

## Device verification before use

Use an isolated test installation without a live pump. Compare timestamps, units, trend, stream identity and missing-data behavior with the LinX app. Verify locked-screen updates, cold launches, relaunch after a folder permission change, denied Health access and switching back to Dexcom. Check that the same sample does not appear twice in Health, Loop or a configured remote service. Diagnostics may contain personal information.

Run the LoopWorkspace scheme with the LinxDirectDatabaseReaderTests and LinxHealthSourceTrustTests test classes in LoopTests. The database tests use temporary SQLite fixtures. Hardware behavior and background delivery require separate verification.
