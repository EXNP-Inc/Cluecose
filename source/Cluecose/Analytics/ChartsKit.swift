//
//  ChartsKit.swift
//  Cluecose
//
//  The analytics chart library for the per-card detail sheets. Eight
//  self-contained SwiftUI + Swift Charts views, each taking PLAIN data
//  (precomputed by the sheet via the shared `GlucoseTrends` engine) so the
//  charts stay dumb, previewable and unit-testable. Nothing here calls the
//  network or an LLM — every number is on-device.
//
//  Charts:
//    • MealMarkerGlucoseChart — the 48 h glucose line with meal markers.
//    • TirStackedChart        — 48 h TIR / TAR / TBR stacked hourly bars.
//    • VariabilityBandChart   — 48 h min→max band with the hourly median.
//    • HourOfDayHeatmap       — 7 days × 24 local hours, median glucose.
//    • MetricTrendChart       — 7-day trend lines (TIR % / CV % / mean / AUC).
//    • DailyBarsChart         — 7-day daily Balance score bars (0–100).
//    • MacroDonut             — protein / carbs / fat split of a day's macros.
//    • BalanceScoreGauge      — the current 0–100 Balance score as a ring.
//
//  All glucose values are carried internally in mg/dL (the shared series
//  unit) and formatted for display via the passed `GlucoseUnit`, matching the
//  hero chart's convention.
//

import SwiftUI
import Charts
import CluecoseCore

// MARK: - Shared chart colors + helpers

enum ChartColors {
    static let inRange = CluecoseTheme.glow(for: .inRange)
    static let high = CluecoseTheme.glow(for: .high)
    static let low = CluecoseTheme.glow(for: .low)
    static let variability = Color(red: 0.75, green: 0.62, blue: 1.0)
    static let macroProtein = Color(red: 0.45, green: 0.78, blue: 1.0)
    static let macroCarbs = Color(red: 1.0, green: 0.62, blue: 0.35)
    static let macroFat = Color(red: 0.95, green: 0.78, blue: 0.42)
    static let mealMarker = Color(red: 0.35, green: 0.95, blue: 0.65)
}

/// A small centered "not enough data" placeholder shared by every chart so a
/// fresh install (few readings) never renders an empty or misleading plot.
struct EmptyChart: View {
    var text: String = "Not enough data yet — readings fill this in over a day or two."
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 22))
                .foregroundStyle(.white.opacity(0.35))
            Text(text)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
    }
}

/// The 70–180 target band drawn as a reference rectangle behind glucose plots.
@ChartContentBuilder
private func targetBand() -> some ChartContent {
    RectangleMark(yStart: .value("Target low", 70), yEnd: .value("Target high", 180))
        .foregroundStyle(.white.opacity(0.05))
}

/// A discrete color ramp for the hour-of-day heatmap, keyed to the usual CGM
/// bands (blue = low, green = in range, amber/orange = high).
func heatColor(_ mgdl: Double) -> Color {
    switch mgdl {
    case ..<70:  return Color(red: 0.28, green: 0.52, blue: 1.00)
    case ..<90:  return Color(red: 0.45, green: 0.78, blue: 1.00)
    case ..<140: return Color(red: 0.30, green: 0.92, blue: 0.60)
    case ..<180: return Color(red: 0.95, green: 0.80, blue: 0.40)
    default:     return Color(red: 1.00, green: 0.55, blue: 0.35)
    }
}

// MARK: - Meal markers (48 h glucose + meal lines)

/// One meal to mark on the glucose chart.
struct MealMarker: Identifiable, Equatable {
    let id: String
    let date: Date
    let label: String
}

/// The 48 h glucose line with a vertical marker (and short label) at each
/// logged meal — the at-a-glance "what did I eat, and what did it do to my
/// curve" view.
struct MealMarkerGlucoseChart: View {
    let samples: [GlucoseSample]
    let meals: [MealMarker]
    let unit: GlucoseUnit

