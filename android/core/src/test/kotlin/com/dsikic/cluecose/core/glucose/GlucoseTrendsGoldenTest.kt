//
//  GlucoseTrendsGoldenTest.kt
//  CluecoseCore (Android `:core`)
//
//  Golden tests for GlucoseTrends — the Kotlin mirror of
//  `CluecoseCore/Sources/CluecoseCore/GlucoseTrends.swift`. Runs the SAME
//  `trends-*.json` fixture files the Swift `GlucoseTrendsTests` runs, so
//  Kotlin and Swift stay behaviorally identical (same mechanism as the
//  parse/insight/patterns fixtures).
//
//  Comparison is field-by-field with a small numeric tolerance; a JSON
//  `null` (or absent key) means "expect null".
//

package com.dsikic.cluecose.core.glucose

import com.dsikic.cluecose.core.food.FixtureLoader
import com.dsikic.cluecose.core.food.FoodTotals
import com.dsikic.cluecose.core.food.assertClose
import com.dsikic.cluecose.core.food.optNum
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test

private fun samples(fxName: String, obj: JsonObject): List<GlucosePoint> {
    val arr = (obj["samples"] as? JsonArray) ?: error("$fxName: missing samples")
    return arr.map { it.jsonObject }
        .map { s ->
            GlucosePoint(
                epochSeconds = optNum(s["epochSeconds"]) ?: 0.0,
                mgdl = optNum(s["mgdl"]) ?: 0.0,
            )
        }
}

/** An Int-valued (possibly null) fixture value: JSON null/absent → null. */
private fun assertIntClose(got: Int?, want: kotlinx.serialization.json.JsonElement?, ctx: String) {
    when {
        want == null || want is JsonNull -> check(got == null) { "$ctx: expected null, got $got" }
        else -> {
            val w = optNum(want)?.toInt() ?: error("$ctx: expected int, got $want")
            check(got == w) { "$ctx: got $got, want $w" }
        }
    }
}

// MARK: - Hourly TIR (golden)

class GlucoseTrendsHourlyTests {

    @Test
    fun hourlyGoldenFixtures() {
        for (fileName in FixtureLoader.fixtureFiles("trends-hourly-")) {
            val fx = FixtureLoader.loadFixture(fileName)
            val expect = fx.expect ?: error("${fx.name}: missing expect")
            val now = fx.d("nowEpochSeconds") ?: error("${fx.name}: missing nowEpochSeconds")
            val window = fx.d("windowSeconds") ?: error("${fx.name}: missing windowSeconds")
            val points = samples(fx.name, fx.obj)

            val got = GlucoseTrends.hourlyTimeInRange(points, window, now)
            val ctx = "${fx.name}:"
            val wantCount = optNum(expect["bucketCount"])?.toInt() ?: 0
            check(got.size == wantCount) { "$ctx bucketCount: got ${got.size}, want $wantCount" }

            val wantBuckets = (expect["buckets"] as? JsonArray)?.map { it.jsonObject } ?: emptyList()
            check(got.size == wantBuckets.size) { "$ctx bucket array size: got ${got.size}, want ${wantBuckets.size}" }
            for (i in wantBuckets.indices) {
                val b = got[i]
                val w = wantBuckets[i]
                val c = "$ctx bucket[$i]:"
                assertClose(b.startEpochSeconds, w["startEpochSeconds"], c + " startEpochSeconds")
                assertClose(b.coveredSeconds, w["coveredSeconds"], c + " coveredSeconds")
                assertClose(b.tir, w["tir"], c + " tir")
                assertClose(b.tar, w["tar"], c + " tar")
                assertClose(b.tbr, w["tbr"], c + " tbr")
                assertClose(b.minMgdl, w["minMgdl"], c + " minMgdl")
                assertClose(b.medianMgdl, w["medianMgdl"], c + " medianMgdl")
                assertClose(b.maxMgdl, w["maxMgdl"], c + " maxMgdl")
            }
        }
    }
}

// MARK: - Daily stats (golden)

class GlucoseTrendsDailyTests {

    @Test
    fun dailyGoldenFixtures() {
        for (fileName in FixtureLoader.fixtureFiles("trends-daily-")) {
            val fx = FixtureLoader.loadFixture(fileName)
            val expect = fx.expect ?: error("${fx.name}: missing expect")
            val now = fx.d("nowEpochSeconds") ?: error("${fx.name}: missing nowEpochSeconds")
            val days = optNum(fx.obj["days"])?.toInt() ?: 7
            val points = samples(fx.name, fx.obj)

            val got = GlucoseTrends.dailyGlucoseStats(points, days, now)
            val ctx = "${fx.name}:"
            val wantCount = optNum(expect["dayCount"])?.toInt() ?: 0
            check(got.size == wantCount) { "$ctx dayCount: got ${got.size}, want $wantCount" }

            val wantDays = (expect["days"] as? JsonArray)?.map { it.jsonObject } ?: emptyList()
            check(got.size == wantDays.size) { "$ctx day array size: got ${got.size}, want ${wantDays.size}" }
            for (i in wantDays.indices) {
                val d = got[i]
                val w = wantDays[i]
                val c = "$ctx day[$i]:"
                assertClose(d.dayEpochSeconds, w["dayEpochSeconds"], c + " dayEpochSeconds")
                val wantN = optNum(w["count"])?.toInt() ?: 0
                check(d.count == wantN) { "$c count: got ${d.count}, want $wantN" }
                assertClose(d.mean, w["mean"], c + " mean")
                assertClose(d.cv, w["cv"], c + " cv")
                assertClose(d.gmi, w["gmi"], c + " gmi")
                assertClose(d.tir, w["tir"], c + " tir")
                assertClose(d.tar, w["tar"], c + " tar")
                assertClose(d.tbr, w["tbr"], c + " tbr")
                assertClose(d.aucAbove140, w["aucAbove140"], c + " aucAbove140")
                assertIntClose(d.balance, w["balance"], c + " balance")
            }
        }
    }
}

