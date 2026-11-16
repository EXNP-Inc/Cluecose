//
//  GlucoseTrends.kt
//  CluecoseCore (Android `:core` mirror)
//
//  Kotlin mirror of `CluecoseCore/Sources/CluecoseCore/GlucoseTrends.swift`.
//  Deterministic, on-device trend math for the analytics surfaces:
//
//    • `hourlyTimeInRange` — time-in-range stacked by hour of the trailing
//      window (the TIR band chart and the hour-of-day heatmap).
//    • `dailyGlucoseStats` — per-UTC-day stats for the trailing N days
//      (the 7-day metric trends, the daily bars, the Balance trend).
//    • `windowGlucoseStats` — the same stats block the iOS
//      `GlucoseAnalytics.stats` produces, but with an explicit
//      `nowEpochSeconds` so it is deterministic and golden-testable.
//    • `balanceScore` — a 0–100 composite "glucose balance" index from TIR,
//      CV and storage AUC. An ESTIMATE / index, not a medical score.
//    • `macroSplit` — macro kcal split from daily food totals (4/4/9 kcal/g).
//
//  Cross-platform contract (same idiom as PatternsEngine / MealInsight):
//    • Inputs are (epochSeconds, mgdl) points, NOT dates — no time-zone or
//      clock coupling, and the golden fixtures carry plain numbers.
//    • Day boundaries are UTC calendar days (floor(epoch/86400)), matching
//      PatternsEngine. Hour buckets are UTC hours (floor(epoch/3600)).
//    • Gaps: an interval between two consecutive samples counts toward
//      covered time and AUC only when 0 < dt <= 15 minutes (the same rule
//      the iOS stats use). The last sample covers up to min(now, +60 s)
//      toward the time categories, never toward AUC.
//    • TIR/TAR/TBR category per interval is the LEFT sample's value;
//      AUC>140 is the trapezoid of max(0, v - 140) in mg/dL·min.
//
//  All bucket math is done in TIMESTAMP space (bucket start =
//  floor(t / period) * period), never in bucket-index space.
//
//  The NUMERIC outputs below are the parity contract, golden-tested from
//  the shared `trends-*.json` fixtures (the Swift tests run the same
//  files).
//

package com.dsikic.cluecose.core.glucose

import com.dsikic.cluecose.core.food.FoodTotals
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

// MARK: - Inputs / outputs

/** One glucose reading as plain numbers (no Date): the golden-test currency. */
data class GlucosePoint(
    val epochSeconds: Double,
    val mgdl: Double,
)

/**
 * Time-in-range coverage for one UTC hour of the trailing window.
 * `tir/tar/tbr` are fractions of the hour's COVERED time (0…1); they are 0
 * when the hour has no covered time. `null` min/median/max = no samples in
 * the hour.
 */
data class HourBucket(
    var startEpochSeconds: Double = 0.0,
    var coveredSeconds: Double = 0.0,
    var tir: Double = 0.0,
    var tar: Double = 0.0,
    var tbr: Double = 0.0,
    var minMgdl: Double? = null,
    var medianMgdl: Double? = null,
    var maxMgdl: Double? = null,
)

/**
 * Per-UTC-day stats for one day of the trailing window. Null when the day
 * has no data (or no covered time for the time-based fields), so the UI can
 * render gaps honestly.
 */
data class DailyGlucoseStats(
    var dayEpochSeconds: Double = 0.0,
    var count: Int = 0,
    var mean: Double? = null,
    var cv: Double? = null,
    /** GMI = 3.31 + 0.0239 × mean, in %. */
    var gmi: Double? = null,
    var tir: Double? = null,
    var tar: Double? = null,
    var tbr: Double? = null,
    /** AUC above 140 mg/dL for the day, in mg/dL·min. */
    var aucAbove140: Double? = null,
    /** The 0–100 Balance index for the day (null when not meaningful). */
    var balance: Int? = null,
)

/** Macro split of a day's food totals, in kcal and fractions of the total. */
data class MacroSplit(
    var proteinKcal: Double? = null,
    var carbsKcal: Double? = null,
    var fatKcal: Double? = null,
    /** Sum of the three macro kcal components (null when none are known). */
    var totalKcal: Double? = null,
    var proteinFraction: Double? = null,
    var carbsFraction: Double? = null,
    var fatFraction: Double? = null,
)

/**
 * The stats block for a time window — the Kotlin twin of the iOS
 * `GlucoseStats`. Field meanings match 1:1.
 */
