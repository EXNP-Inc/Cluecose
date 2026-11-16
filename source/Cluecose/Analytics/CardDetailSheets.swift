//
//  CardDetailSheets.swift
//  Cluecose
//
//  The per-card detail sheets: tapping the top-right arrow on any home card
//  opens a full-screen analytics view for that card's domain, built from the
//  ChartsKit views + the shared `GlucoseTrends` engine. Every number is
//  on-device (no LLM / network); the copy stays honest ("estimate / index,
//  not medical").
//
//  Kinds:
//    • hero     — the day at a glance: Balance score + 7-day trend + 24 h TIR.
//    • stats24h — the 24 h window: hourly TIR stack + variability + key stats.
//    • burnMode — storage pressure: AUC trend + current AUC + 24 h TIR.
//    • metrics  — the 24 h stat grid expanded: Balance gauge + 7-day Balance
//                 bars + switchable 7-day metric trend.
//    • history  — the glucose story: 48 h curve with meal markers + TIR stack
//                 + variability band.
//    • tips     — the full tip list with the numbers behind each.
//    • food     — the food domain: macro donut + 7-day kcal bars + the day's
//                 meals.
//    • patterns — the learn domain: hour-of-day heatmap + 7-day averages +
//                 coaching + the nutrition-sleep association (association,
//                 never causation).
//

import SwiftUI
import Charts
import CluecoseCore

// MARK: - Card identity

/// Which home card a detail sheet is for. `Identifiable` so the sheet can be
/// driven by `.sheet(item:)`.
enum CardKind: String, Identifiable {
    case hero, stats24h, burnMode, metrics, history, tips, food, patterns
    var id: String { rawValue }

    var title: String {
        switch self {
        case .hero: "Today"
        case .stats24h: "Last 24 hours"
        case .burnMode: "Metabolic state"
        case .metrics: "24 h metrics"
        case .history: "Glucose, last 48 h"
        case .tips: "Tips"
        case .food: "Food"
        case .patterns: "Learn"
        }
    }

    var icon: String {
        switch self {
        case .hero: "scope"
        case .stats24h: "chart.bar.fill"
        case .burnMode: "flame.fill"
        case .metrics: "gauge.with.dots.needle.67percent"
        case .history: "waveform.path.ecg"
        case .tips: "lightbulb.fill"
        case .food: "fork.knife"
        case .patterns: "chart.line.uptrend.xyaxis"
        }
    }
}

// MARK: - Shared detail arrow (top-right of every card header)