    var body: some View {
        let now = Date()
        let window = samples
            .filter { now.timeIntervalSince($0.date) <= 48 * 60 * 60 }
            .sorted { $0.date < $1.date }
        let stats = GlucoseTrends.windowGlucoseStats(
            GlucoseTrends.points(from: window),
            windowSeconds: 48 * 60 * 60,
            nowEpochSeconds: now.timeIntervalSince1970)
        let lo: Double = max(0, min(60, stats.min) - 5)
        let hi: Double = max(200, stats.max) + 5

        if window.count < 4 {
            EmptyChart()
        } else {
            Chart {
                targetBand()
                ForEach(window) { s in
                    AreaMark(x: .value("Time", s.date), y: .value("Glucose", s.mgdl))
                        .foregroundStyle(
                            LinearGradient(colors: [CluecoseTheme.glow(for: .inRange).opacity(0.30), .clear],
                                           startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.catmullRom)
                    LineMark(x: .value("Time", s.date), y: .value("Glucose", s.mgdl))
                        .foregroundStyle(
                            LinearGradient(colors: [Color(red: 0.45, green: 0.95, blue: 0.75),
                                                    Color(red: 0.35, green: 0.80, blue: 0.95)],
                                           startPoint: .leading, endPoint: .trailing))
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .interpolationMethod(.catmullRom)
                }
                ForEach(meals) { m in
                    RuleMark(x: .value("Meal", m.date))
                        .foregroundStyle(ChartColors.mealMarker.opacity(0.55))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .annotation(position: .top, spacing: 2) {
                            Image(systemName: "fork.knife")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(ChartColors.mealMarker)
                        }
                }
            }
            .chartYScale(domain: lo...hi)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 12)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel(format: .dateTime.hour())
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [lo, (lo + hi) / 2, hi]) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let val = v.as(Double.self) {
                            Text(unit.format(fromMgdl: val))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
            .chartOverlay { _ in
                // meal labels on tap is future; keep a legend chip for now
                EmptyView()
            }
        }
    }
}

// MARK: - TIR / TAR / TBR stacked hourly bars (48 h)

private struct TirSegment: Identifiable {
    let id: Int
    let date: Date
    let category: String
    let fraction: Double
}

/// Stacked per-hour share of covered time in range (70–180), above (high),
/// and below (low) over the last 48 h. Gaps (no data) leave the bar short,
/// so "how much of the time do I actually have data" is visible.
struct TirStackedChart: View {
    let buckets: [HourBucket]

    private var segments: [TirSegment] {
        var out: [TirSegment] = []
        var id = 0
        for b in buckets {
            let d = Date(timeIntervalSince1970: b.startEpochSeconds)
            if b.tir > 0 { out.append(.init(id: id, date: d, category: "In range", fraction: b.tir)); id += 1 }
            if b.tar > 0 { out.append(.init(id: id, date: d, category: "High", fraction: b.tar)); id += 1 }
            if b.tbr > 0 { out.append(.init(id: id, date: d, category: "Low", fraction: b.tbr)); id += 1 }
        }
        return out
    }

    var body: some View {
        if buckets.allSatisfy({ $0.coveredSeconds <= 0 }) {
            EmptyChart()
        } else {
            Chart(segments) { seg in
                BarMark(x: .value("Hour", seg.date), y: .value("Share", seg.fraction))
                    .foregroundStyle(by: .value("Category", seg.category))
                    .cornerRadius(1.5)
            }
            .chartForegroundStyleScale([
                "In range": ChartColors.inRange,
                "High": ChartColors.high,
                "Low": ChartColors.low,
            ])
            .chartYScale(domain: 0...1)
            .chartYAxis {
                AxisMarks(values: [0, 0.5, 1.0]) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let val = v.as(Double.self) {
                            Text("\(Int(val * 100))%").foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 12)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel(format: .dateTime.hour())
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
        }
    }
}

// MARK: - Variability band (48 h min / median / max)

/// The hourly min→max glucose spread (variability) with the hourly median as
/// the center line. A wide band = big swings in that hour; a tight band =
/// steady. Overlaid on the 70–180 target band for reference.
struct VariabilityBandChart: View {
    let buckets: [HourBucket]
    let unit: GlucoseUnit