data class GlucoseStats(
    var count: Int = 0,
    var mean: Double = 0.0,
    var min: Double = 0.0,
    var max: Double = 0.0,
    var stdDev: Double = 0.0,
    /** Coefficient of variation (stdDev / mean), in %. */
    var cv: Double = 0.0,
    /** GMI = 3.31 + 0.0239 × mean, in %. */
    var gmi: Double = 0.0,
    /** Fraction of covered minutes in range (70–180 mg/dL). 0…1. */
    var tir: Double = 0.0,
    /** Fraction of covered minutes above 180. */
    var tar: Double = 0.0,
    /** Fraction of covered minutes below 70. */
    var tbr: Double = 0.0,
    /** Fraction of covered minutes below 54 (severe low). */
    var tbr2: Double = 0.0,
    /** AUC above 140 mg/dL, in mg/dL·min. */
    var aucAbove140: Double = 0.0,
    /** AUC above 140 as a fraction of the covered time. */
    var aucShare: Double = 0.0,
) {
    /** True when there were not enough samples to say anything. */
    val isMeaningful: Boolean get() = count >= 4
}

// MARK: - Per-bucket accumulators (internal, not part of the contract)

private class HourAcc {
    var inRange = 0.0
    var above = 0.0
    var below = 0.0
    var covered = 0.0
    val values = ArrayList<Double>()
}

private class DayAcc {
    val values = ArrayList<Double>()
    var inRange = 0.0
    var above = 0.0
    var below = 0.0
    var covered = 0.0
    var auc = 0.0
}

// MARK: - Engine

object GlucoseTrends {

    const val daySeconds: Double = 86_400.0
    const val hourSeconds: Double = 3_600.0
    /** Max interval that still counts toward covered time / AUC (15 min). */
    const val maxGapSeconds: Double = 900.0
    /** Storage-pressure threshold (mg/dL·min over a full day). */
    const val storageAUC24h: Double = 2000.0

    // MARK: Hourly TIR

    /**
     * Time-in-range fractions per UTC hour over the trailing [windowSeconds]
     * ending at [nowEpochSeconds]. One bucket per UTC hour the window
     * touches (including partial boundary hours), oldest first.
     */
    fun hourlyTimeInRange(
        points: List<GlucosePoint>,
        windowSeconds: Double,
        nowEpochSeconds: Double,
    ): List<HourBucket> {
        val cutoff = nowEpochSeconds - windowSeconds
        val firstHourStart = floor(cutoff / hourSeconds) * hourSeconds
        val lastHourStart = floor(nowEpochSeconds / hourSeconds) * hourSeconds
        val hourCount = ((lastHourStart - firstHourStart) / hourSeconds).toInt() + 1
        val acc = MutableList(hourCount) { HourAcc() }

        val inWindow = points
            .filter { it.epochSeconds in cutoff..nowEpochSeconds }
            .sortedBy { it.epochSeconds }

        for (i in inWindow.indices) {
            val p = inWindow[i]
            val idx = ((floor(p.epochSeconds / hourSeconds) * hourSeconds - firstHourStart) / hourSeconds).toInt()
            if (idx !in acc.indices) continue
            acc[idx].values.add(p.mgdl)
            // End of the interval this sample covers: the next sample's time,
            // or min(now, +60 s) for the last one.
            val end: Double
            if (i == inWindow.lastIndex) {
                end = minOf(nowEpochSeconds, p.epochSeconds + 60)
            } else {
                val dt = inWindow[i + 1].epochSeconds - p.epochSeconds
                if (dt <= 0 || dt > maxGapSeconds) continue
                end = inWindow[i + 1].epochSeconds
            }
            addInterval(p.epochSeconds, end, p.mgdl, acc, firstHourStart)
        }

        return (0 until hourCount).map { i ->
            val a = acc[i]
            val b = HourBucket()
            b.startEpochSeconds = firstHourStart + i * hourSeconds
            b.coveredSeconds = a.covered
            if (a.covered > 0) {
                b.tir = a.inRange / a.covered
                b.tar = a.above / a.covered
                b.tbr = a.below / a.covered
            }
            if (a.values.isNotEmpty()) {
                b.minMgdl = a.values.min()
                b.maxMgdl = a.values.max()
                b.medianMgdl = median(a.values)
            }
            b
        }
    }

    /** Clip [from, to] to the hour buckets (left-sample category). Timestamps. */
    private fun addInterval(
        from: Double,
        to: Double,
        value: Double,
        acc: MutableList<HourAcc>,
        firstHourStart: Double,
    ) {
        var t = from
        if (t >= to) return
        var steps = 0
        while (t < to) {
            val hourStart = floor(t / hourSeconds) * hourSeconds
            val segEnd = minOf(to, hourStart + hourSeconds)
            if (segEnd <= t) break // defensive: impossible with sane input
            val dt = segEnd - t
            val idx = ((hourStart - firstHourStart) / hourSeconds).toInt()
            if (idx in acc.indices) {
                acc[idx].covered += dt
                when {
                    value in 70.0..180.0 -> acc[idx].inRange += dt
                    value > 180.0 -> acc[idx].above += dt
                    else -> acc[idx].below += dt
                }
            }
            t = segEnd
            steps++
            if (steps >= 1000) break // an interval is <= 15 min: at most 2 hours
        }
    }

