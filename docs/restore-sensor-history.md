# Restoring Sensor Pairing History (AIF-69)

The "Recent sensors" list (last 5 successfully-paired serials, newest first,
deduped) is persisted so it survives app restarts and device replacement —
but the exact restore behavior depends on the platform and the user's backup
settings. This document states what is verified, what is not, and the
prerequisites for a real restore.

## What the history record contains

Only the serials and a schema version field. No readings, no keys, no tokens,
no PINs (contract M3/M13). Verified by unit tests on both platforms
(`SensorHistoryTests.testRecordContainsOnlySerialsAndSchemaFields`,
`SensorHistoryTest.record contains no secrets`).

## iOS

- Persistence: a single UserDefaults key `cluecose.libre.sensorHistory`, JSON
  `{"version":1,"serials":[...]}`. The app's UserDefaults domain rides the
  standard iOS device/iCloud backup by default — there are no iCloud
  entitlement exclusions in the project, so the record is backup-eligible
  with **no app change required**.
- Restore semantics: when a backup restores the record, the app merges it on
  start (`SensorHistoryStore.mergeRestored`): newest-first union capped at 5;
  a stale or empty restored record can never drop local entries (O9/M4).
- Verified: merge semantics and cap behavior are unit-tested. **Not verified
  end-to-end**: no real device-to-device backup/restore run was performed as
  part of this ticket (would require two physical devices). Treat the
  end-to-end restore as designed-and-unit-tested but unverified on hardware.

## Android

- Persistence: `files/sensor_history.json` (a plain-text record,
  `v1;SERIAL1;SERIAL2;...`).
- Backup scope (deliberate decision, AIF-69): `allowBackup` was previously
  set to `false` app-wide (commit `5d320b1`, "backup leak" fix) because the
  shared `cluecose` SharedPreferences file holds the Phase-5 raw key, the BLE
  PIN, glucose samples, the food log, and the LLM API key. Re-enabling
  backup globally would reintroduce that leak. Instead, backup was
  **re-enabled narrowly**:
  - `android:fullBackupContent="@xml/backup_rules"` (API ≤ 30) and
    `android:dataExtractionRules="@xml/data_extraction_rules"` (API 31+, both
    `cloud-backup` and `device-transfer` channels).
  - Both rule files are **include-only** and name exactly one entry:
    `sensor_history.json`. Everything else — including the shared prefs file
    — is excluded, so the `5d320b1` fix remains in effect.
- Restore semantics: same merge contract as iOS
  (`SensorHistoryStore.mergeRestored`, called on app start when a restored
  file arrives): union newest-first, cap 5, empty/stale restores never clobber
  local history. Unit-tested (`SensorHistoryTest.restore merge ...`).
- **Not verified end-to-end**: no real Android backup/restore run was
  performed (the dev machine has no Android SDK/device); the unit tests and
  the rule files are the evidence. Treat the end-to-end restore as
  designed-and-unit-tested but unverified on hardware.

## Platform prerequisites for a restore to include history

- iOS: the user must have device backup enabled (iCloud or Finder/iTunes) and
  the backup must include app data (default). No app-side setting exists.
- Android: Auto Backup enabled on the device (Google Backup transport,
  default on) or an Android 12+ device-to-device transfer. The app's
  extraction rules permit only the history file.

## Restore never restores secrets

On both platforms the restored content is limited to the serial list:
glucose readings, pairing state (BLE PIN, addresses), and any API keys are
never part of the backup rules (Android) and the iOS history key contains
only serials. A restored device starts with an empty pairing state and an
empty history unless the backup carried the history record itself.