package com.dsikic.cluecose.libre

import android.annotation.SuppressLint
import android.app.Application
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.Context
import android.os.Build
import android.util.Base64
import android.util.Log
import com.dsikic.cluecose.LinkKeeperService
import com.dsikic.cluecose.app.tables.AssetsTablesSource
import com.dsikic.cluecose.ble.DataCharRef
import com.dsikic.cluecose.ble.DataPlaneListener
import com.dsikic.cluecose.ble.DiscoveredSensor
import com.dsikic.cluecose.ble.GattSession
import com.dsikic.cluecose.ble.SensorScanner
import com.dsikic.cluecose.ble.SensorScanError
import com.dsikic.cluecose.core.crypto.FirstPairConfig
import com.dsikic.cluecose.core.dataplane.DataPlaneCrypto
import com.dsikic.cluecose.core.dataplane.DataPlanePacketKind
import com.dsikic.cluecose.core.dataplane.DataPlaneDecodedPacket
import com.dsikic.cluecose.core.dataplane.DataPlaneDecodedPayload
import com.dsikic.cluecose.core.dataplane.PatchControlCommand
import com.dsikic.cluecose.core.nfc.Libre3ReceiverID
import com.dsikic.cluecose.core.nfc.NfcPairLadder
import com.dsikic.cluecose.core.pairing.PairingFlow
import com.dsikic.cluecose.core.pairing.Phase5KeySchedule
import com.dsikic.cluecose.core.pairing.PhoneCert
import com.dsikic.cluecose.core.pairing.SessionKey
import com.dsikic.cluecose.core.pairing.secureRandomData
import com.dsikic.cluecose.core.tables.TablesSource
import com.dsikic.cluecose.nfc.NfcActivationReader
import com.dsikic.cluecose.ui.GlucoseRepository
import com.dsikic.cluecose.ui.GlucoseRepository.Event
import com.dsikic.cluecose.ui.GlucoseSample
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * The real BLE-backed glucose source (Android mirror of iOS
 * `LibreDirectReader`):
 *
 *   NFC tap (NfcV) → sensor identity + BLE PIN → scan (75 s) → GATT connect →
 *   security handshake (cached 0x11 reconnect first when the stored data is
 *   complete, full 03 03 first-pair otherwise) → encrypted data plane →
 *   live glucose stream + 24 h backfill.
 *
 * Threading: every blocking step (scan, handshake, backfill waits, reconnect
 * sleeps) runs on the single "cluecose-repo" worker thread. GATT callbacks
 * arrive on GattSession's executor and are dispatched to the data-plane
 * listener from there; UI events flow out through [GlucoseRepository.Listener]
 * on whichever thread produced them (the ViewModel's StateFlow is
 * thread-safe).
 *
 * Persistence (SharedPreferences, base64-of-JSON — mirroring iOS
 * `UserDefaults` data):
 *   `cluecose.libre.directState`   — the paired-sensor state (incl. the
 *   16-byte Phase-5 raw key that enables the fast cached reconnect),
 *   `cluecose.libre.directSamples` — lifeCount → mg/dL rows (dates are
 *   recomputed from the activation time at load),
 *   `cluecose.libre.accountlessID` — this install's stable receiver UUID.
 */