/// The 22×22 circular chevron placed at the top-right of each home card.
/// Opens that card's detail sheet. `label` names the target for VoiceOver
/// (and UI tests) since the visual affordance is just a chevron.
struct DetailArrow: View {
    var action: () -> Void
    var label: String = "Open details"
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: 22, height: 22)
                .background(.white.opacity(0.10), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - The detail sheet

struct CardDetailSheet: View {
    let kind: CardKind
    @ObservedObject var glucose: GlucoseModel
    @ObservedObject var food: FoodLogModel
    @Environment(\.dismiss) private var dismiss

    // MARK: Precomputed data (on-device via the shared engine)

    private var points: [GlucosePoint] { GlucoseTrends.points(from: glucose.allSamples) }
    private var nowEpoch: Double { Date().timeIntervalSince1970 }

    private var hourly24: [HourBucket] {
        GlucoseTrends.hourlyTimeInRange(points, windowSeconds: 24 * 3600, nowEpochSeconds: nowEpoch)
    }
    private var hourly48: [HourBucket] {
        GlucoseTrends.hourlyTimeInRange(points, windowSeconds: 48 * 3600, nowEpochSeconds: nowEpoch)
    }
    private var daily7: [DailyGlucoseStats] {
        GlucoseTrends.dailyGlucoseStats(points, days: 7, nowEpochSeconds: nowEpoch)
    }
    private var stats24: GlucoseStats {
        GlucoseTrends.windowGlucoseStats(points, windowSeconds: 24 * 3600, nowEpochSeconds: nowEpoch)
    }
    private var balance24: Int? { GlucoseTrends.balanceScore(stats: stats24) }

    /// Meals in the last 48 h for the marker overlay.
    private var meals48: [MealMarker] {
        let now = Date()
        return food.entries
            .filter { now.timeIntervalSince($0.date) <= 48 * 3600 }
            .sorted { $0.date < $1.date }
            .map { MealMarker(id: $0.id, date: $0.date, label: $0.description) }
    }

    /// Per-day kcal for the last 7 days (local days, oldest first).
    private var kcalDaily7: [(date: Date, value: Double?)] {
        let cal = Calendar.current
        let now = Date()
        guard let first = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)) else { return [] }
        var out: [(Date, Double?)] = []
        for offset in 0..<7 {
            guard let day = cal.date(byAdding: .day, value: offset, to: first) else { continue }
            let dayEntries = food.entries.filter { cal.isDate($0.date, inSameDayAs: day) }
            let kcal = dayEntries.compactMap(\.caloriesKcal).reduce(0, +)
            out.append((day, dayEntries.isEmpty ? nil : kcal))
        }
        return out
    }

    private var macro: MacroSplit {
        GlucoseTrends.macroSplit(totals: food.selectedDayTotals)
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    content
                    Spacer(minLength: 8)
                    honestyFooter
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var content: some View {
        switch kind {
        case .hero: heroContent
        case .stats24h: stats24hContent
        case .burnMode: burnModeContent
        case .metrics: metricsContent
        case .history: historyContent
        case .tips: tipsContent
        case .food: foodContent
        case .patterns: patternsContent
        }
    }

    // MARK: Sections

    private var heroContent: some View {
        VStack(spacing: 16) {
            BalanceScoreGauge(score: balance24)
                .frame(maxHeight: 240)
            chartSection("TIR, last 24 h") {
                TirStackedChart(buckets: hourly24).frame(height: 130)
            }
            chartSection("7-day trend") {
                MetricTrendChart(days: daily7, unit: glucose.unit).frame(height: 180)
            }
        }
    }

    private var stats24hContent: some View {
        VStack(spacing: 16) {
            quickStatsRow
            chartSection("TIR, last 24 h") {
                TirStackedChart(buckets: hourly24).frame(height: 150)
            }
            chartSection("Variability (hourly min → max)") {
                VariabilityBandChart(buckets: hourly24, unit: glucose.unit).frame(height: 170)
            }
        }
    }

    private var burnModeContent: some View {
        VStack(spacing: 16) {
            burnVerdict
            chartSection("Storage AUC, 7-day") {
                MetricTrendChart(days: daily7, unit: glucose.unit,
                                 initialMetric: .auc).frame(height: 180)
            }
            chartSection("TIR, last 24 h") {
                TirStackedChart(buckets: hourly24).frame(height: 140)
            }
        }
    }

    private var metricsContent: some View {
        VStack(spacing: 16) {
            BalanceScoreGauge(score: balance24)
                .frame(maxHeight: 220)
            chartSection("Balance, 7 days") {
                DailyBarsChart(days: daily7).frame(height: 170)
            }
            chartSection("7-day trend") {
                MetricTrendChart(days: daily7, unit: glucose.unit).frame(height: 180)
            }
        }
    }

    private var historyContent: some View {
        VStack(spacing: 16) {
            chartSection("Curve + meals") {
                MealMarkerGlucoseChart(samples: glucose.allSamples,
                                       meals: meals48,
                                       unit: glucose.unit)
                    .frame(height: 220)
            }
            chartSection("TIR, last 48 h") {
                TirStackedChart(buckets: hourly48).frame(height: 150)
            }
            chartSection("Variability, last 48 h") {
                VariabilityBandChart(buckets: hourly48, unit: glucose.unit).frame(height: 170)
            }
        }
    }

    private var tipsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if glucose.tips.isEmpty {
                Text("No tips right now — steady is good.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.5))
            } else {
                ForEach(glucose.tips) { tip in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: tip.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(tipTint(tip.kind))
                            .frame(width: 22)
                            .padding(.top, 1)
                        Text(tip.text)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
                }
            }
            chartSection("Where the tips come from — 7-day trend") {
                MetricTrendChart(days: daily7, unit: glucose.unit).frame(height: 180)
            }
        }
    }

    private var foodContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader("Macros, \(foodDayTitle)")
            MacroDonut(split: macro)
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))

            chartSection("Calories, 7 days") {
                DailyValueBarsChart(days: kcalDaily7, tint: CluecoseTheme.glow(for: .inRange)) {
                    "\(Int($0.rounded()))"
                }
                .frame(height: 160)
            }

            sectionHeader("Meals, \(foodDayTitle)")
            if food.dayEntries.isEmpty {
                Text("No meals logged \(foodDayTitle.lowercased()).")
                    .font(.footnote).foregroundStyle(.white.opacity(0.5))
            } else {
                ForEach(food.dayEntries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.description)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.white)
                            Text(entry.date, format: .dateTime.hour().minute())
                                .font(.caption2).foregroundStyle(.white.opacity(0.45))
                        }
                        Spacer()
                        if let kcal = entry.caloriesKcal {
                            Text("\(Int(kcal)) kcal")
                                .font(.footnote.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }
                    .padding(10)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    private var patternsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            chartSection("When glucose runs (7 days)") {
                HourOfDayHeatmap(points: points, nowEpochSeconds: nowEpoch)
                    .frame(height: 200)
            }
            sectionHeader("7-day food averages")
            patternsAverages
            if !food.coaching.isEmpty {
                sectionHeader("Worth asking yourself")
                coachingList
            }
            if !food.sleepInsights.isEmpty {
                sectionHeader("Nutrition ↔ sleep")
                sleepList
            }
        }
    }

    // MARK: Building blocks

    /// A titled chart sub-panel (label + content).
    private func chartSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ChartSection(title: title, content: content)
    }

    /// A standalone section label (no panel background).
    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.4))
            .kerning(0.4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var quickStatsRow: some View {
        let s = stats24
        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                         spacing: 10) {
            miniStat("Low 24 h", glucose.unit.format(fromMgdl: s.min))
            miniStat("High 24 h", glucose.unit.format(fromMgdl: s.max))
            miniStat("In range", "\(Int((s.tir * 100).rounded()))%")
            miniStat("Mean", glucose.unit.format(fromMgdl: s.mean))
            miniStat("CV", "\(Int(s.cv))%")
            miniStat("AUC>140", "\(Int(s.aucAbove140))")
        }
    }

    private func miniStat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.white.opacity(0.5))
            Text(value).font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit().foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private var burnVerdict: some View {
        let mode = glucose.burnMode
        let tint = tint(for: mode)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: mode.symbol)
                    .font(.system(size: 20)).foregroundStyle(tint)
                Text(mode.label.uppercased())
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .foregroundStyle(tint)
                Spacer()
            }
            HStack(alignment: .firstTextBaseline) {
                Text("AUC > 140")
                    .font(.caption2).foregroundStyle(.white.opacity(0.45))
                Text("\(Int(stats24.aucAbove140))")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .monospacedDigit().foregroundStyle(.white)
                Text("mg/dL·min of storage pressure (24 h)")
                    .font(.caption2).foregroundStyle(.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
    }

    private var patternsAverages: some View {
        let p = food.patterns
        return VStack(spacing: 6) {
            avgRow(avg("Calories", p.avgKcalPerDay, "kcal/day"),
                   avg("Protein", p.avgProteinPerDay, "g/day"),
                   avg("Carbs", p.avgCarbsPerDay, "g/day"))
            avgRow(avg("Fat", p.avgFatPerDay, "g/day"),
                   avg("Sodium", p.avgSodiumPerDay, "mg/day"),
                   avg("Caffeine", p.avgCaffeinePerDay, "mg/day"))
        }
    }

    private func avgRow(_ cells: (String, String)...) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { i, cell in
                if i > 0 { Rectangle().fill(.white.opacity(0.1)).frame(width: 1) }
                VStack(spacing: 2) {
                    Text(cell.0).font(.caption2).foregroundStyle(.white.opacity(0.5))
                    Text(cell.1).font(.footnote.weight(.semibold))
                        .monospacedDigit().foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func avg(_ title: String, _ value: Double?, _ unit: String) -> (String, String) {
        (title, value.map { String(format: "%.0f %@", $0, unit) } ?? "—")
    }

    private var coachingList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(food.coaching, id: \.self) { q in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "questionmark.circle")
                        .font(.footnote).foregroundStyle(.white.opacity(0.5)).padding(.top, 1)
                    Text(q).font(.footnote).foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var sleepList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(food.sleepInsights, id: \.self) { line in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "moon.fill")
                        .font(.footnote).foregroundStyle(CluecoseTheme.glow(for: .low)).padding(.top, 1)
                    Text(line).font(.footnote).foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("An association from your own logged data, not a cause-and-effect claim.")
                .font(.caption2).foregroundStyle(.white.opacity(0.3))
        }
    }

    private var foodDayTitle: String {
        Calendar.current.isDateInToday(food.selectedDay)
            ? "today"
            : food.selectedDay.formatted(.dateTime.weekday(.abbreviated).day())
    }

    private func tipTint(_ kind: GlucoseTip.Kind) -> Color {
        switch kind {
        case .low: return CluecoseTheme.glow(for: .low)
        case .high: return CluecoseTheme.glow(for: .high)
        case .variability, .range, .storage: return Color(red: 1.0, green: 0.62, blue: 0.35)
        case .good: return CluecoseTheme.glow(for: .inRange)
        }
    }

    private func tint(for mode: BurnMode) -> Color {
        switch mode {
        case .storing: return Color(red: 1.0, green: 0.62, blue: 0.35)
        case .balanced: return Color(red: 0.30, green: 0.92, blue: 0.60)
        case .burning: return Color(red: 0.45, green: 0.78, blue: 1.0)
        }
    }

    private var honestyFooter: some View {
        Text("Estimates and indices computed on-device from your glucose and logged meals. Not a medical device; not medical advice.")
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.3))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 4)
    }
}

// MARK: - Reusable section wrapper (shared by all detail sheets)

/// A titled sub-panel: a small uppercase label + the chart/content, on a
/// subtle rounded background. Keeps the sheets' sections visually consistent.
struct ChartSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.4))
                .kerning(0.4)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