// MARK: - Window stats (golden)

class GlucoseTrendsWindowTests {

    @Test
    fun windowGoldenFixtures() {
        for (fileName in FixtureLoader.fixtureFiles("trends-window-")) {
            val fx = FixtureLoader.loadFixture(fileName)
            val expect = fx.expect ?: error("${fx.name}: missing expect")
            val now = fx.d("nowEpochSeconds") ?: error("${fx.name}: missing nowEpochSeconds")
            val win = fx.d("windowSeconds") ?: error("${fx.name}: missing windowSeconds")
            val points = samples(fx.name, fx.obj)

            val got = GlucoseTrends.windowGlucoseStats(points, win, now)
            val ctx = "${fx.name}:"
            val wantCount = optNum(expect["count"])?.toInt() ?: 0
            check(got.count == wantCount) { "$ctx count: got ${got.count}, want $wantCount" }
            if (wantCount == 0) continue
            assertClose(got.mean, expect["mean"], ctx + " mean")
            assertClose(got.min, expect["min"], ctx + " min")
            assertClose(got.max, expect["max"], ctx + " max")
            assertClose(got.stdDev, expect["stdDev"], ctx + " stdDev")
            assertClose(got.cv, expect["cv"], ctx + " cv")
            assertClose(got.gmi, expect["gmi"], ctx + " gmi")
            assertClose(got.tir, expect["tir"], ctx + " tir")
            assertClose(got.tar, expect["tar"], ctx + " tar")
            assertClose(got.tbr, expect["tbr"], ctx + " tbr")
            assertClose(got.tbr2, expect["tbr2"], ctx + " tbr2")
            assertClose(got.aucAbove140, expect["aucAbove140"], ctx + " aucAbove140")
            assertClose(got.aucShare, expect["aucShare"], ctx + " aucShare")
        }
    }
}

// MARK: - Balance score (golden)

class GlucoseTrendsBalanceTests {

    @Test
    fun balanceGoldenFixtures() {
        for (fileName in FixtureLoader.fixtureFiles("trends-balance")) {
            val fx = FixtureLoader.loadFixture(fileName)
            val cases = (fx.obj["cases"] as? JsonArray)?.map { it.jsonObject }
                ?: error("${fx.name}: missing cases")
            for (c in cases) {
                val cn = c["name"]?.jsonPrimitive?.content ?: "?"
                val statsRaw = c["stats"]?.jsonObject ?: error("${fx.name}/$cn: missing stats")
                val expect = c["expect"]?.jsonObject ?: error("${fx.name}/$cn: missing expect")

                val stats = GlucoseStats()
                stats.count = optNum(statsRaw["count"])?.toInt() ?: 0
                stats.tir = optNum(statsRaw["tir"]) ?: 0.0
                stats.cv = optNum(statsRaw["cv"]) ?: 0.0
                stats.aucAbove140 = optNum(statsRaw["aucAbove140"]) ?: 0.0

                assertIntClose(GlucoseTrends.balanceScore(stats), expect["balance"],
                    "${fx.name}/$cn: balance")
            }
        }
    }
}

// MARK: - Macro split (golden)

class GlucoseTrendsMacroTests {

    @Test
    fun macroGoldenFixtures() {
        for (fileName in FixtureLoader.fixtureFiles("trends-macro")) {
            val fx = FixtureLoader.loadFixture(fileName)
            val cases = (fx.obj["cases"] as? JsonArray)?.map { it.jsonObject }
                ?: error("${fx.name}: missing cases")
            for (c in cases) {
                val cn = c["name"]?.jsonPrimitive?.content ?: "?"
                val totalsRaw = c["totals"]?.jsonObject ?: error("${fx.name}/$cn: missing totals")
                val expect = c["expect"]?.jsonObject ?: error("${fx.name}/$cn: missing expect")

                val totals = FoodTotals(
                    proteinG = optNum(totalsRaw["proteinG"]),
                    carbsG = optNum(totalsRaw["carbsG"]),
                    fatG = optNum(totalsRaw["fatG"]),
                )

                val m = GlucoseTrends.macroSplit(totals)
                val ctx = "${fx.name}/$cn:"
                assertClose(m.proteinKcal, expect["proteinKcal"], ctx + " proteinKcal")
                assertClose(m.carbsKcal, expect["carbsKcal"], ctx + " carbsKcal")
                assertClose(m.fatKcal, expect["fatKcal"], ctx + " fatKcal")
                assertClose(m.totalKcal, expect["totalKcal"], ctx + " totalKcal")
                assertClose(m.proteinFraction, expect["proteinFraction"], ctx + " proteinFraction")
                assertClose(m.carbsFraction, expect["carbsFraction"], ctx + " carbsFraction")
                assertClose(m.fatFraction, expect["fatFraction"], ctx + " fatFraction")
            }
        }
    }
}