class RealGlucoseRepository(
    private val app: Application,
    private val tablesSource: TablesSource = AssetsTablesSource(app.assets),
) : GlucoseRepository {

    // MARK: Events

    @Volatile
    override var listener: GlucoseRepository.Listener = GlucoseRepository.Listener {}

    /** Set by MainActivity (reader mode needs the Activity). Null = NFC unavailable. */
    @Volatile
    var nfcReader: NfcActivationReader? = null

    // MARK: State

    // Eager (not `by lazy`): [state]'s initializer calls [loadState], which
    // reads [prefs] — a lazy delegate assigned later in the constructor body
    // is still null at that point (NPE on first launch).
    private val prefs: android.content.SharedPreferences =
        app.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    /**
     * AIF-69: the pairing-history file — dedicated, secret-free, and scoped
     * to backup extraction by res/xml/backup_rules.xml +
     * res/xml/data_extraction_rules.xml (the state/samples prefs hold the
     * BLE PIN and Phase-5 key and stay OUT of backup; this file rides it).
     */
    private val sensorHistoryFile = java.io.File(app.filesDir, SensorHistoryStore.FILE_NAME)

    private var state: DirectSensorState? = loadState()
        private set(value) {
            field = value
            if (value != null) saveState()
        }

    /**
     * lifeCount → (mg/dL, dateMs). Life count is unique per sensor, so
     * realtime, clinical and historical sources merge + dedupe by it. Touched
     * from the GATT executor (packet ingestion) and the worker (gap checks,
     * forget) — guarded by [storeLock].
     */
    private val sampleStore = HashMap<Int, Pair<Int, Long>>()
    private val storeLock = Any()

    private val sensorScanner = SensorScanner(app)
    private val sessionKeyInstance = SessionKey(Phase5KeySchedule(tablesSource))

    /** AIF-69: the last-5 pairing history as loaded/persisted (newest first). */
    @Volatile
    var sensorHistory: List<String> = SensorHistoryStore.load(sensorHistoryFile).canonical()
        private set

    init {
        // Upgrade seeding (O7): a pre-AIF-69 install with a persisted pairing
        // state gets exactly one seeded entry (its current serial); an unpaired
        // install stays empty. Never invents.
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(sensorHistoryFile, state?.serialNumber)
        sensorHistory = SensorHistoryStore.load(sensorHistoryFile).canonical()
        // Install the vendored runtime tables into the object-level seam the
        // first-pair VM (builder633fa8 / native-ephemeral generation) reads.
        // `:core` JVM tests install their own ClasspathTablesSource; the app
        // installs the APK assets. Idempotent — a test-provided source wins.
        if (FirstPairConfig.tablesSource == null) {
            FirstPairConfig.tablesSource = tablesSource
        }
    }

    // MARK: Worker / lifecycle flags

    /**
     * The single repository thread. Serializes connect attempts, NFC pair
     * connects, teardown, and (scheduled) reconnect attempts; the backoff
     * delay is a SCHEDULED task, so it never blocks the thread.
     */
    private val worker = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "cluecose-repo").apply { isDaemon = true }
    }

    /** True while stopped/forget — the reconnect loop stops honoring drops. */
    @Volatile private var cancelled = true

    /** Bumped on stop/forget/nfc-pair so a sleeping reconnect aborts. */
    @Volatile private var generation = 0

    /**
     * Set by [nfcPair] (main thread) BEFORE the reader-arming task is queued
     * on [worker] — which may be busy for minutes inside a reconnect cycle
     * (pair22 08:13: the arm task queued at :51.840 only ran at 08:19:03,
     * after the user's hold, so the framework's default tag handler grabbed
     * the sensor and the exchange timed out). The in-flight
     * [connectAndAuthorize] checks this between attempts (and the scan's
     * latch is interruptible) and hands the thread back to the queue
     * immediately, tearing its session down first so no zombie GATT link
     * races the fresh NFC connect.
     */
    @Volatile private var nfcPairRequested = false

    @Volatile private var gatt: GattSession? = null

    @Volatile private var linkActive = false
    @Volatile private var isWorking = false
    @Volatile private var nfcPairInFlight = false
    /** A reconnect attempt is pending or running (or the link is up). Guards against a second loop. */
    @Volatile private var reconnecting = false
    @Volatile private var samplesEmitted = false

    /**
     * The receiver ID the sensor's CURRENT owner used to activate it,
     * little-endian hex (e.g. the Cluecose iOS install's stable accountless
     * receiver ID — a different Android install generates its own UUID, so its
     * accountless ID is rejected with 0xB1 until the sensor is re-bound).
     * Presented FIRST by the [nfcPair] candidate ladder; the install's own
     * accountless ID is the fallback. Mirrors iOS's account-ID field, but for
     * a Cluecose install rather than an Abbott app.
     */
    @Volatile
    var nfcOwnerReceiverIdLEHex: String? = prefs.getString(OWNER_RECEIVER_ID_KEY, null)
        set(value) {
            field = value
            prefs.edit().apply {
                if (value == null) remove(OWNER_RECEIVER_ID_KEY) else putString(OWNER_RECEIVER_ID_KEY, value)
                apply()
            }
        }

    /**
     * The LibreView Account ID (a UUID) of the OTHER app the sensor was
     * activated with — the Android mirror of iOS `libreViewAccountID`. When
     * set, its two Abbott folds join the candidate ladder (after the own ID,
     * before the raw other-Cluecose-install ID). Persisted.
     */
    @Volatile
    var nfcOwnerAccountID: String? = prefs.getString(OWNER_ACCOUNT_ID_KEY, null)
        set(value) {
            field = value
            prefs.edit().apply {
                if (value.isNullOrEmpty()) remove(OWNER_ACCOUNT_ID_KEY) else putString(OWNER_ACCOUNT_ID_KEY, value)
                apply()
            }
        }

    /** The candidate ladder for the in-flight pair (own ID first). */
    @Volatile private var receiverCandidates: List<NfcPairLadder.Candidate> = emptyList()
    @Volatile private var receiverCandidateIndex = 0

    @Volatile private var reconnectAttempt = 0 // worker + reconnect threads (backoff counter only)

    init {
        loadSamples()
    }

    // MARK: GlucoseRepository

    override fun startListening() {
        cancelled = false
        val saved = state
        if (saved == null) {
            // The reader is NOT armed yet — `enableReaderMode` only runs in
            // [nfcPair] (the "Pair with NFC tap" tap). Claiming "armed" here
            // showed a stale "reader is armed" line next to an "NFC is off"
            // rejection on the Sony.
            emit(Event.NfcAwaiting(false))
            emit(
                Event.Status(
                    "No sensor paired yet — tap “Pair with NFC tap”, then hold the top of the phone to the sensor.",
                ),
            )
            return
        }
        worker.execute {
            runCatching {
                if (cancelled || linkActive || reconnecting || isWorking) return@runCatching
                emitStoredSamplesOnce()
                reconnecting = true
                try {
                    connectAndAuthorize(saved.blePIN, saved.bleAddress, saved, allowCached = true)
                } catch (e: Exception) {
                    // An NFC tap may have preempted the cycle (the throw is
                    // the preemption, not the sensor) — the NFC connect owns
                    // the thread now; don't report or reschedule.
                    if (nfcPairRequested || nfcPairInFlight) {
                        Log.i(TAG, "reconnect cycle yielded to NFC pair (${e.message})")
                        return@runCatching
                    }
                    Log.w(TAG, "reconnect failed: ${e.message}")
                    teardownSession() // discard the half-open GATT session, if any
                    emit(Event.Status("Reconnect failed: ${shortError(e)}"))
                    scheduleReconnect()
                }
            }
        }
    }

    override fun stopListening() {
        cancelled = true
        generation += 1
        isWorking = false
        nfcPairInFlight = false
        reconnecting = false
        worker.execute {
            nfcReader?.stop()
            teardownSession()
        }
    }

    override fun nfcPair() {
        val reader = nfcReader
        // A rejected tap must clear any prior "reader armed" state — otherwise
        // the NFC box keeps claiming the reader is armed while the status line
        // says the tap was rejected (observed on the Sony).
        emit(Event.NfcAwaiting(false))
        // "Scan a sensor that's ours → keep working, change nothing" (iOS
        // GlucoseModel.pair()): a re-tap while a sensor is paired resumes the
        // stored session over BLE instead of re-running the NFC activation —
        // an activation on an already-paired sensor rotates its BLE PIN for no
        // reason, and the fresh 03 03 that follows is the one thing that can
        // poison the sensor's session. To pair a DIFFERENT sensor while one is
        // paired: Settings → Forget sensor, then tap the new one. The same
        // applies to a stale cached session that won't resume.
        val saved = state
        if (saved != null) {
            Log.i(TAG, "nfcPair: already paired — resuming the stored session, no re-activation")
            emit(
                Event.Status(
                    "This sensor is already paired here — resuming it without re-pairing. " +
                        "To pair a different sensor: Settings → Forget sensor, then tap the new one.",
                ),
            )
            if (!linkActive && !reconnecting) {
                cancelled = false
                reconnecting = true
                worker.execute {
                    runCatching {
                        connectAndAuthorize(saved.blePIN, saved.bleAddress, saved, allowCached = true)
                    }.onFailure { e ->
                        Log.w(TAG, "resume after re-tap failed: ${e.message}")
                        teardownSession()
                        emit(Event.Status("Reconnect failed: ${shortError(e)}"))
                        scheduleReconnect()
                    }
                }
            }
            return
        }
        if (reader == null) {
            emit(Event.Status("NFC is not available on this device."))
            return
        }
        if (!reader.isAvailable()) {
            emit(Event.Status("NFC is off — enable it in Settings, then tap again."))
            return
        }
        if (isWorking) return
        isWorking = true
        nfcPairInFlight = true
        // Latch the preemption BEFORE queueing the arm task: a reconnect
        // cycle running on [worker] must see it and yield within ~3 s (the
        // scan slice-awaits), so the arm task runs NOW, not after the whole
        // cycle. pair22 08:13: the arm task queued here only ran at 08:19:03
        // (5 m 12 s later, after the user's hold) — the framework's default
        // tag handler grabbed the sensor instead and the exchange timed out.
        nfcPairRequested = true
        // Invalidate any PENDING scheduled reconnect (it slept on the old
        // generation). The running cycle yields via [nfcPairRequested]; if the
        // tap ultimately fails, onNfcComplete restarts a single clean chain.
        generation += 1
        emit(Event.NfcAwaiting(true))
        emit(Event.Status("Hold the top of the phone to the sensor — pairing over NFC…"))
        // Candidate ladder (mirrors iOS GlucoseModel.pair() /
        // LibreDirectReader.receiverIDCandidates): THIS INSTALL'S OWN ID
        // FIRST — a scan of a sensor we already paired takes the very first
        // tap (keep working, change nothing) — then the other app's account
        // folds, then a raw receiver ID from another Cluecose install
        // (takeover). A switch-receiver from any other ID is rejected 0xB1,
        // so the ladder advances tap by tap until one is accepted.
        receiverCandidates = NfcPairLadder.build(
            own = accountlessReceiverID(),
            ownerAccountID = nfcOwnerAccountID,
            ownerReceiverIdLEHex = nfcOwnerReceiverIdLEHex,
        )
        receiverCandidateIndex = 0
        Log.i(TAG, "NFC pair ladder: ${receiverCandidates.joinToString { "${it.source} ${it.id.displayString}" }}")
        reader.onComplete = { result, failure -> onNfcComplete(reader, result, failure) }
        // Protocol-layer backstop for the paired guard above: even if a scan
        // reaches the activation step with a saved pairing for THIS sensor,
        // never re-activate it — an activation rotates the sensor's BLE PIN
        // and the fresh 03 03 that follows can poison its session. The
        // read-only patch info is enough to resume.
        reader.onPatchInfo = { patchInfo ->
            state?.serialNumber == patchInfo.serialNumber
        }
        worker.execute {
            // Release any existing link before the sensor switches to us.
            // (The in-flight connect cycle is already preempted by
            // [nfcPairRequested]; this clears whatever survives.)
            teardownSession()
            reconnecting = false
            nfcPairRequested = false
            if (!nfcPairInFlight) return@execute
            // The "reader is armed" status was emitted on tap; the arm now
            // actually happens. `start()` posts enableReaderMode to the main
            // thread and logs "reader mode armed" when it lands — that line
            // is the ground truth for field captures.
            startReaderWithCurrentCandidate(reader)
        }
    }

    /** Arm the reader with the ladder's current receiver-ID candidate. */
    private fun startReaderWithCurrentCandidate(reader: NfcActivationReader) {
        val idx = receiverCandidateIndex
        val candidate = receiverCandidates.getOrNull(idx)?.id
            ?: accountlessReceiverID()
        try {
            reader.start(candidate.value)
        } catch (e: NfcActivationReader.Failure) {
            onNfcComplete(reader, null, e)
        } catch (e: Exception) {
            onNfcComplete(
                reader,
                null,
                NfcActivationReader.Failure.TransceiveFailed(e.message ?: "reader start failed"),
            )
        }
    }

    override fun forgetSensor() {
        cancelled = true
        generation += 1
        isWorking = false
        nfcPairInFlight = false
        worker.execute {
            runCatching {
                nfcReader?.stop()
                teardownSession()
                // Drop any partial sensor-cert chunks we were accumulating
                // for the abandoned sensor (static per-patch blob — the
                // next fresh pairing must start from zero, not from this
                // patch's half-collected cert).
                GattSession.clearCertCarryover(state?.bleAddress)
                reconnecting = false
                state = null
                synchronized(storeLock) { sampleStore.clear() }
                prefs.edit().remove(STATE_KEY).remove(SAMPLES_KEY).apply()
                samplesEmitted = false
                emit(Event.Samples(emptyList()))
                emit(Event.SensorMeta(null, false, null))
                emit(Event.Status("Sensor forgotten — hold the top of the phone to the sensor to pair again."))
                emit(Event.NfcAwaiting(true))
            }
        }
    }

    /**
     * Manual "wipe glucose history" (Settings → Data). Clears the on-device
     * glucose rows — the in-memory 48 h map AND its persisted prefs copy —
     * so the chart starts fresh. The pairing (state + 16 B Phase-5 key) is
     * left INTACT and the live stream is not touched, so a paired sensor
     * simply re-streams fresh readings over the wiped window (same contract
     * as iOS `wipeGlucoseHistory`; Android has no Health store to delete
     * from — the on-device rows ARE the history).
     *
     * Runs on the caller thread: the critical section is the map clear
     * (guarded by [storeLock]) and a prefs `apply()` — no GATT work. A
     * packet ingesting concurrently may survive the wipe (one new row);
     * that is the same race the iOS wipe has with live HealthKit writes.
     * Returns the number of rows removed.
     */
    override fun wipeGlucoseHistory(): Int {
        val removed = synchronized(storeLock) { sampleStore.size.also { sampleStore.clear() } }
        prefs.edit().remove(SAMPLES_KEY).apply()
        // Let the stored-samples replay (a no-op now) re-arm for the fresh
        // rows the live stream writes from here on.
        samplesEmitted = false
        Log.i(TAG, "wipeGlucoseHistory: removed $removed row(s) (pairing intact)")
        emit(Event.Samples(emptyList()))
        emit(Event.Status("Glucose history cleared — $removed reading(s) removed. The sensor keeps streaming fresh readings."))
        return removed
    }

    // MARK: NFC completion (main thread, via the reader)

    private fun onNfcComplete(
        reader: NfcActivationReader,
        result: NfcActivationReader.PairingResult?,
        failure: NfcActivationReader.Failure?,
    ) {
        if (!nfcPairInFlight) return
        nfcPairInFlight = false

        // Receiver mismatch (0xB1): the sensor is bound to another receiver ID
        // (e.g. the Cluecose iOS install). Advance the candidate ladder and
        // re-arm — mirroring iOS GlucoseModel.pair() ("tap it again to try the
        // next one"). The disable→enable cycle re-discovers a tag still held
        // in the field, so no extra hold is usually needed.
        if (result == null && failure is NfcActivationReader.Failure.ReceiverMismatch) {
            val next = receiverCandidateIndex + 1
            if (next < receiverCandidates.size) {
                receiverCandidateIndex = next
                emit(Event.NfcAwaiting(true))
                emit(
                    Event.Status(
                        "That receiver ID was rejected — hold the top of the phone to the sensor to try the next…",
                    ),
                )
                worker.execute {
                    reader.stop()
                    startReaderWithCurrentCandidate(reader)
                }
                return
            }
            emit(Event.NfcAwaiting(false))
            reader.stop()
            isWorking = false
            emit(
                Event.Status(
                    "This sensor is paired to another app, so it won't talk to us until we use the " +
                        "receiver ID it was activated with. Libre app: Settings → “Other app's Account ID” " +
                        "(the UUID from your account page). Another Cluecose phone: Settings → “Other " +
                        "install's receiver ID”. Then tap the sensor again — Cluecose takes it over from here.",
                ),
            )
            // The tap preempted the auto-reconnect cycle; resume it for the
            // still-paired sensor (the arm task already finished, the worker
            // is free, and scheduleReconnect is a non-blocking worker.schedule).
            if (state != null) scheduleReconnect()
            return
        }

        emit(Event.NfcAwaiting(false))
        reader.stop()
        if (result == null) {
            isWorking = false
            emit(Event.Status(failure?.message ?: "NFC pairing failed — try again."))
            // Same as the ladder-exhaustion branch above: the preemption
            // killed the reconnect cycle, so resume it for the still-paired
            // sensor (the user can re-tap Pair at any time).
            if (state != null) scheduleReconnect()
            return
        }
        if (result.activation == null) {
            // [onPatchInfo] backstop fired: the tapped sensor IS the one we
            // already have paired (serial matched) — the activation was
            // skipped on purpose (no BLE-PIN rotation, no sensor change).
            // Resume the stored session exactly as the paired guard in
            // [nfcPair] does.
            isWorking = false
            emit(
                Event.Status(
                    "This sensor is already paired here — resuming it without re-pairing. " +
                        "To pair a different sensor: Settings → Forget sensor, then tap the new one.",
                ),
            )
            val saved = state
            if (saved != null && !linkActive && !reconnecting) {
                reconnecting = true
                worker.execute {
                    runCatching {
                        connectAndAuthorize(saved.blePIN, saved.bleAddress, saved, allowCached = true)
                    }.onFailure { e ->
                        Log.w(TAG, "resume after activation skip failed: ${e.message}")
                        teardownSession()
                        emit(Event.Status("Reconnect failed: ${shortError(e)}"))
                        scheduleReconnect()
                    }
                }
            }
            return
        }
        // [isWorking] stays true through the BLE connect so a second
        // "Pair with NFC tap" can't tear down the in-progress handshake.
        emit(Event.Status("NFC OK — connecting over Bluetooth…"))
        worker.execute {
            try {
                nfcPairConnect(result)
            } finally {
                isWorking = false
            }
        }
    }

    private fun nfcPairConnect(result: NfcActivationReader.PairingResult) {
        // The activation is guaranteed present here: the activation==null
        // (activation-skipped) case is handled earlier in [onNfcComplete].
        val activation = result.activation ?: return
        // Record the receiver ID the sensor actually accepted (the ladder's
        // current candidate), not blindly this install's accountless one — the
        // persisted value must match what activated the sensor.
        val usedIndex = receiverCandidateIndex
        val used = receiverCandidates.getOrNull(usedIndex)
        val receiverId = used?.id ?: accountlessReceiverID()
        val receiverSource = used?.source ?: "accountless"
        if (used?.source == "otherInstall" || used?.source == "freeStyleLibre3" || used?.source == "libreByAbbott") {
            emit(
                Event.Status(
                    "Sensor taken over — it's now ours, and every future tap on this phone resumes it as-is.",
                ),
            )
        }
        val newState = DirectSensorState(
            serialNumber = result.patchInfo.serialNumber,
            bleAddress = activation.bleAddressDisplay,
            blePIN = activation.blePIN.copyOf(),
            receiverIDLEHex = receiverId.littleEndianHex,
            receiverIDSource = receiverSource,
            activationTimeSeconds = activationEpochSeconds(activation.activationTimeRaw),
            warmupDurationMinutes = result.patchInfo.warmupMinutes,
            wearDurationMinutes = result.patchInfo.wearDurationMinutes,
            lastGlucoseLifeCount = null,
            lastGlucoseMgDL = null,
            pairedAtMs = System.currentTimeMillis(),
            phase5RawKey = ByteArray(0),
        )
        // Persist the fresh activation IMMEDIATELY. The activation rotates the
        // sensor's blePIN, so the previously cached session (old PIN) is dead
        // from this moment. If the BLE connect below misses the sensor's
        // advertising window (~1x/min, 6 attempts ≈ 7.5 min), the reconnect
        // loop picks up THIS state and retries the FULL 03 03 handshake with
        // the NEW PIN on the next window (phase5RawKey empty → useCached
        // false) — instead of bricking on the old PIN forever.
        // pair24 14:54: a missed window discarded the fresh activation
        // (PIN 367fb980); the loop then burned hours on the dead old session
        // (tail4=f969b9d3, CHALLENGE timeouts) with no recovery path short of
        // another tap — and the same race could repeat.
        state = newState
        // AIF-69: GENUINE pairing success — the ONE write site of the pairing
        // history on the real path. Reached only from a fresh NFC activation
        // (this function runs when result.activation != null, i.e. a new
        // sensor was accepted); the already-paired backstop branch
        // (activation == null) and every reconnect/resume path never write
        // history here. Re-tapping the already-paired sensor takes the
        // activation-skip branch, so no write happens at all; an explicit
        // successful re-pair of a known serial lands here and the record's
        // dedupe/move-to-top makes the write history-neutral (contract
        // O1/O3). Display-only metadata; survives Forget.
        SensorHistoryStore.recordPairing(sensorHistoryFile, newState.serialNumber.orEmpty())
        sensorHistory = SensorHistoryStore.load(sensorHistoryFile).canonical()
        emit(Event.SensorHistory(sensorHistory))
        // Cancel any pending scheduled reconnect (the preempted cycle's
        // failure handler may have just re-armed one — pair24 14:54:41:
        // "scheduleReconnect #10" fired 6 ms BEFORE this task). It must not
        // race the fresh handshake; if the connect below fails, the catch
        // below starts the single clean chain on the NEW state.
        generation += 1
        try {
            connectAndAuthorize(newState.blePIN, newState.bleAddress, newState, allowCached = false)
        } catch (e: Exception) {
            Log.w(TAG, "NFC-pair connect failed (activation already saved): ${e.message}", e)
            emit(
                Event.Status(
                    "Activation saved — will connect automatically on the sensor's next Bluetooth window.",
                ),
            )
            // Kick the loop so it retries the 03 03 handshake with the new
            // PIN on the next window (it would also fire on the backoff
            // schedule; this just removes up to 30 s of dead time).
            scheduleReconnect()
        }
    }

    // MARK: BLE connect + authorization (worker thread)

    private fun connectAndAuthorize(
        blePIN: ByteArray,
        bleAddress: String?,
        newSessionState: DirectSensorState,
        allowCached: Boolean,
    ) {
        var s = newSessionState

        val target = sensorScanner.normalizedAddress(bleAddress)

        // The sensor only accepts connections during its short advertising
        // burst (about once a minute). The scanner now ends as soon as the
        // target advertises, but a connect can still miss the window (GATT
        // 133); rescan + retry a few times before giving up. A HANDSHAKE
        // failure also retries the whole cycle, not just the connect: the
        // 140 B cert stream is a ~90 ms burst that loses 2-3 frames in
        // flight per fresh link (different frames each attempt). The
        // cross-attempt cert carryover (GattSession.certCarryover) unions
        // the chunks across these attempts, and re-sending GetCertificate on
        // a fresh link re-arms the stream from frame 0. 6 attempts: with
        // per-frame loss ~1/3 and independent per attempt, the probability
        // any one of the 8 frames is lost in ALL six is ~(1/3)^6 per frame
        // — the union covers all 8 with high probability (field: 3 attempts
        // at interval 36 already unioned to {0,1,2,3,4,5,6,7}).
        val maxAttempts = 6
        var gatt: GattSession? = null
        var lastError: Throwable? = null
        var crypto: DataPlaneCrypto? = null
        var noncePrefix: Int? = null

        // ── Handshake choice: cached 0x11 or full 03 03 ─────────────────────
        // Once a Phase-5 key is stored, ALWAYS take the cached 0x11. pair20
        // proved the cost of the opposite gate (`backfillReason == null`):
        // after a first pair succeeds but the link dies before any sample is
        // stored, `backfillNeededReason()` returns "no stored samples" for
        // every reconnect — forcing the FULL 03 03 on an already-paired
        // sensor, which rejects it at the ephemeral stage (24 s timer,
        // reason-19 drop; 6/6 attempts lost, 8 min). The cached path's data
        // plane is a continuation that may reject encrypted backfill writes
        // (0xfd), so the backfill pass stays best-effort: the realtime
        // stream + clinical re-subscribe burst still fill gaps, and a hard
        // hole degrades to missing history — not a dead app.
        val backfillReason = backfillNeededReason()
        val useCached = allowCached && s.phase5RawKey.size == 16
        Log.i(TAG, "handshake: ${if (useCached) "CACHED (0x11)" else "FULL first-pair (03 03)"} (backfill: ${backfillReason ?: "no"})")

        for (attempt in 1..maxAttempts) {
            if (nfcPairRequested) break // NFC tap preempted this cycle (see [nfcPair])
            emit(Event.Status(if (attempt == 1) {
                "Looking for the sensor… (it opens a connection window about every minute)"
            } else {
                "Still working on the pairing… (attempt $attempt/$maxAttempts)"
            }))
            // Slice the scan window so an NFC tap preempts BETWEEN scans too —
            // a mid-scan flag check only fires on the next slice (≤3 s
            // latency); the whole 75 s window would hold the thread for 12.5
            // min across 6 attempts before the queued arm task could run.
            val scanDeadline = System.currentTimeMillis() + DISCOVERY_TIMEOUT_MS
            var discovered: DiscoveredSensor? = null
            while (System.currentTimeMillis() < scanDeadline && !nfcPairRequested) {
                val sliceEnd = minOf(scanDeadline, System.currentTimeMillis() + 3_000)
                val hit = sensorScanner.scanOnce(target, sliceEnd - System.currentTimeMillis())
                if (hit != null) {
                    discovered = hit
                    break
                }
            }
            if (discovered == null) {
                if (nfcPairRequested) break // preempted — the NFC arm task is queued
                throw RealGlucoseError.BleNotFound
            }
            val found: DiscoveredSensor = discovered
            val device = bluetoothDevice(found.address)

            val session = GattSession(app)
            session.onDisconnected = { code -> onGattDropped(code, session) }
            this.gatt = session
            val connectResult = runCatching { session.connect(device, found.name) }
            // A drop can arrive while we're in connect; yield to the NFC
            // task instead of continuing a doomed cycle.
            if (nfcPairRequested) {
                session.disconnect()
                break
            }
            if (connectResult.isFailure) {
                val err = connectResult.exceptionOrNull()
                lastError = err
                Log.w(TAG, "connect attempt $attempt/$maxAttempts failed: ${err?.message}")
                session.disconnect()
                continue
            }
            emit(Event.Status("Connected — running the security handshake…"))

            val handshakeResult = runCatching {
                if (useCached) {
                    // CACHED ONLY — no full 03 03 fallback from the reconnect
                    // path (pair21 07:15:52 proved it: the cached attempt
                    // ends in a sensor link drop, the fallback then writes
                    // StartAuthentication onto the DEAD session — status 21
                    // after a 3 s framework queue). Worse, a full 03 03
                    // against an already-paired sensor sends a NEW phone
                    // ephemeral: the sensor accepts the preamble but never
                    // streams its eph and drops at ~60 s (pair20 05:34–05:41,
                    // 6/6 lost) — and that fresh-eph attempt is what
                    // invalidates the sensor's cached session, making the
                    // next 0x11 Phase 5 rejected too (pair21 07:02:52,
                    // 07:15:52: fast reason-19 drop ~400 ms after Phase 5).
                    // If the cached session is gone, only a fresh NFC tap
                    // (nfcPairConnect, allowCached=false) re-pairs.
                    val (c, prefix) = runCachedReconnect(session, blePIN, s.phase5RawKey)
                    Triple(c, prefix, s)
                } else {
                    val (c, material, prefix) = runFirstPairHandshake(session, blePIN)
                    Triple(c, prefix, s.copy(phase5RawKey = material.rawKey))
                }
            }
            if (handshakeResult.isSuccess) {
                val (c, prefix, updated) = handshakeResult.getOrThrow()
                gatt = session
                crypto = c
                noncePrefix = prefix
                s = updated
                break
            } else {
                val err = handshakeResult.exceptionOrNull()
                lastError = err
                Log.w(TAG, "handshake attempt $attempt/$maxAttempts failed: ${err?.message}")
                session.disconnect()
            }
        }
        if (gatt == null || crypto == null) {
            lastError?.let { throw it }
            throw RealGlucoseError.BleNotFound
        }

        // ── Data plane ──────────────────────────────────────────────────────
        val listener = DataPlaneListener(crypto)
        gatt.onDataNotify = { ref, fragment ->
            listener.feed(ref, fragment, sink = { packet, receivedAt -> handlePacket(packet, receivedAt) })
        }

        emit(Event.Status("Authorized — arming the data stream…"))
        // The `state` setter persists immediately (incl. the freshly learned
        // phase5RawKey) — pair20 proved the key IS stored right after Phase 6;
        // the reconnect failures were the useCached gate (below), not missing
        // persistence.
        state = s
        setLink(true)
        s.lastGlucoseLifeCount?.let { lc -> emit(Event.SensorMeta(lc, false, s.serialNumber)) }

        runBackfillPass(gatt, listener, crypto, noncePrefix, backfillNeeded = backfillReason != null)
    }

    /**
     * The proven first-pair/candidate handshake: `03 03` phone cert, native
     * phone ephemeral generated up-front, and its null-entropy replayed as
     * the FIXED Phase-5 entropy source (maxEntropyAttempts = 1) so the sent
     * ephemeral point matches the on-device derived Phase-5 key. Returns
     * (crypto, phase5 material, phase6 nonce prefix).
     */
    private fun runFirstPairHandshake(
        gatt: GattSession,
        blePIN: ByteArray,
    ): Triple<DataPlaneCrypto, com.dsikic.cluecose.core.pairing.FirstPairPhase5KeyMaterial, Int?> {
        val phoneCert = PhoneCert.bundled162b()
        val nativeEphemeral = sessionKeyInstance.makeFirstPairNativeEphemeral { n -> secureRandomData(n) }
        // logcat sink: PairingFlow phase boundaries (R2, Phase-5 key, Phase-5
        // write, Phase-6 await) must be visible in field captures — the
        // default eventLogger is a silent no-op (pair19 04:37:55→04:41:34
        // black hole: zero flow lines for the 3.6-min derivation stall).
        val flow = PairingFlow(gatt, phoneCert, phoneEph = nativeEphemeral.keyPair,
            eventLogger = { m -> Log.i(TAG, m) })
        val result = flow.runCommandGatedFirstPairHandshake(
            blePIN = blePIN,
            maxEntropyAttempts = 1,
            entropySource = { n ->
                if (n != nativeEphemeral.nullEntropy11A.size) {
                    throw RealGlucoseError.EntropySizeMismatch(nativeEphemeral.nullEntropy11A.size, n)
                }
                nativeEphemeral.nullEntropy11A
            },
            r2Provider = { secureRandomData(16) },
            tables = tablesSource,
            sessionKey = sessionKeyInstance,
        )
        val material = result.handshake.sessionMaterial
        val crypto = DataPlaneCrypto(material.kEnc, material.ivEnc)
        val nonce = result.handshake.phase6.nonce
        val prefix = if (nonce.size >= 2) {
            (nonce[0].toInt() and 0xFF) or ((nonce[1].toInt() and 0xFF) shl 8)
        } else {
            null
        }
        return Triple(crypto, result.phase5Material, prefix)
    }

    /** Fast reconnect: StartAuthorization 0x11 + cached Phase-5 raw key. */
    private fun runCachedReconnect(
        gatt: GattSession,
        blePIN: ByteArray,
        rawKey: ByteArray,
    ): Pair<DataPlaneCrypto, Int> {
        val flow = PairingFlow(gatt, eventLogger = { m -> Log.i(TAG, m) })
        val result = flow.runCachedReconnectHandshake(
            tail4 = blePIN,
            phase5RawKey = rawKey,
            tables = tablesSource,
            r2Provider = { secureRandomData(16) },
        )
        return DataPlaneCrypto(result.sessionMaterial.kEnc, result.sessionMaterial.ivEnc) to result.phase6NoncePrefix
    }

    // MARK: Backfill (worker thread)

    /**
     * Sequential data-plane re-arm (reference bootstrap order), then — only
     * when a gap exists — one bounded historical attempt and the clinical
     * re-subscribe burst wait. Mirrors iOS `startBackfill` + `runBackfill`.
     */
    private fun runBackfillPass(
        gatt: GattSession,
        listener: DataPlaneListener,
        crypto: DataPlaneCrypto,
        noncePrefix: Int?,
        backfillNeeded: Boolean,
    ) {
        // Post-Phase-6 the sensor stays silent until each data-plane CCCD gets
        // a fresh write (off→on, 90 ms settles, patchControl first). Arm FIRST:
        // the first patchStatus/realtime that teaches us the life count only
        // arrives once GLUCOSE_DATA/PATCH_STATUS are subscribed, so waiting
        // for it before arming was a deadlock — pair20 05:32:57→05:34:30: 90 s
        // of arming-less waiting, the sensor's ~24 s patience timer expired
        // (reason-19 drop) and every re-arm hit a dead link (6 ×
        // enable-notifications status 2147483647). With the stream armed, the
        // life-count wait runs against a live pipe and is bounded to ~20 s
        // (the sensor's patience window); a miss just starts the backfill
        // from lc 0, which the historical channel covers.
        gatt.rearmDataNotifications(enable = true)

        // Wait a bit for the first patchStatus/realtime to learn the current life count.
        var currentLC = state?.lastGlucoseLifeCount
        if (currentLC == null) {
            for (i in 0 until 10) {
                currentLC = state?.lastGlucoseLifeCount
                if (currentLC != null) break
                Thread.sleep(2_000)
            }
        }
        val start = when {
            currentLC != null -> maxOf(0, currentLC - 1440)
            noncePrefix != null -> if (noncePrefix > 180) noncePrefix - 180 else 0
            else -> 0
        }

        if (!backfillNeeded) {
            // Fast-path reconnect: no hole to fill. The reference never issues
            // backfill commands on a cached reconnect — just stream.
            Log.i(TAG, "backfill: skipped (no gap — data complete)")
            emit(Event.Status("Live — readings update about once a minute."))
            return
        }

        emit(Event.Status("Filling in missing history…"))
        val quietMs = 5_000L
        var sequence = 0x0001

        // ── Historical: one bounded attempt (10-min overlap) ──────────────
        try {
            gatt.setDataNotification(DataCharRef.HISTORIC_DATA, false)
            Thread.sleep(90)
            gatt.setDataNotification(DataCharRef.HISTORIC_DATA, true)
            Thread.sleep(90)
            val fromLC = maxOf(0, start - 10)
            try {
                val frame = crypto.encrypt(
                    plaintext = PatchControlCommand.historicalBackfillGreaterEqual(fromLC).plaintext,
                    sequence = sequence,
                    kind = DataPlanePacketKind.PATCH_CONTROL_WRITE,
                )
                gatt.writeData(frame.raw, DataCharRef.PATCH_CONTROL)
                sequence += 1
                Log.i(TAG, "backfill: historical request sent (10-min overlap, from lc $fromLC)")
            } catch (e: Exception) {
                Log.w(TAG, "backfill: historical request rejected: ${e.message}")
            }
            val pagesBefore = listener.historicalPageCountValue
            val waitStart = System.currentTimeMillis()
            while (System.currentTimeMillis() - waitStart < 15_000L) {
                val gotPages = listener.historicalPageCountValue > pagesBefore
                if (gotPages && System.currentTimeMillis() - listener.lastHistoricalPageAtValue >= quietMs) break
                Thread.sleep(250)
            }
            Log.i(TAG, "backfill: historical wait over — ${listener.historicalPageCountValue} pages total (+${listener.historicalPageCountValue - pagesBefore})")
        } catch (e: Exception) {
            Log.w(TAG, "backfill: historical FAILED: ${e.message}")
        }
        runCatching { gatt.setDataNotification(DataCharRef.HISTORIC_DATA, false) }

        // ── Clinical stream (per-minute records) ──────────────────────────
        // The sensor buffers per-minute clinical records while disconnected
        // and replays the buffered window in a burst on re-subscribe (the
        // designed minute-resolution gap-fill). The burst is triggered by the
        // CCCD off→on — NOT by a patchControl command — so the wait runs
        // regardless.
        try {
            gatt.setDataNotification(DataCharRef.CLINICAL_DATA, false)
            Thread.sleep(90)
            gatt.setDataNotification(DataCharRef.CLINICAL_DATA, true)
            Thread.sleep(90)
            val recordsBefore = listener.clinicalRecordCountValue
            val waitStart = System.currentTimeMillis()
            while (System.currentTimeMillis() - waitStart < 15_000L) {
                val got = listener.clinicalRecordCountValue > recordsBefore
                if (got && System.currentTimeMillis() - listener.lastClinicalRecordAtValue >= quietMs) break
                Thread.sleep(250)
            }
            Log.i(TAG, "backfill: clinical wait over — ${listener.clinicalRecordCountValue} records total (+${listener.clinicalRecordCountValue - recordsBefore})")
        } catch (e: Exception) {
            Log.w(TAG, "backfill: clinical CCCD FAILED: ${e.message}")
        }
        runCatching { gatt.setDataNotification(DataCharRef.CLINICAL_DATA, false) }

        emit(Event.Status("Live — readings update about once a minute."))
    }

    // MARK: Packet handling (GATT executor thread)

    private fun handlePacket(packet: DataPlaneDecodedPacket, receivedAt: Long) {
        when (val payload = packet.payload) {
            is DataPlaneDecodedPayload.RealtimeGlucose -> {
                val reading = payload.reading
                val mg = reading.currentGlucoseMgDL
                if (mg != null && mg > 0) {
                    // Skip when activation time is unknown: the sample can't be
                    // placed on the timeline, and stamping it `receivedAt` would
                    // misdate it to "now" (corrupting trend/stats/charts). The
                    // restore path drops such rows too.
                    dateFor(reading.lifeCount)?.let { record(reading.lifeCount, mg, it) }
                    updateState { it.copy(lastGlucoseLifeCount = reading.lifeCount, lastGlucoseMgDL = mg) }
                }
            }

            is DataPlaneDecodedPayload.ClinicalRecordPayload -> {
                val record = payload.record
                val mg = record.currentGlucoseMgDL
                if (mg != null && mg > 0) {
                    dateFor(record.lifeCount)?.let { this.record(record.lifeCount, mg, it) }
                }
            }

            is DataPlaneDecodedPayload.HistoricalPagePayload -> {
                for (sample in payload.page.samples) {
                    val mg = sample.glucoseMgDL
                    if (mg != null && mg > 0) {
                        dateFor(sample.lifeCount)?.let { this.record(sample.lifeCount, mg, it) }
                    }
                }
            }

            is DataPlaneDecodedPayload.PatchStatusPayload -> {
                val st = payload.status
                val ageMinutes = st.currentLifeCount
                val expired = !st.isPatchStateActive && st.isPatchStateExpiredOrError
                if (ageMinutes > 0) {
                    val asCapped = ageMinutes.coerceIn(0, 65535)
                    updateState { it.copy(lastGlucoseLifeCount = maxOf(it.lastGlucoseLifeCount ?: 0, asCapped)) }
                    emit(Event.SensorMeta(ageMinutes, expired, state?.serialNumber))
                } else {
                    emit(Event.SensorMeta(state?.lastGlucoseLifeCount, false, state?.serialNumber))
                }
            }

            is DataPlaneDecodedPayload.Raw -> Unit
        }
    }

    private fun record(lifeCount: Int, mg: Int, dateMs: Long) {
        val rows: List<GlucoseSample>
        synchronized(storeLock) {
            sampleStore[lifeCount] = mg to dateMs
            val now = System.currentTimeMillis()
            val cutoff = now - WINDOW_MS
            val toDrop = sampleStore.entries.filter { it.value.second < cutoff }
            if (toDrop.isNotEmpty()) {
                toDrop.forEach { sampleStore.remove(it.key) }
            }
            persistSamples(sampleStore.toMap())
            rows = sampleStore.entries
                .sortedBy { it.value.second }
                .map { GlucoseSample(it.value.second, it.value.first.toDouble()) }
        }
        emit(Event.Samples(rows))
    }

    /**
     * lifeCount → absolute date from the activation epoch, or null when the
     * activation time is unknown (the sample can't be placed — callers skip
     * it rather than misdate it to `receivedAt`).
     */
    private fun dateFor(lifeCount: Int): Long? {
        val activation = state?.activationTimeSeconds ?: return null
        return activation.toLong() * 1000 + lifeCount.toLong() * 60_000
    }

    private fun updateState(transform: (DirectSensorState) -> DirectSensorState) {
        val current = state ?: return
        state = transform(current)
    }

    // MARK: Link + reconnect

    /**
     * Called from the GATT executor thread when the link drops. [session] is
     * the GattSession instance that reported it (captured at registration)
     * so a drop from a superseded session can never tear down the live one.
     */
    private fun onGattDropped(code: Int, session: GattSession) {
        Log.w(TAG, "GATT link dropped status=$code")
        if (gatt !== session) return // a newer session already took over
        worker.execute {
            runCatching {
                if (cancelled) return@runCatching
                if (gatt !== session) return@runCatching
                gatt = null
                setLink(false)
                // An NFC tap preempting this cycle drops the session we just
                // tore down — don't schedule the reconnect loop, the NFC
                // connect (allowCached=false) is taking over the thread.
                if (nfcPairRequested || nfcPairInFlight) {
                    Log.i(TAG, "link drop during NFC pair — skipping reconnect")
                    return@runCatching
                }
                scheduleReconnect()
            }
        }
    }

    /**
     * Persistent reconnect with backoff: a paired sensor should be
     * re-acquired on its own. Quick for the first few tries (typical
     * app-suspension drops), then a steady 30 s — the sensor only answers
     * when its connection window is open, so a scan can miss one round and
     * hit the next. The delay is a SCHEDULED worker task (the single repo
     * thread is never parked sleeping), and [generation] supersedes pending
     * attempts on stop / forget / NFC re-pair.
     */
    private fun scheduleReconnect() {
        if (cancelled || state == null) {
            reconnecting = false
            return
        }
        val gen = generation
        reconnecting = true
        reconnectAttempt += 1
        val delaySec = when (reconnectAttempt) {
            1 -> 2
            2 -> 4
            3 -> 8
            4 -> 16
            else -> 30
        }
        if (reconnectAttempt <= 4) {
            emit(Event.Status("Link lost — reconnecting in $delaySec s…"))
        } else if (reconnectAttempt == 5) {
            emit(Event.Status("Still searching for the sensor — trying every 30 s…"))
        }
        Log.i(TAG, "scheduleReconnect #$reconnectAttempt in $delaySec s")
        worker.schedule({
            if (cancelled || gen != generation || linkActive) return@schedule
            val saved = state
            if (saved == null) {
                reconnecting = false
                return@schedule
            }
            runCatching {
                connectAndAuthorize(saved.blePIN, saved.bleAddress, saved, allowCached = true)
            }.onFailure { e ->
                Log.w(TAG, "reconnect failed: ${e.message}")
                teardownSession()
                emit(Event.Status("Reconnect failed: ${shortError(e)}"))
                scheduleReconnect()
            }
        }, delaySec.toLong(), TimeUnit.SECONDS)
    }

    private fun setLink(active: Boolean) {
        if (linkActive == active) return
        linkActive = active
        if (active) {
            reconnectAttempt = 0
            LinkKeeperService.start(app)
        } else {
            LinkKeeperService.stop(app)
        }
        emit(Event.Link(active))
    }

    private fun teardownSession() {
        val g = gatt
        gatt = null
        if (g != null) runCatching { g.disconnect() }
        setLink(false)
    }

    // MARK: Backfill decision (worker thread)

    /**
     * A human-readable reason the stored data needs a backfill, or nil when
     * the data is complete and current. A non-nil reason forces the full
     * 03 03 handshake (only its freshly initialized data plane accepts the
     * patchControl backfill writes).
     */
    private fun backfillNeededReason(): String? {
        val s = state ?: return "no saved state"
        val activation = s.activationTimeSeconds ?: return "no activation time"
        val lastLC = s.lastGlucoseLifeCount ?: return "no stored samples"
        val nowEpoch = System.currentTimeMillis() / 1000
        val sampleEpoch = activation.toLong() + lastLC.toLong() * 60
        val tailAgeMinutes = ((nowEpoch - sampleEpoch) / 60).coerceAtLeast(0)
        if (tailAgeMinutes > 90) {
            return "tail ${tailAgeMinutes.toInt()} min old"
        }
        // Scan the last 24 h of stored lifeCounts for a gap the realtime
        // stream cannot fill (anything over 2 h is an outage, not 5-min
        // paging latency).
        val floor = if (lastLC >= 1440) lastLC - 1440 else 0
        val lcs = synchronized(storeLock) { sampleStore.keys.filter { it >= floor }.sorted() }
        if (lcs.size <= 1) return "no stored samples in window"
        var maxGap = 0
        for (i in 1 until lcs.size) {
            if (lcs[i] - lcs[i - 1] > maxGap) maxGap = lcs[i] - lcs[i - 1]
        }
        if (maxGap > 120) return "$maxGap-min hole in last 24 h"
        return null
    }

    // MARK: Persistence

    private fun loadState(): DirectSensorState? {
        val b64 = prefs.getString(STATE_KEY, null) ?: return null
        return try {
            val json = String(Base64.decode(b64, Base64.NO_WRAP), Charsets.UTF_8)
            val o = JSONObject(json)
            DirectSensorState(
                serialNumber = optStringOrNull(o, "serialNumber"),
                bleAddress = optStringOrNull(o, "bleAddress"),
                blePIN = hexDecode(o.optString("blePIN", "")),
                receiverIDLEHex = o.getString("receiverIDLEHex"),
                receiverIDSource = o.optString("receiverIDSource", "accountless"),
                activationTimeSeconds = o.optIntOrNull("activationTimeSeconds"),
                warmupDurationMinutes = o.optIntOrNull("warmupDurationMinutes"),
                wearDurationMinutes = o.optIntOrNull("wearDurationMinutes"),
                lastGlucoseLifeCount = o.optIntOrNull("lastGlucoseLifeCount"),
                lastGlucoseMgDL = o.optIntOrNull("lastGlucoseMgDL"),
                pairedAtMs = o.optLong("pairedAt", 0),
                phase5RawKey = hexDecode(o.optString("phase5RawKey", "")),
            )
        } catch (e: Exception) {
            Log.w(TAG, "state load failed: ${e.message}")
            null
        }
    }

    private fun saveState() {
        val s = state ?: return
        try {
            val o = JSONObject()
            o.put("serialNumber", s.serialNumber)
            o.put("bleAddress", s.bleAddress)
            o.put("blePIN", hexEncode(s.blePIN))
            o.put("receiverIDLEHex", s.receiverIDLEHex)
            o.put("receiverIDSource", s.receiverIDSource)
            if (s.activationTimeSeconds != null) o.put("activationTimeSeconds", s.activationTimeSeconds)
            if (s.warmupDurationMinutes != null) o.put("warmupDurationMinutes", s.warmupDurationMinutes)
            if (s.wearDurationMinutes != null) o.put("wearDurationMinutes", s.wearDurationMinutes)
            if (s.lastGlucoseLifeCount != null) o.put("lastGlucoseLifeCount", s.lastGlucoseLifeCount)
            if (s.lastGlucoseMgDL != null) o.put("lastGlucoseMgDL", s.lastGlucoseMgDL)
            o.put("pairedAt", s.pairedAtMs)
            o.put("phase5RawKey", hexEncode(s.phase5RawKey))
            prefs.edit()
                .putString(STATE_KEY, Base64.encodeToString(o.toString().toByteArray(Charsets.UTF_8), Base64.NO_WRAP))
                .apply()
        } catch (e: JSONException) {
            Log.w(TAG, "state save failed: ${e.message}")
        }
    }

    private fun loadSamples() {
        val activation = state?.activationTimeSeconds ?: return
        val b64 = prefs.getString(SAMPLES_KEY, null) ?: return
        try {
            val json = String(Base64.decode(b64, Base64.NO_WRAP), Charsets.UTF_8)
            val arr = JSONArray(json)
            val now = System.currentTimeMillis()
            synchronized(storeLock) {
                for (i in 0 until arr.length()) {
                    val row = arr.getJSONObject(i)
                    val lifeCount = row.getInt("lifeCount")
                    val mg = row.getInt("mgdl")
                    val dateMs = activation.toLong() * 1000 + lifeCount.toLong() * 60_000
                    if (now - dateMs <= WINDOW_MS) {
                        sampleStore[lifeCount] = mg to dateMs
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "samples load failed: ${e.message}")
        }
    }

    private fun persistSamples(all: Map<Int, Pair<Int, Long>>) {
        try {
            val arr = JSONArray()
            for ((lifeCount, value) in all) {
                val row = JSONObject()
                row.put("lifeCount", lifeCount)
                row.put("mgdl", value.first)
                arr.put(row)
            }
            prefs.edit()
                .putString(SAMPLES_KEY, Base64.encodeToString(arr.toString().toByteArray(Charsets.UTF_8), Base64.NO_WRAP))
                .apply()
        } catch (e: JSONException) {
            Log.w(TAG, "samples save failed: ${e.message}")
        }
    }

    private fun emitStoredSamplesOnce() {
        if (samplesEmitted) return
        samplesEmitted = true
        val rows = synchronized(storeLock) {
            sampleStore.entries
                .sortedBy { it.value.second }
                .map { GlucoseSample(it.value.second, it.value.first.toDouble()) }
        }
        if (rows.isNotEmpty()) {
            emit(Event.Samples(rows))
            emit(Event.SensorMeta(state?.lastGlucoseLifeCount, false, state?.serialNumber))
        }
    }

    /**
     * This install's own receiver ID (little-endian hex) — shown in Settings
     * ("Your receiver ID") so the SAME sensor can be paired on ANOTHER
     * Cluecose install by pasting it there (the cross-phone takeover).
     */
    val ownReceiverIdLEHex: String
        get() = accountlessReceiverID().littleEndianHex

    /** Stable per-install accountless receiver identity (no Abbott material). */
    private fun accountlessReceiverID(): Libre3ReceiverID {
        var id = prefs.getString(ACCOUNTLESS_KEY, null)
        if (id == null) {
            id = java.util.UUID.randomUUID().toString().lowercase()
            prefs.edit().putString(ACCOUNTLESS_KEY, id).apply()
        }
        return Libre3ReceiverID.fromAccountlessUniqueId(id)
    }

    /** Activation-time epoch seconds (LE u32), when in a plausible range. */
    private fun activationEpochSeconds(raw: ByteArray): Int? {
        if (raw.size != 4) return null
        val v = ((raw[3].toInt() and 0xFF) shl 24) or
            ((raw[2].toInt() and 0xFF) shl 16) or
            ((raw[1].toInt() and 0xFF) shl 8) or
            (raw[0].toInt() and 0xFF)
        // Plausible sensor activation epochs: ~2019…2035.
        return if (v in 1_550_000_000..2_060_000_000) v else null
    }

    // MARK: Small utilities

    @SuppressLint("MissingPermission")
    private fun bluetoothDevice(address: String): BluetoothDevice {
        val adapter = (app.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
            ?: throw SensorScanError.BleNotAvailable
        @Suppress("DEPRECATION")
        return adapter.getRemoteDevice(address)
    }

    private fun emit(event: GlucoseRepository.Event) {
        listener.onEvent(event)
    }

    private fun shortError(e: Throwable): String =
        e.message?.takeIf { it.isNotBlank() }?.take(160) ?: (e::class.simpleName ?: "unknown error")

    private fun hexEncode(data: ByteArray): String =
        data.joinToString("") { "%02x".format(it.toInt() and 0xFF) }

    private fun hexDecode(s: String): ByteArray {
        val clean = s.filter { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }
        if (clean.isEmpty()) return ByteArray(0)
        val out = ByteArray(clean.length / 2)
        for (i in out.indices) {
            out[i] = clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
        return out
    }

    private fun optStringOrNull(o: JSONObject, key: String): String? =
        if (o.isNull(key)) null else o.getString(key)

    private fun JSONObject.optIntOrNull(key: String): Int? =
        if (isNull(key)) null else getInt(key)

    companion object {
        private const val TAG = "CluecoseLibre"
        private const val PREFS_NAME = "cluecose"

        /** iOS `DirectSensorState.stateKey` / `.samplesKey` / `.accountlessIDKey`. */
        const val STATE_KEY = "cluecose.libre.directState"
        const val SAMPLES_KEY = "cluecose.libre.directSamples"
        const val ACCOUNTLESS_KEY = "cluecose.libre.accountlessID"
        const val OWNER_RECEIVER_ID_KEY = "cluecose.libre.ownerReceiverID"
        const val OWNER_ACCOUNT_ID_KEY = "cluecose.libre.ownerAccountID"

        /** 48 h sample window (iOS `Self.window`). */
        private const val WINDOW_MS = 48L * 60 * 60 * 1000

        /** The sensor opens a connection window about once a minute. */
        private const val DISCOVERY_TIMEOUT_MS = 75_000L
    }
}

/**
 * Everything needed to reconnect and keep streaming without another NFC tap
 * (1:1 of iOS `DirectSensorState`; bytes hex-encoded in the JSON payload).
 */
private data class DirectSensorState(
    val serialNumber: String?,
    val bleAddress: String?,
    val blePIN: ByteArray,
    val receiverIDLEHex: String,
    val receiverIDSource: String,
    val activationTimeSeconds: Int?,
    val warmupDurationMinutes: Int?,
    val wearDurationMinutes: Int?,
    val lastGlucoseLifeCount: Int?,
    val lastGlucoseMgDL: Int?,
    val pairedAtMs: Long,
    val phase5RawKey: ByteArray,
)

sealed class RealGlucoseError(message: String) : Exception(message) {
    object BleNotFound : RealGlucoseError("Couldn't find the sensor on Bluetooth. Keep it on and try the tap again.")
    data class EntropySizeMismatch(val expected: Int, val actual: Int) :
        RealGlucoseError("entropy size mismatch (expected $expected, got $actual)")
}