    var body: some View {
        let withData = buckets.filter { $0.minMgdl != nil }
        let values: [Double] = withData.flatMap { [$0.minMgdl ?? 0, $0.maxMgdl ?? 0] }
        let lo: Double = max(0, min(60, values.min() ?? 60) - 5)
        let hi: Double = max(200, values.max() ?? 140) + 5

        if withData.isEmpty {
            EmptyChart()
        } else {
            Chart {
                targetBand()
                ForEach(withData, id: \.startEpochSeconds) { b in
                    if let loV = b.minMgdl, let hiV = b.maxMgdl {
                        AreaMark(
                            x: .value("Hour", Date(timeIntervalSince1970: b.startEpochSeconds)),
                            yStart: .value("Min", loV),
                            yEnd: .value("Max", hiV))
                        .foregroundStyle(ChartColors.variability.opacity(0.18))
                    }
                }
                ForEach(withData, id: \.startEpochSeconds) { b in
                    if let med = b.medianMgdl {
                        LineMark(
                            x: .value("Hour", Date(timeIntervalSince1970: b.startEpochSeconds)),
                            y: .value("Median", med))
                        .foregroundStyle(ChartColors.variability)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                        .interpolationMethod(.monotone)
                    }
                }
            }
            .chartYScale(domain: lo...hi)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 12)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel(format: .dateTime.hour())
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [lo, (lo + hi) / 2, hi]) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let val = v.as(Double.self) {
                            Text(unit.format(fromMgdl: val)).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Hour-of-day heatmap (7 days × 24 local hours)

/// A 7-row (days) × 24-col (local hour) grid, each cell the MEDIAN glucose in
/// that hour-of-day that day, colored low→high. The pattern to look for: does
/// a certain hour (e.g. 8 pm) run hot every day? Grouping is by LOCAL hour
/// (a display concern), computed here from the raw points over the trailing 7
/// days — it does not touch the shared UTC-bucketed `GlucoseTrends` contract.
struct HourOfDayHeatmap: View {
    let points: [GlucosePoint]
    let nowEpochSeconds: Double

    private let days = 7
    private let hours = 24

    /// `grid[day][hour]` = median mg/dL (nil = no data that cell). Day 0 is
    /// the oldest of the 7 days.
    private var grid: [[Double?]] {
        let cal = Calendar.current
        let now = Date(timeIntervalSince1970: nowEpochSeconds)
        let firstDayStart = cal.date(byAdding: .day, value: -(days - 1),
                                     to: cal.startOfDay(for: now)) ?? now
        var acc = Array(repeating: Array(repeating: [Double](), count: hours), count: days)
        for p in points {
            let d = Date(timeIntervalSince1970: p.epochSeconds)
            guard d >= firstDayStart, d <= now else { continue }
            let dayStart = cal.startOfDay(for: d)
            let dayIdx = cal.dateComponents([.day], from: firstDayStart, to: dayStart).day ?? -1
            let hour = cal.component(.hour, from: d)
            if dayIdx >= 0, dayIdx < days, hour >= 0, hour < hours {
                acc[dayIdx][hour].append(p.mgdl)
            }
        }
        return acc.map { row in
            row.map { vals in vals.isEmpty ? nil : Self.median(vals) }
        }
    }

    private static func median(_ v: [Double]) -> Double {
        let s = v.sorted(); let n = s.count
        if n == 0 { return 0 }
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    var body: some View {
        let g = grid
        if g.allSatisfy({ row in row.allSatisfy { $0 == nil } }) {
            EmptyChart()
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    // Hour header (labels every 6 h so it fits).
                    HStack(spacing: 2) {
                        dayLabelPlaceholder
                        ForEach(0..<hours, id: \.self) { h in
                            Text(h % 6 == 0 ? "\(h)" : "")
                                .font(.system(size: 7, weight: .medium))
                                .foregroundStyle(.white.opacity(0.4))
                                .frame(width: cell, height: 8)
                        }
                    }
                    ForEach(0..<days, id: \.self) { day in
                        HStack(spacing: 2) {
                            Text(dayLabel(day))
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(.white.opacity(0.45))
                                .frame(width: dayLabelW, alignment: .trailing)
                            ForEach(0..<hours, id: \.self) { h in
                                let v = g[day][h]
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(v.map { heatColor($0) } ?? .white.opacity(0.05))
                                    .frame(width: cell, height: cell)
                            }
                        }
                    }
                }
            }
        }
    }

    private var cell: CGFloat { 12 }
    private var dayLabelW: CGFloat { 26 }
    private var dayLabelPlaceholder: some View {
        Color.clear.frame(width: dayLabelW, height: 8)
    }

    private func dayLabel(_ day: Int) -> String {
        let cal = Calendar.current
        let d = cal.date(byAdding: .day, value: day - (days - 1),
                         to: cal.startOfDay(for: Date(timeIntervalSince1970: nowEpochSeconds)))
        if let d { return d.formatted(.dateTime.weekday(.narrow)) }
        return ""
    }
}

// MARK: - 7-day metric trend lines

/// A switchable 7-day trend line: TIR %, CV %, mean glucose, or AUC>140.
/// Uses the shared per-day stats so the numbers match the daily cards.
struct MetricTrendChart: View {
    let days: [DailyGlucoseStats]
    let unit: GlucoseUnit

