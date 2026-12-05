//
//  WatchPusher.swift
//  Cluecose
//
//  Pushes the live Libre reading to the Apple Watch companion over
//  WatchConnectivity. The watch's HealthKit is only a *sync replica* of the
//  phone's Health (it lags by minutes), so for real-time display the phone —
//  the actual data source — is what pushes the current value to the watch.
//  The watch falls back to its HealthKit read only when it has no live push
//  (e.g. the phone was backgrounded and the app was force-quit).
//
//  Uses `updateApplicationContext`: small, key-value, auto-delivered to the
//  watch on (re)connect, and it overwrites — so the watch always ends up on
//  the newest value. One push per new sample (≈1/min), so it's cheap.
//
//  Structured like the watch-side WatchReceiver (NSObject, no explicit init,
//  an activate() method) so the @objc WCSessionDelegate conformance compiles
//  cleanly in this toolchain.
//

import Foundation
import WatchConnectivity
import CluecoseCore

/// Throttled, fire-and-forget push of the current reading to the watch.
final class WatchPusher: NSObject, WCSessionDelegate {
    static let shared = WatchPusher()

    /// How often (at most) to push, even if several samples land in a burst.
    private let minInterval: TimeInterval = 5
    private var lastPush: Date = .distantPast
    /// The most recent reading that was throttled (not yet pushed). Drained
    /// by the next push attempt once the throttle window has passed, so a
    /// burst never leaves the watch showing a stale value.
    private var pendingPayload: [String: Any]?
    private let pendingLock = NSLock()

    /// Set up the session. Idempotent; call once from the app model's start().
    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Push the current reading + 24 h stats to the watch. The food totals
    /// and latest insight (all optional, defaulting to nil) piggyback on the
    /// same context so the watch can show a one-line food summary without an
    /// extra channel.
    func push(mgdl: Double,
              date: Date,
              trendWire: String,
              unitWire: String,
              tir: Double?,
              burnWire: String?,
              foodKcal: Double? = nil,
              foodProtein: Double? = nil,
              foodCarbs: Double? = nil,
              foodFat: Double? = nil,
              foodSodium: Double? = nil,
              foodCaffeine: Double? = nil,
              insightText: String? = nil) {
        guard WCSession.default.activationState == .activated else { return }

        var ctx: [String: Any] = [
            "mgdl": mgdl,
            "date": date.timeIntervalSince1970,
            "trend": trendWire,
            "unit": unitWire,
        ]
        if let tir { ctx["tir"] = tir }
        if let burnWire { ctx["burn"] = burnWire }
        if let foodKcal { ctx["foodKcal"] = foodKcal }
        if let foodProtein { ctx["foodProtein"] = foodProtein }
        if let foodCarbs { ctx["foodCarbs"] = foodCarbs }
        if let foodFat { ctx["foodFat"] = foodFat }
        if let foodSodium { ctx["foodSodium"] = foodSodium }
        if let foodCaffeine { ctx["foodCaffeine"] = foodCaffeine }
        if let insightText, !insightText.isEmpty { ctx["insightText"] = insightText }

        pendingLock.lock()
        if Date().timeIntervalSince(lastPush) < minInterval {
            // Throttled: remember this as the latest payload to drain later
            // (overwrites any older pending reading — newest wins).
            pendingPayload = ctx
            pendingLock.unlock()
            scheduleDrain()
            return
        }
        lastPush = Date()
        pendingPayload = nil
        pendingLock.unlock()

        send(ctx)
    }

    /// Actually hand the context to WCSession.
    private func send(_ ctx: [String: Any]) {
        do {
            try WCSession.default.updateApplicationContext(ctx)
        } catch {
            clog("WATCH push failed: \(error.localizedDescription)")
        }
    }

    /// One-shot timer that drains the pending (throttled) reading once the
    /// throttle window has passed. Coalesced: only one timer is ever armed.
    private var drainTimer: Timer?
    private func scheduleDrain() {
        pendingLock.lock()
        guard drainTimer == nil else { pendingLock.unlock(); return }
        let t = Timer.scheduledTimer(withTimeInterval: minInterval, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.pendingLock.lock()
            self.drainTimer = nil
            let payload = self.pendingPayload
            self.pendingPayload = nil
            self.lastPush = Date()
            self.pendingLock.unlock()
            guard let payload else { return }
            self.send(payload)
        }
        drainTimer = t
        pendingLock.unlock()
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession,
                 activationDidCompleteWith state: WCSessionActivationState,
                 error: Error?) {
        clog("WATCH session activated: \(state.rawValue) err=\(String(describing: error))")
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) {}
}
