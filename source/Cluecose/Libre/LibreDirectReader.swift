//
//  LibreDirectReader.swift
//  Cluecose
//
//  Reads a FreeStyle Libre 3 directly over BLE with NO Abbott account,
//  NO LibreLink cloud, and NO HealthKit:
//
//    1. NFC tap -> sensor identity + BLE PIN (0xA0 activate / 0xA8 switch receiver)
//    2. CoreBluetooth connect to the sensor's 0898… GATT service
//    3. Full command-gated authorization (Phases 1-6) via LibreCRKit; the
//       Phase-5 session key is derived ON-DEVICE from Abbott's own runtime
//       tables bundled with the library (whitebox key schedule, not ECDH)
//    4. Subscribe to the encrypted data plane, decrypt, stream glucose
//
//  Receiver-ID note: the sensor stores the receiver ID that activated it and
//  answers a later 0xA0/0xA8 with a different one using NFC error 0xB1. A fresh
//  sensor (or one activated through Cluecose) accepts any stable accountless
//  ID, so the common path needs no Abbott material at all. An already-active
//  sensor bound to the Libre app must be presented the SAME ID the app used,
//  which is derived locally from the LibreView Account ID (the account UUID —
//  not the user's login, and never sent anywhere).
//
//  Protocol + implementation reference (MIT):
//  https://github.com/pov-it/LibreCRKit  (clean-room; bundles phone cert +
//  all Abbott runtime tables as resources)
//

import CoreBluetooth
import CoreNFC
import Foundation
import LibreCRKit
import Security
import CluecoseCore
import os.log

/// One-line console log. Written to stdout so `xcrun devicectl device process
/// launch --console` can stream it live while we watch a real tap/handshake,
/// and mirrored to os_log so it is also visible in Console.app / Devices.
///
/// AIF-67 (device crash 2026-12-16 05:39): the old implementation used
/// `FileHandle.standardOutput.write`, which raises an Objective-C exception
/// (`_NSFileHandleRaiseOperationExceptionWhileReading`) when the descriptor is
/// not writable — the normal state when the app runs WITHOUT a debugging
/// console attached (stdout is a broken pipe). That uncaught exception aborted
/// the app from the sensor backfill task (`rearmDataPlane` → clog). Logging
/// must never be able to kill the app: os_log is always safe, and the stdout
/// mirror now goes through `fwrite`/`fflush`, which report errors as return
/// codes instead of throwing.
@inline(__always)
func clog(_ message: String) {
    let line = "[Cluecose] " + message
    os_log("%{public}@", log: clogLog, line)
    // Best-effort stdout mirror: only goes anywhere when a console is
    // attached; a closed/failed descriptor is silently ignored.
    let data = Data((line + "\n").utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return }
        _ = fwrite(base, 1, data.count, stdout)
        _ = fflush(stdout)
    }
}

/// Dedicated log handle so the lines are greppable in Console.app.
private let clogLog = OSLog(subsystem: "com.dsikic.cluecose", category: "clog")

// MARK: - Errors

enum DirectReaderError: LocalizedError {
    case nfcUnavailable
    case nfcCancelled
    case nfcNoTag
    case nfcReadFailed(String)
    /// Sensor rejected our receiver ID (NFC 0xB1). Needs the ID the activating app used.
    case nfcReceiverMismatch
    case bleNotPoweredOn
    case bleNotFound
    case bleConnectFailed(String)
    case handshakeFailed(String)
    case entropySizeMismatch(expected: Int, actual: Int)
    case randomFailed
    case notPaired

    var errorDescription: String? {
        switch self {
        case .nfcUnavailable:
            return "NFC is not available on this device."
        case .nfcCancelled:
            return "The sensor tap was cancelled. Tap again when ready."
        case .nfcNoTag:
            return "No sensor detected. Hold the top edge of your phone against the sensor."
        case .nfcReadFailed(let detail):
            return "Could not talk to the sensor: \(detail)"
        case .nfcReceiverMismatch:
            return "The sensor is bound to a different receiver."
        case .bleNotPoweredOn:
            return "Bluetooth is turned off. Enable it in Settings."
        case .bleNotFound:
            return "Couldn't find the sensor on Bluetooth. Keep it on and try the tap again."
        case .bleConnectFailed(let detail):
            return "Bluetooth connection failed: \(detail)"
        case .handshakeFailed(let detail):
            return "Sensor authorization failed: \(detail)"
        case .entropySizeMismatch(let e, let a):
            return "Entropy size mismatch (expected \(e), got \(a))"
        case .randomFailed:
            return "The system random generator failed."
        case .notPaired:
            return "No sensor paired yet."
        }
    }
}

// MARK: - Persisted session state

/// Everything Cluecose needs to reconnect and keep streaming without another NFC tap.
struct DirectSensorState: Codable, Equatable {
    var serialNumber: String?
    var bleAddress: String?            // "AA:BB:CC:DD:EE:FF" as advertised by the sensor
    var blePIN: Data                   // 4-byte Phase-5 tail, from the NFC response
    var receiverIDLEHex: String        // our receiver ID, little-endian hex (4 bytes)
    var receiverIDSource: String       // "accountless" | "freeStyleLibre3" | "libreByAbbott"
    var activationTimeSeconds: UInt32? // sensor start, epoch seconds (NFC field)
    var warmupDurationMinutes: Int?
    var wearDurationMinutes: Int?
    var lastGlucoseLifeCount: UInt16?
    var lastGlucoseMgDL: UInt16?
    var pairedAt: Date
    var phase5RawKey: Data             // 16B; enables the fast cached reconnect path

    var receiverIDValue: UInt32 {
        Libre3ReceiverID.parseLittleEndianHex(receiverIDLEHex) ?? 0
    }
}

// MARK: - Reader

/// Drives the whole direct-BLE data path. Created and owned by `GlucoseModel`.
@MainActor
final class LibreDirectReader {

    // MARK: Events (wired up by GlucoseModel)

    /// Human-readable progress line for the UI.
    var onStatus: ((String) -> Void)?
    /// Full sample table (48 h, oldest -> newest) after each ingest.
    var onSamples: (([GlucoseSample]) -> Void)?
    /// Link (encrypted BLE session) up/down.
    var onLink: ((Bool) -> Void)?
    /// Sensor age in minutes + whether the sensor is expired/terminated.
    var onSensorMeta: ((Int?, Bool) -> Void)?
    /// True while waiting on the system NFC sheet (tag tap pending).
    var onNFCAwaiting: ((Bool) -> Void)?
    /// Pairing-history serials after each GENUINE pairing success (AIF-69).
    /// Mirrors `SensorHistoryStore.current()`; emitted right after the write
    /// in `nfcPair`'s success path — never on reconnect/resume/relaunch.
    var onSensorHistory: (([String]) -> Void)?

    // MARK: State

    private(set) var state: DirectSensorState? {
        didSet { persist() }
    }
    var hasSavedState: Bool { state != nil }
    /// True while an NFC tap / connect / handshake is in progress.
    private(set) var isWorking = false
    /// True while we're specifically waiting on the system NFC sheet + tag tap.
    /// Lets the UI show a big "hold the top of your phone" prompt that cannot
    /// be missed (a bare status line was too easy to overlook on the first run).
    private(set) var nfcAwaiting = false {
        didSet {
            guard nfcAwaiting != oldValue else { return }
            onNFCAwaiting?(nfcAwaiting)
        }
    }

    /// Stable accountless receiver identity for this install (no Abbott material).
    static let accountlessIDKey = "cluecose.libre.accountlessID"
    static let stateKey = "cluecose.libre.directState"
    static let samplesKey = "cluecose.libre.directSamples"
    static let window: TimeInterval = 48 * 60 * 60