    enum Metric: String, CaseIterable, Identifiable {
        case tir = "TIR %"
        case cv = "CV %"
        case mean = "Mean"
        case auc = "AUC>140"
        var id: String { rawValue }
    }
    var initialMetric: Metric = .tir
    @State private var metric: Metric

    init(days: [DailyGlucoseStats],
         unit: GlucoseUnit,
         initialMetric: Metric = .tir) {
        self.days = days
        self.unit = unit
        self.initialMetric = initialMetric
        _metric = State(initialValue: initialMetric)
    }

    private func value(_ d: DailyGlucoseStats) -> Double? {
        switch metric {
        case .tir: return d.tir.map { $0 * 100 }
        case .cv: return d.cv
        case .mean: return d.mean
        case .auc: return d.aucAbove140
        }
    }

    private struct Point: Identifiable {
        var id: Date { date }
        let date: Date
        let value: Double
    }

    var body: some View {
        let pts: [Point] = days.compactMap { d in
            guard let v = value(d) else { return nil }
            return Point(date: Date(timeIntervalSince1970: d.dayEpochSeconds), value: v)
        }
        VStack(alignment: .leading, spacing: 10) {
            Picker("Metric", selection: $metric) {
                ForEach(Metric.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if pts.count < 2 {
                EmptyChart(text: "A couple more days and the trend shows up.")
            } else {
                Chart(pts) { p in
                    LineMark(x: .value("Day", p.date), y: .value(metric.rawValue, p.value))
                        .foregroundStyle(ChartColors.inRange)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .interpolationMethod(.monotone)
                    PointMark(x: .value("Day", p.date), y: .value(metric.rawValue, p.value))
                        .foregroundStyle(ChartColors.inRange)
                        .symbolSize(36)
                        .annotation(position: .top, spacing: 4) {
                            Text(axisText(p.value))
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic) { v in
                        AxisGridLine().foregroundStyle(.white.opacity(0.08))
                        AxisValueLabel {
                            if let d = v.as(Date.self) {
                                Text(d.formatted(.dateTime.weekday(.abbreviated)))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                        }
                    }
                }
            }
        }
    }

    private func axisText(_ v: Double) -> String {
        switch metric {
        case .mean: return unit.format(fromMgdl: v)
        default: return "\(Int(v.rounded()))"
        }
    }
}

// MARK: - 7-day daily Balance bars

/// The daily Balance score (0–100) as bars over the last 7 days — the "how is
/// my week trending" view. A day with too few samples (no meaningful score)
/// leaves its bar blank.
struct DailyBarsChart: View {
    let days: [DailyGlucoseStats]

    private struct Bar: Identifiable {
        let id: Int
        let date: Date
        let value: Int
    }

    private func color(_ score: Int) -> Color {
        switch score {
        case 70...: return ChartColors.inRange
        case 40..<70: return Color(red: 0.95, green: 0.78, blue: 0.42)
        default: return ChartColors.high
        }
    }

    private var bars: [Bar] {
        days.enumerated().compactMap { i, d in
            d.balance.map { Bar(id: i, date: Date(timeIntervalSince1970: d.dayEpochSeconds), value: $0) }
        }
    }

    var body: some View {
        if bars.isEmpty {
            EmptyChart(text: "Balance needs a few readings a day — it appears as days fill in.")
        } else {
            Chart(bars) { b in
                BarMark(x: .value("Day", b.date), y: .value("Balance", b.value))
                    .foregroundStyle(color(b.value).opacity(0.85))
                    .cornerRadius(3)
                    .annotation(position: .top, spacing: 3) {
                        Text("\(b.value)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
            }
            .chartYScale(domain: 0...100)
            .chartXAxis {
                AxisMarks(values: .automatic) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let d = v.as(Date.self) {
                            Text(d.formatted(.dateTime.weekday(.abbreviated)))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: [0, 50, 100]) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let val = v.as(Int.self) {
                            Text("\(val)").foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Generic 7-day daily bars

/// A bar for a per-day numeric value over the last 7 days (used for daily
/// kcal, and any other day-keyed number the sheets surface). `tint` colors the
/// bars; days that produced no value leave a blank slot.
struct DailyValueBarsChart: View {
    let days: [(date: Date, value: Double?)]
    let tint: Color
    let formatValue: (Double) -> String

    private struct Bar: Identifiable {
        let id: Int
        let date: Date
        let value: Double
    }

    private var bars: [Bar] {
        days.enumerated().compactMap { i, d in
            d.value.map { Bar(id: i, date: d.date, value: $0) }
        }
    }

    var body: some View {
        if bars.isEmpty {
            EmptyChart(text: "Nothing logged in this window yet.")
        } else {
            let maxV = bars.map(\.value).max() ?? 1
            Chart(bars) { b in
                BarMark(x: .value("Day", b.date), y: .value("Value", b.value))
                    .foregroundStyle(tint.opacity(0.85))
                    .cornerRadius(3)
                    .annotation(position: .top, spacing: 3) {
                        Text(formatValue(b.value))
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
            }
            .chartYScale(domain: 0...maxV * 1.15)
            .chartXAxis {
                AxisMarks(values: .automatic) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let d = v.as(Date.self) {
                            Text(d.formatted(.dateTime.weekday(.abbreviated)))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let val = v.as(Double.self) {
                            Text(formatValue(val)).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Meal response curve

/// The glucose curve around ONE meal: the 30 min before (baseline) through
/// the 3 h after. The pre-meal baseline is drawn as a dashed reference line
/// so the response (spike / dip / flat) reads at a glance. `samples` should
/// already be the series (the caller passes everything; the chart clips to
/// the window itself so it is safe to hand it the full 7-day series).
struct MealResponseChart: View {
    let samples: [GlucoseSample]
    let mealDate: Date
    /// The pre-meal baseline (mg/dL). When nil (not enough pre-meal data) no
    /// reference line is drawn.
    let baselineMgdl: Double?
    let unit: GlucoseUnit

    var body: some View {
        let winLo = mealDate.addingTimeInterval(-30 * 60)
        let winHi = mealDate.addingTimeInterval(180 * 60)
        let window = samples
            .filter { $0.date >= winLo && $0.date <= winHi }
            .sorted { $0.date < $1.date }

        if window.count < 3 {
            EmptyChart(text: "Not enough readings around this meal to draw its curve yet.")
        } else {
            let values = window.map(\.mgdl)
            let lo: Double = max(0, min(60, values.min() ?? 60) - 5)
            let hi: Double = max(200, values.max() ?? 140) + 5
            Chart {
                targetBand()
                if let base = baselineMgdl {
                    RuleMark(y: .value("Baseline", base))
                        .foregroundStyle(.white.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .annotation(position: .bottomTrailing, spacing: 2) {
                            Text("baseline \(unit.format(fromMgdl: base))")
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                }
                RuleMark(x: .value("Meal", mealDate))
                    .foregroundStyle(ChartColors.mealMarker.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .annotation(position: .top, spacing: 2) {
                        Image(systemName: "fork.knife")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(ChartColors.mealMarker)
                    }
                ForEach(window) { s in
                    AreaMark(x: .value("Time", s.date), y: .value("Glucose", s.mgdl))
                        .foregroundStyle(
                            LinearGradient(colors: [CluecoseTheme.glow(for: .inRange).opacity(0.30), .clear],
                                           startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.catmullRom)
                    LineMark(x: .value("Time", s.date), y: .value("Glucose", s.mgdl))
                        .foregroundStyle(
                            LinearGradient(colors: [Color(red: 0.45, green: 0.95, blue: 0.75),
                                                    Color(red: 0.35, green: 0.80, blue: 0.95)],
                                           startPoint: .leading, endPoint: .trailing))
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .interpolationMethod(.catmullRom)
                }
            }
            .chartYScale(domain: lo...hi)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute, count: 30)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel(format: .dateTime.hour().minute())
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [lo, (lo + hi) / 2, hi]) { v in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel {
                        if let val = v.as(Double.self) {
                            Text(unit.format(fromMgdl: val)).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Macro donut

/// The protein / carbs / fat split of a day's logged macros, as a kcal donut.
/// A macro with no data is simply absent (not zero) — matching the shared
/// `MacroSplit` nil-aware contract.
struct MacroDonut: View {
    let split: MacroSplit

    private struct Slice: Identifiable {
        let id: String
        let kcal: Double
        let fraction: Double?
        let color: Color
    }

    private var slices: [Slice] {
        var out: [Slice] = []
        if let p = split.proteinKcal, p > 0 {
            out.append(.init(id: "protein", kcal: p, fraction: split.proteinFraction, color: ChartColors.macroProtein))
        }
        if let c = split.carbsKcal, c > 0 {
            out.append(.init(id: "carbs", kcal: c, fraction: split.carbsFraction, color: ChartColors.macroCarbs))
        }
        if let f = split.fatKcal, f > 0 {
            out.append(.init(id: "fat", kcal: f, fraction: split.fatFraction, color: ChartColors.macroFat))
        }
        return out
    }

    var body: some View {
        if slices.isEmpty {
            EmptyChart(text: "No macro data yet — log a meal with protein, carbs or fat.")
        } else {
            HStack(spacing: 16) {
                Chart(slices) { s in
                    SectorMark(
                        angle: .value("kcal", s.kcal),
                        innerRadius: .ratio(0.62),
                        angularInset: 1.5)
                    .foregroundStyle(s.color)
                    .cornerRadius(3)
                }
                .chartBackground { _ in
                    VStack(spacing: 0) {
                        Text("\(Int(split.totalKcal ?? 0))")
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                        Text("kcal")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(width: 132, height: 132)

                VStack(alignment: .leading, spacing: 8) {
                    legendRow("Protein", kcal: split.proteinKcal, fraction: split.proteinFraction, color: ChartColors.macroProtein)
                    legendRow("Carbs", kcal: split.carbsKcal, fraction: split.carbsFraction, color: ChartColors.macroCarbs)
                    legendRow("Fat", kcal: split.fatKcal, fraction: split.fatFraction, color: ChartColors.macroFat)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func legendRow(_ name: String, kcal: Double?, fraction: Double?, color: Color) -> some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(name)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.8))
            Spacer()
            Text(kcal.map { "\(Int($0.rounded())) kcal" } ?? "—")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
            Text(fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.45))
                .frame(minWidth: 30, alignment: .trailing)
        }
    }
}

// MARK: - Balance score gauge

/// The current 0–100 Balance score as a ring. An ESTIMATE index (a blend of
/// TIR, CV and storage AUC), not a medical score — the sheet carries the
/// honest caption.
struct BalanceScoreGauge: View {
    let score: Int?

    var body: some View {
        if let score {
            let fraction = CGFloat(min(max(score, 0), 100)) / 100
            let tint = tint(for: score)
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.10), lineWidth: 15)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(
                        AngularGradient(colors: [tint.opacity(0.7), tint], center: .center),
                        style: StrokeStyle(lineWidth: 15, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .shadow(color: tint.opacity(0.5), radius: 8)
                VStack(spacing: 0) {
                    Text("\(score)")
                        .font(.system(size: 52, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .shadow(color: tint.opacity(0.6), radius: 12)
                    Text("Balance")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))
                    Text("estimate · 0–100")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1, contentMode: .fit)
        } else {
            EmptyChart(text: "Balance needs a few more readings to compute.")
        }
    }

    private func tint(for score: Int) -> Color {
        switch score {
        case 70...: return ChartColors.inRange
        case 40..<70: return Color(red: 0.95, green: 0.78, blue: 0.42)
        default: return ChartColors.high
        }
    }
}