    // MARK: Daily stats

    /**
     * Per-UTC-day stats for the trailing [days] UTC days ending at the UTC
     * day containing [nowEpochSeconds] (same day convention as
     * PatternsEngine). Oldest day first; every field is null-aware.
     */
    fun dailyGlucoseStats(
        points: List<GlucosePoint>,
        days: Int,
        nowEpochSeconds: Double,
    ): List<DailyGlucoseStats> {
        val n = max(days, 1)
        val nowDayStart = floor(nowEpochSeconds / daySeconds) * daySeconds
        val firstDayStart = nowDayStart - (n - 1) * daySeconds
        val acc = MutableList(n) { DayAcc() }

        val sorted = points.sortedBy { it.epochSeconds }
        for (i in sorted.indices) {
            val p = sorted[i]
            val dayStart = floor(p.epochSeconds / daySeconds) * daySeconds
            if (dayStart < firstDayStart || dayStart > nowDayStart) continue
            val idx = ((dayStart - firstDayStart) / daySeconds).toInt()
            if (idx !in acc.indices) continue
            acc[idx].values.add(p.mgdl)

            if (i == sorted.lastIndex) {
                // Last sample covers min(now, +60 s) toward the time
                // categories but never toward AUC.
                addDayInterval(p.epochSeconds, minOf(nowEpochSeconds, p.epochSeconds + 60),
                    p.mgdl, p.mgdl, acc, firstDayStart, countAUC = false)
                continue
            }
            val next = sorted[i + 1]
            val dt = next.epochSeconds - p.epochSeconds
            if (dt <= 0 || dt > maxGapSeconds) continue
            addDayInterval(p.epochSeconds, next.epochSeconds, p.mgdl, next.mgdl, acc, firstDayStart)
        }

        return (0 until n).map { i ->
            val s = DailyGlucoseStats()
            s.dayEpochSeconds = firstDayStart + i * daySeconds
            val a = acc[i]
            s.count = a.values.size
            if (a.values.isNotEmpty()) {
                val mean = a.values.sum() / a.values.size
                val variance = a.values.sumOf { (it - mean) * (it - mean) } / a.values.size
                val stdDev = sqrt(variance)
                s.mean = mean
                s.cv = if (mean > 0) stdDev / mean * 100 else 0.0
                s.gmi = 3.31 + 0.0239 * mean
            }
            if (a.covered > 0) {
                s.tir = a.inRange / a.covered
                s.tar = a.above / a.covered
                s.tbr = a.below / a.covered
                s.aucAbove140 = a.auc / 60
            }
            if (s.tir != null && s.cv != null && s.aucAbove140 != null && s.count >= 4) {
                val stats = GlucoseStats()
                stats.count = s.count
                stats.tir = s.tir!!
                stats.cv = s.cv!!
                stats.aucAbove140 = s.aucAbove140!!
                s.balance = balanceScore(stats)
            }
            s
        }
    }

    /** Clip [from, to] onto the UTC days. Timestamps. */
    private fun addDayInterval(
        from: Double,
        to: Double,
        v1: Double,
        v2: Double,
        acc: MutableList<DayAcc>,
        firstDayStart: Double,
        countAUC: Boolean = true,
    ) {
        var t = from
        if (t >= to) return
        var vStart = v1
        val fullDt = to - from
        var steps = 0
        while (t < to) {
            val dayStart = floor(t / daySeconds) * daySeconds
            val segEnd = minOf(to, dayStart + daySeconds)
            if (segEnd <= t) break
            val dt = segEnd - t
            val idx = ((dayStart - firstDayStart) / daySeconds).toInt()
            // The segment's end value is the original interval linearly
            // interpolated at segEnd.
            val vEnd = v1 + (v2 - v1) * (segEnd - from) / (if (fullDt == 0.0) 1.0 else fullDt)
            if (idx in acc.indices) {
                acc[idx].covered += dt
                // Covered-time category: the LEFT sample of the interval.
                when {
                    v1 in 70.0..180.0 -> acc[idx].inRange += dt
                    v1 > 180.0 -> acc[idx].above += dt
                    else -> acc[idx].below += dt
                }
                if (countAUC) {
                    val y1 = max(0.0, vStart - 140.0)
                    val y2 = max(0.0, vEnd - 140.0)
                    acc[idx].auc += (y1 + y2) / 2 * dt
                }
            }
            vStart = vEnd
            t = segEnd
            steps++
            if (steps >= 1000) break
        }
    }

    // MARK: Window stats (deterministic twin of iOS GlucoseAnalytics.stats)