    private let scanner = SensorScanner(
        configuration: SensorScannerConfiguration(
            restorationIdentifier: "com.dsikic.cluecose.central",
            notifyOnConnection: true,
            notifyOnDisconnection: true,
            notifyOnNotification: true
        )
    )
    private var session: SensorSession?
    private var crypto: DataPlaneCrypto?
    private var assembler: DataPlaneNotificationAssembler?
    private var listenerTask: Task<Void, Never>?
    private var backfillTask: Task<Void, Never>?
    private var connectionWatcherTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    /// The Phase-6 nonce prefix of the CURRENT session: the low 16 bits of the
    /// sensor's Phase-6 nonce, little-endian = the sensor's life count at
    /// authorization time (see phase6NoncePrefix(fromNonce:)). Unlike the
    /// handshake-local copies, this survives across frames so the anchor
    /// recovery in handlePacket can use it. Set in connectAndAuthorize,
    /// cleared on teardown.
    private var phase6NoncePrefix: UInt16?
    /// Set when the link drops while the backfill task is still running.
    /// `scheduleReconnect()` guards on `backfillTask == nil`, so a drop during
    /// a backfill can't be handled immediately; the backfill task's tail
    /// (which clears `backfillTask`) re-triggers it. Without this, a drop
    /// mid-backfill left the app claiming "Live" with no link, no data and
    /// no further retries — the backfill set `backfillTask = nil` and nothing
    /// ever re-ran `scheduleReconnect`.
    private var reconnectPending = false
    private var linkActive = false
    private var isReconnecting = false
    private var cancelled = false

    /// lifeCount -> (mg/dL, date). Life count is unique per sensor, so realtime,
    /// clinical and historical sources merge + dedupe by it.
    private var sampleStore: [UInt16: (mg: UInt16, date: Date)] = [:]
    private let storeLock = NSLock()

    /// Last data-plane notify timestamp.
    private var lastNotifyAt = Date.distantPast

    /// Last historical-page timestamp + page count. The realtime stream and
    /// the historic backfill share the notify pipeline, so backfill
    /// completion must track pages specifically — otherwise a steady
    /// realtime notify keeps the pipeline busy forever (or a single
    /// realtime sample makes a page-less backfill look "done").
    private var lastHistoricalPageAt = Date.distantPast
    private var historicalPageCount = 0

    /// Same tracking for the clinical stream (per-minute records that the
    /// sensor buffers while the host is disconnected and replays on
    /// re-subscribe — the designed minute-resolution gap-fill).
    private var lastClinicalRecordAt = Date.distantPast
    private var clinicalRecordCount = 0

