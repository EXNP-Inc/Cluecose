//
//  ReadingAge.swift
//  Cluecose
//
//  Human-readable age of a glucose reading (AIF-67 item 1). Pure value type
//  so the wording is unit-testable without SwiftUI; the view layer just feeds
//  it a `Date` and renders `text`.
//
//  Rules (from the ticket):
//    • Derived from the sample's timestamp — never from "now" at render time
//      of a stale label.
//    • "Just now" only inside the first minute; beyond that the age must
//      always say how old the reading is ("5 minutes ago"). A stale reading
//      must never dress up as "Now"/"Live".
//    • Coarse buckets (minute → hour → day) so the label ticks visibly but
//      doesn't churn every second.
//

import Foundation

enum ReadingAge {

    /// The age label for `date` as of `now`.
    ///
    /// - Returns: `"Just now"` (< 60 s), `"N minute(s) ago"` (< 60 min),
    ///   `"N hour(s) ago"` (< 24 h), `"Yesterday"` (< 48 h), `"N days ago"`.
    ///   A `date` in the future (clock skew) clamps to `"Just now"` rather
    ///   than rendering a nonsensical negative age.
    static func text(for date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "Just now" }
        if minutes < 60 {
            return "\(minutes) minute\(minutes == 1 ? "" : "s") ago"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours) hour\(hours == 1 ? "" : "s") ago"
        }
        let days = hours / 24
        if days == 1 { return "Yesterday" }
        return "\(days) days ago"
    }

    /// Whether the label should tick again in the next few seconds. Ages at
    /// minute granularity only change once per minute, so a 20 s UI tick is
    /// plenty; this helper exists so the view's cadence is deliberate and
    /// testable rather than a magic number.
    static let tickSeconds = 20
}