    /**
     * The full stats block for the trailing [windowSeconds] ending at
     * [nowEpochSeconds]. Same math and conventions as the iOS
     * `GlucoseAnalytics.stats(_:windowSeconds:)` — explicit `now` instead of
     * `Date()`, points instead of samples.
     */
    fun windowGlucoseStats(
        points: List<GlucosePoint>,
        windowSeconds: Double,
        nowEpochSeconds: Double,
    ): GlucoseStats {
        val cutoff = nowEpochSeconds - windowSeconds
        val recent = points
            .filter { it.epochSeconds in cutoff..nowEpochSeconds }
            .sortedBy { it.epochSeconds }
        if (recent.isEmpty()) return GlucoseStats()

        val values = recent.map { it.mgdl }
        val mean = values.sum() / values.size
        val variance = values.sumOf { (it - mean) * (it - mean) } / values.size
        val stdDev = sqrt(variance)

        var total = 0.0
        var inRange = 0.0
        var above = 0.0
        var below = 0.0
        var below2 = 0.0
        var auc = 0.0
        for (i in recent.indices) {
            val p = recent[i]
            val end = if (i == recent.lastIndex) minOf(nowEpochSeconds, p.epochSeconds + 60)
            else recent[i + 1].epochSeconds
            val dt = end - p.epochSeconds
            if (dt <= 0 || dt > maxGapSeconds) continue
            total += dt
            val v = p.mgdl
            if (v in 70.0..180.0) inRange += dt
            if (v > 180.0) above += dt
            if (v < 70.0) below += dt
            if (v < 54.0) below2 += dt
            if (i < recent.lastIndex) {
                val v2 = recent[i + 1].mgdl
                auc += (max(0.0, v - 140.0) + max(0.0, v2 - 140.0)) / 2 * dt
            }
        }

        val stats = GlucoseStats()
        stats.count = values.size
        stats.mean = mean
        stats.min = values.min()
        stats.max = values.max()
        stats.stdDev = stdDev
        stats.cv = if (mean > 0) stdDev / mean * 100 else 0.0
        stats.gmi = 3.31 + 0.0239 * mean
        if (total > 0) {
            stats.tir = inRange / total
            stats.tar = above / total
            stats.tbr = below / total
            stats.tbr2 = below2 / total
            stats.aucAbove140 = auc / 60
            stats.aucShare = auc / total / 140
        }
        return stats
    }

    // MARK: Balance score

    /**
     * The 0–100 glucose balance index: a weighted blend of
     *   • TIR normalized on 40%…90% (weight 0.5),
     *   • CV normalized on 25%…44% (weight 0.25),
     *   • storage AUC normalized on ≤500…≥2000 mg/dL·min (weight 0.25).
     * An ESTIMATE, not a medical score. Null when the stats are not
     * meaningful (< 4 samples).
     */
    fun balanceScore(stats: GlucoseStats): Int? {
        if (!stats.isMeaningful) return null
        val tirNorm = clamp01((stats.tir - 0.40) / 0.50)
        val cvNorm = clamp01((44.0 - stats.cv) / 19.0)
        val aucNorm = clamp01((storageAUC24h - stats.aucAbove140) / (storageAUC24h - storageAUC24h / 4))
        return kotlin.math.round(100 * (0.5 * tirNorm + 0.25 * cvNorm + 0.25 * aucNorm)).toInt()
    }

    // MARK: Macro split

    /**
     * Split a day's food totals into macro kcal (4 kcal/g protein, 4 kcal/g
     * carbs, 9 kcal/g fat) and fractions of the macro-kcal total.
     * A missing macro keeps a NULL fraction (absent, not a zero share).
     */
    fun macroSplit(totals: FoodTotals): MacroSplit {
        val m = MacroSplit()
        totals.proteinG?.let { m.proteinKcal = it * 4 }
        totals.carbsG?.let { m.carbsKcal = it * 4 }
        totals.fatG?.let { m.fatKcal = it * 9 }
        var total = 0.0
        var any = false
        for (v in listOfNotNull(m.proteinKcal, m.carbsKcal, m.fatKcal)) {
            total += v
            any = true
        }
        if (any) {
            m.totalKcal = total
            if (total > 0) {
                m.proteinKcal?.let { m.proteinFraction = it / total }
                m.carbsKcal?.let { m.carbsFraction = it / total }
                m.fatKcal?.let { m.fatFraction = it / total }
            }
        }
        return m
    }

    // MARK: - Helpers

    fun clamp01(x: Double): Double = min(1.0, max(0.0, x))

    fun median(values: List<Double>): Double {
        val v = values.sorted()
        val n = v.size
        if (n == 0) return 0.0
        return if (n % 2 == 1) v[n / 2] else (v[n / 2 - 1] + v[n / 2]) / 2
    }
}