    // MARK: Lifecycle

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.stateKey),
           let decoded = try? JSONDecoder().decode(DirectSensorState.self, from: data) {
            state = decoded
        }
        // Self-heal: a state persisted WITHOUT an activation time can never
        // date a single sample (dateFor -> nil), which pins the app on the
        // "Listening…" screen forever even while frames decrypt cleanly. The
        // persisted life counts ARE the sensor's minute counter, so
        // anchor = now - lifeCount x 60 s reconstructs the activation epoch.
        // The anchor is exact whenever the persisted life count is the sensor's
        // CURRENT one — the normal case, since the lastGlucoseLifeCount is
        // re-persisted on every frame and every patchStatus. Older rows (from
        // earlier sensors/sessions) simply stay dropped; they can never be
        // placed against this anchor, and guessing their dates would fabricate
        // history.
        let storedRows = (try? JSONDecoder().decode(
            [StoredSampleRow].self,
            from: UserDefaults.standard.data(forKey: Self.samplesKey) ?? Data()
        )) ?? []
        if var s = state, s.activationTimeSeconds == nil {
            let anchorLC: UInt16? = s.lastGlucoseLifeCount
                ?? storedRows.map(\.lifeCount).max()
            if let lc = anchorLC,
               let anchor = Self.recoveredActivationSeconds(
                   lifeCount: lc, now: Date()
               ) {
                s.activationTimeSeconds = UInt32(anchor)
                state = s
                clog("Self-heal: state had no activation time — recovered anchor from life count \(lc): \(anchor)")
            } else {
                clog("Self-heal: state has no activation time and no life count to anchor from")
            }
        }
        if !storedRows.isEmpty {
            // Recompute dates from activation time; drop rows we can't place.
            if let t = state?.activationTimeSeconds {
                for row in storedRows {
                    let date = Date(timeIntervalSince1970: Double(t) + Double(row.lifeCount) * 60)
                    if Date().timeIntervalSince(date) <= Self.window {
                        sampleStore[row.lifeCount] = (row.mgdl, date)
                    }
                }
            } else {
                clog("Restore: \(storedRows.count) stored sample rows dropped — no activation anchor")
            }
        }
        // Background-mode connection events: with `bluetooth-central` in
        // UIBackgroundModes, iOS wakes the app when the sensor is seen again
        // after a drop (CBConnectionEvent .connected / .notFound). Consuming
        // this stream makes the reconnect immediate instead of waiting for
        // the next scheduled scan.
        scanner.registerForConnectionEvents()
        connectionWatcherTask = Task { [weak self] in
            guard let self else { return }
            for await event in self.scanner.connectionEvents() {
                // Only a `.peerConnected` observation means the sensor is
                // reachable right now → jump straight to the (cached) reconnect
                // instead of waiting for the next scheduled scan.
                // `.peerDisconnected` is left to the backoff loop so a storm of
                // "still not there" events can't bypass it.
                guard case .peerConnected = event.event else { continue }
                guard !self.cancelled, !self.linkActive, !self.isReconnecting,
                      self.listenerTask == nil, self.backfillTask == nil else { continue }
                clog("BLE sensor re-observed — jumping to cached reconnect (peripheral=\(event.peripheral.name ?? "nil"))")
                self.reconnect()
            }
        }
    }

    /// Start listening. Call once from the app's `.task` (and on foreground).
    func start() {
        cancelled = false
        clog("start(): hasSavedState=\(hasSavedState) linkActive=\(linkActive) (instrumented build live, stdout bridged)")
        // AIF-67 item 3: hand the UI whatever samples survived the last
        // launch IMMEDIATELY, before any BLE work. The restore in init()
        // fills `sampleStore` but never emitted it, so after a relaunch the
        // hero card stayed empty (or fell through to the listening card)
        // until the first fresh frame — minutes later when the sensor is out
        // of range. Emitting here lets the cached-reading UI show the last
        // known value with its true age while the link comes back.
        if !sampleStore.isEmpty {
            emitSamples(sampleStore)
        }
        if hasSavedState {
            reconnect()
        }
    }

    func stop() {
        cancelled = true
        connectionWatcherTask?.cancel()
        connectionWatcherTask = nil
        teardownSession()
    }

    // MARK: Pairing (NFC tap -> BLE -> live)

    /// Taps the sensor over NFC with the given receiver ID, then connects over
    /// BLE, authorizes, and starts streaming. On `nfcReceiverMismatch` the caller
    /// should retry with the ID the activating app used (LibreView account fold).
    func nfcPair(receiverID: UInt32, receiverIDSource: String) async throws {
        // A previous forget() left `cancelled = true`; a deliberate new pair
        // must clear it or the auto-reconnect loop stays dead afterwards.
        cancelled = false
        setLink(false)
        isWorking = true
        nfcAwaiting = true
        defer {
            isWorking = false
            nfcAwaiting = false
        }
        clog("NFC pair start receiverID=0x\(String(receiverID, radix: 16)) source=\(receiverIDSource) readingAvailable=\(NFCTagReaderSession.readingAvailable)")
        status("Waiting for the NFC sheet — hold the TOP of your phone to the sensor now.")
        let reader = Libre3NFCActivationReader()
        let result: Libre3NFCScanResult
        do {
            clog("NFC scan(mode=.activateOrSwitchReceiver) begun — awaiting tag…")
            result = try await reader.scan(mode: .activateOrSwitchReceiver(receiverID: receiverID))
        } catch let error as Libre3NFCError {
            clog("NFC scan FAILED: \(error)")
            throw Self.classifyNFCError(error)
        }
        clog("NFC scan OK: serial=\(result.patchInfo.serialNumber) stateByte=0x\(String(result.patchInfo.stateByte, radix: 16)) cmd=\(String(describing: result.commandCode)) hasActivation=\(result.activationResponse != nil) patchRaw=\(Self.hexOf(result.patchInfo.inputRaw))")

        guard let activation = result.activationResponse else {
            throw DirectReaderError.nfcReadFailed("sensor returned no pairing data")
        }
        clog("NFC activation: bleAddr=\(activation.bleAddressDisplay) blePIN=\(Self.hexOf(activation.blePIN)) timeRaw=\(Self.hexOf(activation.activationTimeRaw))")

        let receiverIDStruct = Libre3ReceiverID(receiverID)
        let sensorState = try activation.sensorState(
            serialNumber: result.patchInfo.serialNumber,
            receiverID: receiverIDStruct,
            patchInfo: result.patchInfo
        )

        // Activation time (epoch seconds, little-endian) for life-count -> date math.
        var activationSeconds: UInt32? = nil
        if activation.activationTimeRaw.count == 4 {
            let raw = activation.activationTimeRaw
            let value = UInt32(raw[0]) |
                (UInt32(raw[1]) << 8) |
                (UInt32(raw[2]) << 16) |
                (UInt32(raw[3]) << 24)
            // Plausible sensor activation epochs: ~2019…2035.
            if (1_550_000_000...2_060_000_000).contains(value) {
                activationSeconds = value
            }
        }

        let newState = DirectSensorState(
            serialNumber: sensorState.serialNumber,
            bleAddress: sensorState.bleAddress,
            blePIN: sensorState.blePIN,
            receiverIDLEHex: receiverIDStruct.littleEndianHex,
            receiverIDSource: receiverIDSource,
            activationTimeSeconds: activationSeconds,
            warmupDurationMinutes: sensorState.warmupDurationMinutes,
            wearDurationMinutes: sensorState.wearDurationMinutes,
            lastGlucoseLifeCount: sensorState.lastGlucoseLifeCount,
            lastGlucoseMgDL: sensorState.lastGlucoseMgDL,
            pairedAt: Date(),
            phase5RawKey: Data()
        )

        status("NFC OK — connecting over Bluetooth…")
        try await connectAndAuthorize(
            blePIN: newState.blePIN,
            bleAddress: newState.bleAddress,
            newSessionState: newState,
            allowCached: false
        )
    }

    /// Reconnect from saved state (no NFC): BLE connect + authorization using
    /// the saved BLE PIN (fast cached 0x11 path first, full first-pair fallback),
    /// then resume streaming.
    func reconnect() {
        guard let saved = state else { return }
        cancelled = false
        if linkActive || isReconnecting { return }
        // AIF-67 item 2: `isReconnecting` is set HERE (on the caller's
        // executor), not inside the Task below. The Task only starts running
        // at the next scheduler hop; in that window the connection-event
        // watcher (and a foreground `start()`) could observe a live reconnect
        // as "nothing in flight" and fire a SECOND connectAndAuthorize. Two
        // sessions then raced for the same peripheral: the loser's failure
        // path tore the winner's link down (handleLinkDropped →
        // scheduleReconnect), which is the "app returns from background,
        // sits on Reconnecting forever" loop. One flag, one reconnect.
        isReconnecting = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isReconnecting = false }
            do {
                try await self.connectAndAuthorize(
                    blePIN: saved.blePIN,
                    bleAddress: saved.bleAddress,
                    newSessionState: saved,
                    allowCached: true
                )
            } catch {
                self.status("Reconnect failed: \(String(describing: error))")
                self.scheduleReconnect()
            }
        }
    }

    func forget() {
        cancelled = true
        teardownSession()
        state = nil
        storeLock.lock()
        sampleStore.removeAll()
        storeLock.unlock()
        UserDefaults.standard.removeObject(forKey: Self.stateKey)
        UserDefaults.standard.removeObject(forKey: Self.samplesKey)
        onSamples?([])
        onSensorMeta?(nil, false)
    }

    /// The samples restored from disk at init (AIF-67 item 3), oldest →
    /// newest, ready for the cached-reading UI. Pure read of the in-memory
    /// store — never fabricates, never touches BLE. Empty when nothing
    /// survived (first launch, post-wipe, or no activation anchor).
    func restoredCachedSamples() -> [GlucoseSample] {
        storeLock.lock()
        let snapshot = sampleStore
        storeLock.unlock()
        return snapshot
            .filter { Date().timeIntervalSince($0.value.date) <= Self.window }
            .sorted { $0.value.date < $1.value.date }
            .map { GlucoseSample(date: $0.value.date, mgdl: Double($0.value.mg)) }
    }

    // MARK: Receiver-ID candidates (no account by default)

    /// Stable per-install accountless receiver identity.
    static func accountlessReceiverID() -> UInt32 {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: accountlessIDKey) {
            return NFCActivationCommand.accountlessReceiverID(from: existing)
        }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: accountlessIDKey)
        return NFCActivationCommand.accountlessReceiverID(from: created)
    }

    /// Ordered receiver-ID candidates to try. OUR OWN accountless ID goes
    /// FIRST: scanning a sensor we already paired answers on the very first
    /// tap (keep working, change nothing) instead of burning a rejected tap.
    /// The pasted identifier is then shaped by what it IS:
    ///   - a raw 8-hex-digit receiver ID (another Cluecose install's "Your
    ///     receiver ID") → used as-is, source "otherInstall". It is NOT an
    ///     account UUID, so folding it is meaningless and would only burn
    ///     rejected taps;
    ///   - anything else (the LibreView Account UUID from the Libre app —
    ///     not the login) → the two Abbott folds, in app order.
    /// Mirrors Android's two-field `NfcPairLadder.build` (account field vs
    /// raw-receiver field) through this app's single settings field.
    static func receiverIDCandidates(accountID: String?) -> [(value: UInt32, source: String)] {
        var out: [(UInt32, String)] = []
        let accountless = accountlessReceiverID()
        out.append((accountless, "accountless"))
        let normalized = (accountID ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalized.isEmpty { return out }
        let isRawReceiverHex = normalized.count == 8 && normalized.allSatisfy { $0.isHexDigit }
        if isRawReceiverHex {
            let rawHex = Libre3ReceiverID.parseLittleEndianHex(normalized)
            if let rawHex, !out.contains(where: { $0.0 == rawHex }) {
                out.append((rawHex, "otherInstall"))
            }
        } else if normalized.count >= 8 {
            let f3 = Libre3ReceiverID(accountID: normalized, derivation: .freeStyleLibre3).value
            let la = Libre3ReceiverID(accountID: normalized, derivation: .libreByAbbott).value
            for (candidate, source) in [(f3 as UInt32?, "freeStyleLibre3"), (la as UInt32?, "libreByAbbott")] {
                if let candidate, !out.contains(where: { $0.0 == candidate }) {
                    out.append((candidate, source))
                }
            }
        }
        return out
    }

    // MARK: BLE connect + authorization

    private func connectAndAuthorize(
        blePIN: Data,
        bleAddress: String?,
        newSessionState: DirectSensorState,
        allowCached: Bool
    ) async throws {
        // Mutable copy so we can stash the Phase-5 key learned during the
        // handshake before persisting.
        var newSessionState = newSessionState
        clog("connectAndAuthorize begin: target=\(bleAddress ?? "nil") allowCached=\(allowCached) savedPhase5=\(newSessionState.phase5RawKey.count)B")
        try await scanner.waitUntilReady()
        status("Looking for the sensor… (it opens a connection window about every minute)")

        let targetName = Self.normalizedBLEAddress(bleAddress)
        let peripheral: CBPeripheral

        // Prefer a peripheral we already have connected, matched by the
        // NFC-reported BLE address (a different connected device must not
        // be grabbed by accident).
        if let targetName {
            let connected = await scanner.retrieveConnectedPeripherals()
            clog("retrieveConnectedPeripherals: \(connected.map { $0.name ?? "?" }.joined(separator: ", "))")
            if let match = connected.first(where: { Self.normalizedBLEAddress($0.name) == targetName }) {
                clog("BLE using already-connected peripheral '\(match.name ?? "?")'")
                peripheral = match
            } else {
                clog("BLE scanning for target \(targetName) (up to 75 s)…")
                peripheral = try await firstLibreDiscovery(timeout: 75, targetName: targetName).peripheral
                clog("BLE discovered peripheral '\(peripheral.name ?? "?")'")
            }
        } else {
            clog("BLE scanning for any Libre (up to 75 s)…")
            peripheral = try await firstLibreDiscovery(timeout: 75, targetName: nil).peripheral
            clog("BLE discovered peripheral '\(peripheral.name ?? "?")'")
        }

        status("Connected — running the security handshake…")
        clog("BLE connecting to '\(peripheral.name ?? "?")'…")
        let sensorSession = try await scanner.connect(peripheral, timeout: 120)
        self.session = sensorSession

        var dataCrypto: DataPlaneCrypto
        var phase5RawKey: Data? = nil
        // Assigned through the instance property so the anchor-recovery block
        // below, startBackfill, and handlePacket all read the same value.
        self.phase6NoncePrefix = nil
        // ── Handshake choice: cached 0x11 or full 03 03 ─────────────────────
        // Two handshakes, each valid in exactly ONE situation:
        //
        //   0x11 (StartAuthorization, "cached") — resumes the sensor's
        //   EXISTING session using the saved Phase-5 key. This is the only
        //   handshake that works on an already-paired sensor, and it resumes
        //   the live realtime stream immediately. Its data plane is a
        //   continuation of the sensor's session, so the 24 h patchControl
        //   backfill writes are rejected (0xfd); the live stream plus the
        //   clinical per-minute replay fill the data going forward.
        //
        //   03 03 (first pair) — establishes a NEW session. It ONLY works in
        //   the brief window right after a fresh NFC activation on THIS
        //   device, and it is the only path that freshly initializes the data
        //   plane so the 24 h backfill is accepted. Re-running 03 03 on an
        //   already-paired sensor POISONS the session (the sensor rejects the
        //   duplicate first-pair and the link never streams). So 03 03 must
        //   NEVER be used on a reconnect — even when the local sample store is
        //   empty (a fresh device for this sensor). An empty store is filled by
        //   the live stream, not by a 03 03 backfill, which can't be accepted
        //   on a paired sensor anyway.
        //
        // Therefore a reconnect with a valid 16-byte key ALWAYS takes the
        // cached 0x11 path. 03 03 is reserved for the fresh-NFC-pairing case
        // (allowCached == false). If 0x11 is rejected (stale/mismatched key —
        // e.g. the sensor was re-activated on another phone with a different
        // receiver), we still fall back to 03 03 so a truly fresh pairing can
        // complete; but on a live paired sensor that fallback fails, and the
        // remedy is a fresh NFC re-activation on this device.
        let backfillReason = backfillNeededReason()
        let useCached = allowCached && newSessionState.phase5RawKey.count == 16
        clog("Attempting \(useCached ? "CACHED (0x11)" : "FULL first-pair (03 03)") handshake… (allowCached=\(allowCached) key=\(newSessionState.phase5RawKey.count)B backfill: \(backfillReason ?? "no"))")
        if useCached {
            do {
                let (fast, fastNoncePrefix) = try await runCachedReconnect(
                    blePIN: blePIN,
                    session: sensorSession
                )
                dataCrypto = fast
                self.phase6NoncePrefix = fastNoncePrefix
                clog("CACHED (0x11) handshake OK — resuming the live stream")
            } catch {
                clog("CACHED (0x11) rejected: \(String(describing: error)) — falling back to FULL first-pair (03 03)")
                let (crypto, material, noncePrefix) = try await runFirstPairHandshake(
                    blePIN: blePIN,
                    session: sensorSession
                )
                dataCrypto = crypto
                phase5RawKey = material?.rawKey
                self.phase6NoncePrefix = noncePrefix
            }
        } else {
            clog("FULL first-pair (03 03) — fresh-pairing path (allowCached=\(allowCached))")
            let (crypto, material, noncePrefix) = try await runFirstPairHandshake(
                blePIN: blePIN,
                session: sensorSession
            )
            dataCrypto = crypto
            phase5RawKey = material?.rawKey
            self.phase6NoncePrefix = noncePrefix
        }
        self.crypto = dataCrypto
        self.assembler = DataPlaneNotificationAssembler()

        if let rawKey = phase5RawKey {
            newSessionState.phase5RawKey = rawKey
        }

        // ── Anchor recovery at authorization time ─────────────────────────
        // The Phase-6 nonce prefix IS the sensor's current life count, and we
        // are link-active by now, so if the saved state lacks an activation
        // time we can recover it immediately: anchor = now - lc x 60 s. This
        // is what actually un-sticks the field case — without it the clinical
        // burst (which arrives right after the re-arm, BEFORE the first
        // realtime frame) would still be undatable and the app would stay on
        // "Listening…" until the next ~5-minute realtime frame landed. The
        // frame-level recovery in handlePacket stays as a belt-and-braces
        // path for states whose prefix is lost.
        if newSessionState.activationTimeSeconds == nil,
           let prefix = phase6NoncePrefix,
           let anchor = Self.recoverActivationSeconds(
               lifeCount: prefix,
               authorizedLifeCount: prefix,
               receivedAt: Date()
           ) {
            newSessionState.activationTimeSeconds = UInt32(anchor)
            clog("Anchor recovered at authorization: activationTimeSeconds=\(anchor) from phase6 nonce prefix (lc=\(prefix))")
        }

        status("Authorized — arming the data stream…")
        state = newSessionState
        // AIF-69: genuine pairing success — the ONE write site of the pairing
        // history on the real path. Reached only from nfcPair, whose
        // connectAndAuthorize call passes allowCached: false; the cached
        // reconnect/resume path (allowCached: true) never writes history here.
        // Re-tapping the already-paired sensor also lands here, and the
        // record's dedupe/move-to-top makes the write history-neutral
        // (contract O1/O3 — reconnects do NOT re-enter through nfcPair).
        SensorHistoryStore.recordPairing(serial: newSessionState.serialNumber ?? "")
        onSensorHistory?(SensorHistoryStore.current().serials)
        setLink(true)
        startListener(sensorSession)
        // Post-Phase-6 the sensor stays silent until each data-plane CCCD gets
        // a fresh write. runBackfill starts with the reference's sequential
        // re-arm pass (patchControl first, 90 ms settles) — the exact order
        // the proven bootstrap uses — so realtime arms within ~15 s.
        startBackfill(
            sensorSession,
            crypto: dataCrypto,
            authorizedLifeCount: phase6NoncePrefix,
            backfillNeeded: backfillReason != nil
        )
    }

    /// The proven first-pair/candidate handshake: `03 03` phone cert, native
    /// phone ephemeral generated up-front, and its null-entropy replayed as the
    /// FIXED Phase-5 entropy source (maxAttempts = 1) so the sent ephemeral
    /// point matches the on-device derived Phase-5 key.
    /// Returns (crypto, phase5Material, phase6NoncePrefix) — the nonce prefix
    /// (low 16 bits of the sensor's Phase-6 nonce) is the sensor's current
    /// life count and seeds the 24 h backfill when nothing else is known.
    private func runFirstPairHandshake(
        blePIN: Data,
        session: SensorSession
    ) async throws -> (DataPlaneCrypto, FirstPairPhase5KeyMaterial?, UInt16?) {
        let phoneCert = try PhoneCert.bundled162b()
        let nativeEphemeral = try await Task.detached(priority: .userInitiated) {
            try SessionKey.makeFirstPairNativeEphemeral { requestedCount in
                try Self.secureRandom(count: requestedCount)
            }
        }.value

        let transport = SensorSessionTransport(session: session)
        let flow = PairingFlow(
            transport: transport,
            phoneCert: phoneCert,
            phoneEph: nativeEphemeral.keyPair
        )
        let result = try await flow.runCommandGatedFirstPairHandshake(
            blePIN: blePIN,
            maxEntropyAttempts: 1,
            entropySource: { requestedCount in
                guard requestedCount == nativeEphemeral.nullEntropy11A.count else {
                    throw DirectReaderError.entropySizeMismatch(
                        expected: nativeEphemeral.nullEntropy11A.count,
                        actual: requestedCount
                    )
                }
                return nativeEphemeral.nullEntropy11A
            },
            r2Provider: { try Self.secureRandom(count: 16) }
        )
        let crypto = try DataPlaneCrypto(sessionMaterial: result.handshake.sessionMaterial)
        return (crypto, result.phase5Material, Self.phase6NoncePrefix(fromNonce: result.handshake.phase6.nonce))
    }

    /// Fast reconnect: StartAuthorization 0x11 + cached Phase-5 raw key.
    private func runCachedReconnect(
        blePIN: Data,
        session: SensorSession
    ) async throws -> (DataPlaneCrypto, UInt16?) {
        guard let rawKey = state?.phase5RawKey, rawKey.count == 16 else {
            throw DirectReaderError.handshakeFailed("no cached key")
        }
        let transport = SensorSessionTransport(session: session)
        let flow = PairingFlow(transport: transport)
        let result = try await flow.runCachedReconnectHandshake(
            tail4: blePIN,
            phase5RawKey: rawKey,
            r2Provider: { try Self.secureRandom(count: 16) }
        )
        let crypto = try DataPlaneCrypto(sessionMaterial: result.sessionMaterial)
        return (crypto, Self.phase6NoncePrefix(fromNonce: result.phase6.nonce))
    }

    /// Low 16 bits of the Phase-6 sensor nonce (little-endian) = the sensor's
    /// current life count at authorization time (see the PoC's backfill start).
    private static func phase6NoncePrefix(fromNonce nonce: Data) -> UInt16? {
        guard nonce.count >= 2 else { return nil }
        return UInt16(nonce[nonce.startIndex]) | (UInt16(nonce[nonce.startIndex + 1]) << 8)
    }

    /// A human-readable reason the stored data needs a backfill, or nil when
    /// the data is complete and current (link just dropped briefly — the
    /// realtime stream catches up on its own). Drives the 0x11-vs-03 03
    /// handshake choice in `connectAndAuthorize`: a non-nil reason forces the
    /// full 03 03 handshake because only its freshly initialized data plane
    /// accepts the patchControl backfill writes (0x11 rejects them with 0xfd).
    ///
    /// Two failure shapes: the TAIL is stale (app suspended for hours, so the
    /// newest stored sample is old) or there is a mid-store HOLE (the realtime
    /// stream may keep the tail fresh even though a chunk is missing — the
    /// overnight-suspension case, where the app reconnected once, pulled
    /// nothing, and then resumed live streaming).
    private func backfillNeededReason() -> String? {
        guard let state else { return "no saved state" }
        guard state.activationTimeSeconds != nil else {
            return "activation time unknown — anchor will be recovered at authorization"
        }
        let activation = state.activationTimeSeconds!
        let nowEpoch = Date().timeIntervalSince1970
        guard let lastLC = state.lastGlucoseLifeCount else { return "no stored samples" }
        let sampleEpoch = Double(activation) + Double(lastLC) * 60
        let tailAgeMinutes = max(0, (nowEpoch - sampleEpoch) / 60)
        if tailAgeMinutes > 90 {
            return "tail \(Int(tailAgeMinutes)) min old"
        }
        // Scan the last 24 h of stored lifeCounts for a gap the realtime
        // stream cannot fill (anything over 2 h is an outage, not 5-min
        // paging latency).
        let floor: UInt16 = lastLC >= 1440 ? lastLC - 1440 : 0
        var lcs: [UInt16] = []
        storeLock.lock()
        for lc in sampleStore.keys where lc >= floor { lcs.append(lc) }
        storeLock.unlock()
        guard lcs.count > 1 else { return "no stored samples in window" }
        lcs.sort()
        var maxGap: UInt16 = 0
        for i in 1..<lcs.count where lcs[i] - lcs[i - 1] > maxGap {
            maxGap = lcs[i] - lcs[i - 1]
        }
        if maxGap > 120 {
            return "\(maxGap)-min hole in last 24 h"
        }
        return nil
    }

    /// Scan for the sensor. If a target BLE address (from the NFC read) is
    /// known, wait for that exact advert until the timeout; if the sensor never
    /// advertised under that name (e.g. it's already connected elsewhere), fall
    /// back to the strongest Libre advert seen. Without a target, take the
    /// first Libre advert.
    private func firstLibreDiscovery(
        timeout: TimeInterval,
        targetName: String?
    ) async throws -> DiscoveredSensor {
        let timeoutTask = Task { [scanner] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            scanner.stopScan()
        }
        defer {
            timeoutTask.cancel()
            scanner.stopScan()
        }

        let stream = scanner.startScan(filter: [LibreSensorGATT.serviceUUID])
        var best: DiscoveredSensor?
        for await found in stream {
            if let targetName {
                if Self.normalizedBLEAddress(found.name) == targetName {
                    return found
                }
                // Keep the strongest non-target advert as a fallback.
                if best == nil || found.rssi > best!.rssi {
                    best = found
                }
                continue
            }
            return found
        }
        guard let best else {
            throw DirectReaderError.bleNotFound
        }
        return best
    }

    // MARK: Data-plane listener

    private func startListener(_ sensorSession: SensorSession) {
        listenerTask?.cancel()
        guard let crypto else { return }
        let assembler = self.assembler!
        var loggedFirstNotify = false
        var loggedFirstFrame = false
        var decryptFailures = 0
        listenerTask = Task { [weak self, sensorSession] in
            for await event in sensorSession.notifications() {
                if !loggedFirstNotify {
                    loggedFirstNotify = true
                    clog("LISTENER first notify on \(event.characteristic.uuidString) (\(event.fragment.count)B)")
                }
                guard let channel = DataPlaneChannel(uuidString: event.characteristic.uuidString) else {
                    continue
                }
                self?.lastNotifyAt = event.receivedAt
                guard let frameRaw = assembler.feed(fragment: event.fragment, channel: channel) else {
                    continue // partial glucoseData fragment, buffered by the assembler
                }
                do {
                    let frame = try DataFrame.parse(frameRaw)
                    let packet = try DataPlaneDecoder(crypto: crypto).decrypt(frame: frame, channel: channel)
                    if !loggedFirstFrame {
                        loggedFirstFrame = true
                        clog("LISTENER first decrypted frame: channel=\(channel) kind=\(String(describing: packet.kind)) payload=\(Self.payloadName(packet.payload))")
                    }
                    self?.handlePacket(packet, receivedAt: event.receivedAt)
                } catch {
                    decryptFailures += 1
                    if decryptFailures == 1 || decryptFailures % 25 == 0 {
                        clog("LISTENER decrypt failure #\(decryptFailures) on \(event.characteristic.uuidString): \(error)")
                    }
                }
            }
            // Notify stream ended = link dropped.
            clog("LISTENER notify stream ended (link dropped)")
            self?.handleLinkDropped()
        }
    }

    private func handleLinkDropped() {
        guard listenerTask != nil else { return }
        listenerTask = nil
        setLink(false)
        if backfillTask != nil {
            // The backfill task is still finishing against a (now dead) link.
            // scheduleReconnect() would refuse (it guards on backfillTask ==
            // nil), so remember to reconnect as soon as it clears.
            reconnectPending = true
            clog("link dropped while backfill in flight — reconnect deferred until backfill clears")
            return
        }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !cancelled, hasSavedState else { return }
        guard listenerTask == nil, backfillTask == nil else { return }
        reconnectAttempt += 1
        // Persistent: a paired sensor should be re-acquired on its own. The
        // app runs with the bluetooth-central background mode, so this loop
        // keeps healing the link while the phone is locked too. Cadence:
        // quick for the first few tries (typical app-suspension drops), then
        // a steady 30 s — the sensor only answers when its connection window
        // is open, so a scan can miss one round and hit the next.
        let delay: TimeInterval
        switch reconnectAttempt {
        case 1: delay = 2
        case 2: delay = 4
        case 3: delay = 8
        case 4: delay = 16
        default: delay = 30
        }
        if reconnectAttempt <= 4 {
            status("Link lost — reconnecting in \(Int(delay)) s…")
        } else if reconnectAttempt == 5 {
            status("Still searching for the sensor — trying every 30 s…")
        }
        clog("scheduleReconnect #\(reconnectAttempt) in \(Int(delay)) s")
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !self.cancelled, !self.linkActive else { return }
            self.reconnect()
        }
    }

    // MARK: Backfill (24 h history so the chart is filled immediately)

    /// Sequential data-plane re-arm (reference bootstrap order): off→on per
    /// channel, patchControl first, 90 ms settles. MUST run exactly once per
    /// connection, and as early as possible — the sensor stays silent (and
    /// drops the link) until each data-plane CCCD gets a fresh write, and iOS
    /// retains a characteristic's CCCD across a reconnect to the same
    /// peripheral, so a bare setNotify(true) short-circuits (no CCCD write)
    /// and the sensor stays un-armed. One pass only: re-arming patchControl
    /// repeatedly around each backfill write (or via a parallel refresh) made
    /// the write reject with "Unknown ATT error" [0xfd].
    private func rearmDataPlane(_ sensorSession: SensorSession) async {
        let rearmOrder: [(String, CBUUID)] = [
            ("patchControl", LibreSensorGATT.Char.patchControl),
            ("eventLog", LibreSensorGATT.Char.eventLog),
            ("factoryData", LibreSensorGATT.Char.factoryData),
            ("glucoseData", LibreSensorGATT.Char.glucoseData),
            ("patchStatus", LibreSensorGATT.Char.patchStatus),
        ]
        for (name, uuid) in rearmOrder {
            // The link dropping mid-re-arm means every remaining re-arm will
            // just time out against a dead connection — stop and let the
            // deferred reconnect (set by handleLinkDropped) re-pair cleanly.
            guard linkActive else {
                clog("rearm: aborted at \(name) — link is down, deferring to reconnect")
                return
            }
            do {
                try await sensorSession.setNotify(false, for: uuid, timeout: 10)
                try await Task.sleep(for: .milliseconds(90))
                try await sensorSession.setNotify(true, for: uuid, timeout: 10)
                clog("rearm: \(name) off→on ok")
                try await Task.sleep(for: .milliseconds(90))
            } catch {
                clog("rearm: \(name) failed: \(error)")
            }
        }
    }

    private func startBackfill(
        _ sensorSession: SensorSession,
        crypto: DataPlaneCrypto,
        authorizedLifeCount: UInt16?,
        backfillNeeded: Bool
    ) {
        backfillTask?.cancel()
        backfillTask = Task { [weak self, sensorSession] in
            guard let self else { return }
            // Re-arm the data plane IMMEDIATELY, before waiting for any
            // streamed data. The sensor stays silent — and drops the
            // connection — until each data-plane CCCD gets a fresh write, so
            // waiting for a life count (which only arrives once the stream is
            // armed) is a chicken-and-egg: a fresh device with no saved
            // samples would time out the wait, the sensor would drop, and the
            // re-arm would then run against a dead link. (This is why the same
            // code worked on a device that already had a saved life count —
            // the wait was skipped there and the re-arm landed in time.)
            await self.rearmDataPlane(sensorSession)
            // Now wait a bit for the first patchStatus/realtime to learn the
            // current life count. Bail early if the link dies during the wait.
            var currentLC: UInt16? = self.state?.lastGlucoseLifeCount
            if currentLC == nil {
                for _ in 0..<45 {
                    if let lc = self.state?.lastGlucoseLifeCount {
                        currentLC = lc
                        break
                    }
                    if !self.linkActive { break }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            let start: UInt16
            if let currentLC {
                // Re-fetch a small overlap around the last known value — the
                // 24 h of history arrives in 5-minute pages.
                start = max(0, currentLC - 1440)
            } else if let authorizedLifeCount {
                // No life count observed yet: the Phase-6 nonce prefix IS the
                // sensor's current life count; look back ~3 h of committed data.
                start = authorizedLifeCount > 180 ? authorizedLifeCount - 180 : 0
            } else {
                start = 0
            }
            await self.runBackfill(via: sensorSession, crypto: crypto, fromLifeCount: start, backfillNeeded: backfillNeeded)
            // If the link dropped while we were busy, handleLinkDropped
            // deferred the reconnect (backfillTask was still set). Re-arm it
            // now that we're clearing.
            let pending = self.reconnectPending
            self.reconnectPending = false
            self.backfillTask = nil
            if pending, !self.linkActive {
                self.scheduleReconnect()
            }
        }
    }

    private func runBackfill(
        via session: SensorSession,
        crypto: DataPlaneCrypto,
        fromLifeCount lifeCount: UInt16,
        backfillNeeded: Bool
    ) async {
        // The data-plane re-arm now runs once, up front, in startBackfill
        // (BEFORE the life-count wait), because the sensor stays silent until
        // its CCCDs are re-armed. See rearmDataPlane().
        guard backfillNeeded else {
            // Fast-path reconnect: no hole to fill. The reference never
            // issues backfill commands on a cached reconnect, and our data
            // is complete — just stream.
            clog("backfill: skipped (no gap — data complete)")
            status("Live — readings update about once a minute.")
            return
        }

        status("Filling in missing history…")
        // Field-verified behavior (2026-11-11, this sensor): the sensor's
        // GATT server rejects the historical/clinical backfill COMMAND from
        // this host with "Unknown ATT error" [0xfd] for EVERY window size
        // tested (24 h down to the reference's own 10-min overlap, seq
        // 0x0001-0x0010, cached 0x11 and full 03 03 alike), while realtime
        // frames decrypt fine. The reference corroborates the gate: it only
        // backfills on first-pair and never on reconnect. So do ONE quick
        // bounded attempt (the reference's 10-min overlap — it also seeds
        // a few 5-min pages for chart continuity) and rely on the CLINICAL
        // re-subscribe burst for small gaps; a multi-hour outage can only
        // be bounded by keeping the link alive (BG link-keeper), not by
        // backfill.
        let quietSeconds: TimeInterval = 5
        var sequence: UInt16 = 0x0001

        func writeBackfillCommand(_ command: PatchControlCommand, sequence seq: UInt16) async throws {
            let frame = try crypto.encrypt(
                plaintext: command.plaintext,
                sequence: seq,
                kind: .patchControlWrite
            )
            try await session.writeRaw(frame.raw, to: LibreSensorGATT.Char.patchControl, timeout: 5)
        }

        // ── Historical: one bounded attempt (10-min overlap) ──────────────
        do {
            try await session.setNotify(false, for: LibreSensorGATT.Char.historicData, timeout: 10)
            try await Task.sleep(for: .milliseconds(90))
            try await session.setNotify(true, for: LibreSensorGATT.Char.historicData, timeout: 10)
            try await Task.sleep(for: .milliseconds(90))
            let fromLC: UInt16 = lifeCount >= 10 ? lifeCount - 10 : 0
            do {
                try await writeBackfillCommand(
                    .historicalBackfillGreaterEqual(lifeCount: fromLC),
                    sequence: sequence
                )
                clog("backfill: historical request sent (10-min overlap, from lc \(fromLC))")
            } catch {
                clog("backfill: historical request rejected (expected on this sensor): \(error)")
            }
            let pagesBefore = historicalPageCount
            let waitStart = Date()
            while true {
                let now = Date()
                let gotPages = historicalPageCount > pagesBefore
                if gotPages, now.timeIntervalSince(lastHistoricalPageAt) >= quietSeconds { break }
                if now.timeIntervalSince(waitStart) >= 15 { break }
                try? await Task.sleep(for: .seconds(0.25))
            }
            clog("backfill: historical wait over — \(historicalPageCount) pages total (+\(historicalPageCount - pagesBefore))")
        } catch {
            clog("backfill: historical FAILED: \(error)")
        }
        try? await session.setNotify(false, for: LibreSensorGATT.Char.historicData, timeout: 10)

        // ── Clinical stream (per-minute records) ──────────────────────────
        // The sensor BUFFERS per-minute clinical records while the host is
        // disconnected and replays the buffered window in a burst on
        // re-subscribe (the designed minute-resolution gap-fill; field
        // testing: 38+ contiguous records within seconds of reconnect after
        // a multi-tens-of-minutes outage). The burst is triggered by the
        // CCCD off→on — NOT by the patchControl command — so the wait runs
        // regardless of whether that command is accepted.
        do {
            try await session.setNotify(false, for: LibreSensorGATT.Char.clinicalData, timeout: 10)
            try await Task.sleep(for: .milliseconds(90))
            try await session.setNotify(true, for: LibreSensorGATT.Char.clinicalData, timeout: 10)
            clog("backfill: clinicalData CCCD enabled (waiting for burst replay)")
            try await Task.sleep(for: .milliseconds(90))
            let recordsBefore = clinicalRecordCount
            let waitStart = Date()
            while true {
                let now = Date()
                let got = clinicalRecordCount > recordsBefore
                if got, now.timeIntervalSince(lastClinicalRecordAt) >= quietSeconds { break }
                if now.timeIntervalSince(waitStart) >= 15 { break }
                try? await Task.sleep(for: .seconds(0.25))
            }
            clog("backfill: clinical wait over — \(clinicalRecordCount) records total (+\(clinicalRecordCount - recordsBefore))")
        } catch {
            clog("backfill: clinical CCCD FAILED: \(error)")
        }
        try? await session.setNotify(false, for: LibreSensorGATT.Char.clinicalData, timeout: 10)

        clog("backfill: complete — store now \(sampleCount()) points")
        status("Live — readings update about once a minute.")
    }

    // MARK: Packet handling

    private func handlePacket(_ packet: DataPlaneDecodedPacket, receivedAt: Date) {
        // Absolute date from the sensor activation epoch + lifeCount minutes.
        // Read fresh per call: anchor recovery may set the anchor mid-session
        // (the old captured-let copy went stale and dropped every post-anchor
        // frame until the next handlePacket).
        // nil when activation time is unknown — the sample CANNOT be placed on
        // the timeline, so it is skipped (the restore path drops such rows too).
        // Falling back to `receivedAt` would misdate every undatable sample to
        // "now", corrupting trend direction, stats windows, and the chart.
        func dateFor(lifeCount: UInt16) -> Date? {
            guard let activationSeconds = state?.activationTimeSeconds else { return nil }
            return Date(timeIntervalSince1970: Double(activationSeconds) + Double(lifeCount) * 60)
        }

        // ── Anchor recovery (the "Listening… forever" fix) ────────────────
        // A state without activationTimeSeconds (an NFC activation response
        // whose timestamp field was missing/implausible) makes dateFor nil for
        // EVERY frame: samples are silently dropped and the phase never leaves
        // .listening even while realtime frames decrypt fine. The Phase-6
        // nonce prefix (phase6NoncePrefix) is the sensor's CURRENT life count
        // at authorization time, so for a realtime frame we can recover the
        // anchor as receivedAt - lc x 60 s. This is NOT the "misdate
        // everything to now" failure the dateFor comment warns about: the
        // anchor is reconstructed from the sensor's OWN minute counter, so
        // once it exists every later frame (including replayed clinical/
        // historical ones) maps to its TRUE historical time. Only the frame
        // that performs the recovery is approximated, and only to its true
        // minute (realtime frames ARE the newest data).
        //
        // The SECOND anchor source needs no frame at all: the Phase-6 nonce
        // prefix IS the sensor's current life count at authorization time,
        // and by then we are link-active — so `connectAndAuthorize` anchors
        // immediately from (now - prefix x 60 s). This one is what actually
        // un-sticks the field case: without it the clinical burst (which
        // starts arriving right after the re-arm, BEFORE the first realtime
        // frame) would still be undatable, and the app would stay on
        // "Listening…" until the next 5-minute realtime frame happened to
        // land. The frame-level recovery below remains as a belt-and-braces
        // path for states whose prefix was lost.
        //
        // Note: `phase6NoncePrefix` here is the instance property (set in
        // connectAndAuthorize before the listener starts); the handshake-local
        // variable was removed so there is exactly one source of truth.

        switch packet.payload {
        case .realtimeGlucose(let reading):
            clog("DATA first realtime: lc=\(reading.lifeCount) mgdl=\(String(describing: reading.currentGlucoseMgDL)) valid=\(reading.isCurrentGlucoseValid)")
            if let mg = reading.currentGlucoseMgDL, mg > 0 {
                if let date = dateFor(lifeCount: reading.lifeCount) {
                    record(lifeCount: reading.lifeCount, mg: mg, date: date)
                } else if recoverAnchorIfNeeded(
                    frameLifeCount: reading.lifeCount,
                    phase6Prefix: phase6NoncePrefix,
                    receivedAt: receivedAt
                ) {
                    // Anchor was just recovered from this frame — place it at
                    // its TRUE date now (dateFor would still have been nil).
                    if let date = dateFor(lifeCount: reading.lifeCount) {
                        record(lifeCount: reading.lifeCount, mg: mg, date: date)
                    }
                }
                var s = state
                s?.lastGlucoseLifeCount = reading.lifeCount
                s?.lastGlucoseMgDL = mg
                state = s
            }

        case .clinicalReadingRecord(let record):
            // Count every clinical record (the clinical backfill burst
            // re-emits per-minute records for the whole buffered window,
            // including minutes that don't change the store — the count is
            // what tells the backfill wait when the burst is over).
            self.lastClinicalRecordAt = receivedAt
            self.clinicalRecordCount += 1
            if let mg = record.currentGlucoseMgDL, mg > 0,
               let date = dateFor(lifeCount: record.lifeCount) {
                self.record(lifeCount: record.lifeCount, mg: mg, date: date)
            }

        case .historicalReadingPage(let page):
            self.lastHistoricalPageAt = receivedAt
            for sample in page.samples {
                if let mg = sample.glucoseMgDL, mg > 0,
                   let date = dateFor(lifeCount: sample.lifeCount) {
                    record(lifeCount: sample.lifeCount, mg: mg, date: date)
                }
            }

        case .patchStatus(let status):
            let ageMinutes = Int(status.currentLifeCount)
            let expired = !status.isPatchStateActive && status.isPatchStateExpiredOrError
            if ageMinutes > 0 {
                // Belt-and-braces anchor recovery: patchStatus is the sensor's
                // OWN current life count, so it can anchor too (the realtime
                // path and the authorization-time recovery are the primary
                // ones; this covers a lost prefix).
                if state?.activationTimeSeconds == nil, ageMinutes >= 0,
                   let anchor = Self.recoveredActivationSeconds(
                       lifeCount: UInt16(ageMinutes), now: receivedAt
                   ) {
                    var st = state
                    st?.activationTimeSeconds = UInt32(anchor)
                    state = st
                    clog("Anchor recovered from patchStatus lc=\(ageMinutes): activationTimeSeconds=\(anchor)")
                }
                var s = state
                let asU16 = UInt16(min(max(ageMinutes, 0), 65535))
                let previous = s?.lastGlucoseLifeCount ?? 0
                s?.lastGlucoseLifeCount = max(previous, asU16)
                state = s
                onSensorMeta?(ageMinutes, expired)
            } else {
                onSensorMeta?(state?.lastGlucoseLifeCount.map { Int($0) }, false)
            }

        case .raw:
            break
        }
    }

    /// Recover the activation anchor from a realtime frame when the saved state
    /// lacks one (the "Listening… forever" fix). The Phase-6 nonce prefix is
    /// the sensor's life count at authorization time; a realtime frame whose
    /// life count is at (or one behind) that count IS the sensor's newest
    /// data, so `receivedAt - lifeCount x 60 s` reconstructs the activation
    /// epoch. Once set, every later frame (including replayed clinical and
    /// historical ones) maps to its TRUE historical time — this is NOT the
    /// "misdate everything to now" failure the dateFor comment warns about,
    /// because the anchor comes from the sensor's own minute counter, not from
    /// wall-clock guessing. Returns true when the anchor was (re)established.
    @discardableResult
    private func recoverAnchorIfNeeded(
        frameLifeCount: UInt16,
        phase6Prefix: UInt16?,
        receivedAt: Date
    ) -> Bool {
        guard state?.activationTimeSeconds == nil,
              let prefix = phase6Prefix,
              let anchor = Self.recoverActivationSeconds(
                  lifeCount: frameLifeCount,
                  authorizedLifeCount: prefix,
                  receivedAt: receivedAt
              ) else { return false }
        var s = state
        s?.activationTimeSeconds = UInt32(anchor)
        state = s
        clog("Anchor recovered from realtime lc=\(frameLifeCount) (phase6 prefix=\(prefix)): activationTimeSeconds=\(anchor)")
        return true
    }

    /// The activation epoch (seconds since 1970) implied by a life count, or
    /// nil when the frame is too stale to anchor from or the result is not a
    /// plausible epoch. `authorizedLifeCount` is the Phase-6 nonce prefix (the
    /// sensor's life count at authorization time); `frameLifeCount` must be at
    /// or one behind it — a bigger gap means a stale replayed frame whose
    /// "now" assumption would misdate it. Plausible-epoch guard matches the
    /// NFC path (1_550_000_000...2_060_000_000, ~2019…2035).
    nonisolated static func recoverActivationSeconds(
        lifeCount: UInt16,
        authorizedLifeCount: UInt16,
        receivedAt: Date
    ) -> Int? {
        // Only trust frames at (or one behind) the authorized count. The
        // bound is authorizedLifeCount - 1, floored at 0 so a prefix of 0
        // (a just-authorized sensor) can't underflow to UInt16.max.
        let floor: UInt16 = authorizedLifeCount > 0 ? authorizedLifeCount - 1 : 0
        guard lifeCount >= floor else { return nil }
        let anchor = receivedAt.timeIntervalSince1970 - Double(lifeCount) * 60
        guard (1_550_000_000...2_060_000_000).contains(anchor) else { return nil }
        return Int(anchor)
    }

    /// Init-time self-heal: reconstruct the activation epoch from a persisted
    /// life count (no authorization-time frame available here). Same plausibility
    /// guard as the NFC path.
    nonisolated static func recoveredActivationSeconds(lifeCount: UInt16, now: Date) -> Int? {
        let anchor = now.timeIntervalSince1970 - Double(lifeCount) * 60
        guard (1_550_000_000...2_060_000_000).contains(anchor) else { return nil }
        return Int(anchor)
    }

    private func record(lifeCount: UInt16, mg: UInt16, date: Date) {
        storeLock.lock()
        sampleStore[lifeCount] = (mg, date)
        let all = sampleStore
        storeLock.unlock()
        persistSamples(all)
        emitSamples(all)
    }

    private func sampleCount() -> Int {
        storeLock.lock()
        defer { storeLock.unlock() }
        return sampleStore.count
    }

    private func emitSamples(_ all: [UInt16: (mg: UInt16, date: Date)]) {
        let rows = all
            .filter { Date().timeIntervalSince($0.value.date) <= Self.window }
            .sorted { $0.value.date < $1.value.date }
            .map { GlucoseSample(date: $0.value.date, mgdl: Double($0.value.mg)) }
        onSamples?(rows)
    }

    private func persistSamples(_ all: [UInt16: (mg: UInt16, date: Date)]) {
        do {
            let data = try JSONEncoder().encode(
                all.map { StoredSampleRow(lifeCount: $0.key, mgdl: $0.value.mg) }
            )
            UserDefaults.standard.set(data, forKey: Self.samplesKey)
        } catch {
            // Surface a persistent persistence failure instead of silently
            // losing the on-disk sample cache (samples stay in memory).
            clog("LIBRE persistSamples failed: \(error.localizedDescription)")
        }
    }

    private struct StoredSampleRow: Codable {
        let lifeCount: UInt16
        let mgdl: UInt16
    }

    // MARK: Teardown + helpers

    private func teardownSession() {
        listenerTask?.cancel()
        listenerTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        reconnectPending = false
        // The prefix belongs to the torn-down session's handshake; a fresh
        // authorization recomputes it. Leaving it would let a stale prefix
        // anchor a later session.
        phase6NoncePrefix = nil
        if let session {
            scanner.disconnect(session)
        }
        self.session = nil
        self.crypto = nil
        self.assembler = nil
        setLink(false)
    }

    private func setLink(_ active: Bool) {
        guard linkActive != active else { return }
        linkActive = active
        if active { reconnectAttempt = 0 }
        onLink?(active)
    }

    private func status(_ text: String) {
        onStatus?(text)
    }

    private func persist() {
        guard let state else { return }
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.stateKey)
        }
    }

    // MARK: Error classification

    private static func classifyNFCError(_ error: Libre3NFCError) -> DirectReaderError {
        if looksLikeReceiverMismatch(error) {
            return .nfcReceiverMismatch
        }
        switch error {
        case .readerUnavailable: return .nfcUnavailable
        case .noTag: return .nfcNoTag
        case .multipleTags: return .nfcReadFailed("more than one tag detected — move other cards/tags away")
        case .nonISO15693Tag: return .nfcReadFailed("tag is not a supported sensor")
        case .sessionAlreadyActive: return .nfcCancelled
        case .invalidActivationResponse(let raw):
            // Not a 0xB1 mismatch but an unexpected frame. Surface the exact
            // bytes so a new rejection variant is diagnosable from the UI.
            return .nfcReadFailed("sensor returned an unexpected pairing response (\(hexOf(raw)))")
        case .invalidActivationResponseForPatch(_, _, let raw):
            return .nfcReadFailed("sensor rejected the activation (\(hexOf(raw)))")
        case .invalidPatchInfo(let raw):
            return .nfcReadFailed("couldn't read the sensor tag (\(hexOf(raw)))")
        default: break
        }
        return .nfcReadFailed(error.description)
    }

    private static func hexOf(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func payloadName(_ payload: DataPlaneDecodedPayload) -> String {
        switch payload {
        case .realtimeGlucose: return "realtimeGlucose"
        case .patchStatus: return "patchStatus"
        case .historicalReadingPage: return "historicalReadingPage"
        case .clinicalReadingRecord: return "clinicalReadingRecord"
        case .raw: return "raw"
        @unknown default: return "unknown"
        }
    }

    /// 0xB1 arrives as a short error frame (flag 0x01, code byte 0xB1) where a
    /// 19-byte pairing response is expected. It is raised as
    /// `.invalidActivationResponseForPatch` (activation command) or
    /// `.invalidActivationResponse` (raw), both carrying the raw bytes.
    static func looksLikeReceiverMismatch(_ error: Libre3NFCError) -> Bool {
        let raw: Data?
        switch error {
        case .invalidActivationResponse(let data):
            raw = data
        case .invalidActivationResponseForPatch(_, _, let data):
            raw = data
        default:
            return false
        }
        guard let raw else { return false }
        var body = raw
        while let first = body.first, first == 0x00 || first == 0xA5 {
            body.removeFirst()
        }
        guard !body.isEmpty else { return false }
        // The receiver-mismatch error is a short frame whose payload is the
        // flag byte 0x01 followed by code 0xB1 — or, on some firmwares, just
        // the 0xB1 code after the 00/A5 header. A genuine success is always a
        // 19-byte `00 A5 00 …` frame (already rejected upstream), so matching
        // a short 0xB1 frame here cannot false-positive.
        if body.count >= 2, body[body.startIndex] == 0x01, body[body.startIndex + 1] == 0xB1 {
            return true
        }
        if body.count == 1, body[body.startIndex] == 0xB1 {
            return true
        }
        return false
    }

    // MARK: Small utilities

    private static func normalizedBLEAddress(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.filter { $0.isHexDigit }.uppercased()
        return normalized.isEmpty ? nil : normalized
    }

    nonisolated private static func secureRandom(count: Int) throws -> Data {
        guard count >= 0 else { throw DirectReaderError.randomFailed }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, rawBuffer.count, baseAddress)
        }
        guard status == errSecSuccess else { throw DirectReaderError.randomFailed }
        return Data(bytes)
    }
}
