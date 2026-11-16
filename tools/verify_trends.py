#!/usr/bin/env python3
"""Spec reference + golden-fixture generator for GlucoseTrends.

Implements the SPEC (documented in CluecoseCore/Sources/CluecoseCore/
GlucoseTrends.swift) independently so the fixture expectations are computed
by a second, simple implementation rather than by hand.

  • `python3 tools/verify_trends.py` — print every case (manual review).
  • `python3 tools/verify_trends.py --write` — (re)generate
    CluecoseCore/Sources/CluecoseCore/Resources/food/tests/trends-*.json.

All bucket math is done in TIMESTAMP space (bucket start =
floor(t / period) * period), mirroring the Swift implementation.
"""
import json
import math
import os

DAY = 86400.0
HOUR = 3600.0
MAX_GAP = 15 * 60
RES_DIR = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "CluecoseCore", "Sources", "CluecoseCore", "Resources", "food", "tests")


def clamp01(x):
    return min(1.0, max(0.0, x))


def median(vals):
    v = sorted(vals)
    n = len(v)
    if n == 0:
        return 0.0
    if n % 2 == 1:
        return v[n // 2]
    return (v[n // 2 - 1] + v[n // 2]) / 2


def hourly(points, window, now):
    cutoff = now - window
    first_hour_start = math.floor(cutoff / HOUR) * HOUR
    last_hour_start = math.floor(now / HOUR) * HOUR
    n = int((last_hour_start - first_hour_start) / HOUR) + 1
    acc = [dict(inr=0.0, above=0.0, below=0.0, cov=0.0, vals=[]) for _ in range(n)]
    pw = sorted([p for p in points if cutoff <= p[0] <= now])
    for i, (t, v) in enumerate(pw):
        idx = int((math.floor(t / HOUR) * HOUR - first_hour_start) / HOUR)
        if 0 <= idx < n:
            acc[idx]["vals"].append(v)
        if i == len(pw) - 1:
            end = min(now, t + 60)
        else:
            dt = pw[i + 1][0] - t
            if not (0 < dt <= MAX_GAP):
                continue
            end = pw[i + 1][0]
        tt = t
        steps = 0
        while tt < end:
            hs = math.floor(tt / HOUR) * HOUR
            seg_end = min(end, hs + HOUR)
            if seg_end <= tt:
                break
            dt = seg_end - tt
            idx = int((hs - first_hour_start) / HOUR)
            if 0 <= idx < n:
                acc[idx]["cov"] += dt
                if 70 <= v <= 180:
                    acc[idx]["inr"] += dt
                elif v > 180:
                    acc[idx]["above"] += dt
                else:
                    acc[idx]["below"] += dt
            tt = seg_end
            steps += 1
            if steps > 1000:
                raise RuntimeError("loop runaway")
    out = []
    for i in range(n):
        a = acc[i]
        b = dict(start=first_hour_start + i * HOUR, covered=a["cov"],
                 tir=a["inr"] / a["cov"] if a["cov"] > 0 else 0.0,
                 tar=a["above"] / a["cov"] if a["cov"] > 0 else 0.0,
                 tbr=a["below"] / a["cov"] if a["cov"] > 0 else 0.0)
        if a["vals"]:
            b.update(min=min(a["vals"]), med=median(a["vals"]), max=max(a["vals"]))
        out.append(b)
    return out


def daily(points, days, now):
    n = max(days, 1)
    now_day_start = math.floor(now / DAY) * DAY
    first_day_start = now_day_start - (n - 1) * DAY
    acc = [dict(vals=[], inr=0.0, above=0.0, below=0.0, cov=0.0, auc=0.0) for _ in range(n)]

    def add_day_interval(t0, t1, v1, v2, count_auc=True):
        t = t0
        if t >= t1:
            return
        v_start = v1
        full = t1 - t0
        steps = 0
        while t < t1:
            ds = math.floor(t / DAY) * DAY
            seg_end = min(t1, ds + DAY)
            if seg_end <= t:
                break
            dt = seg_end - t
            idx = int((ds - first_day_start) / DAY)
            v_end = v1 + (v2 - v1) * (seg_end - t0) / (full if full != 0 else 1)
            if 0 <= idx < n:
                acc[idx]["cov"] += dt
                if 70 <= v1 <= 180:
                    acc[idx]["inr"] += dt
                elif v1 > 180:
                    acc[idx]["above"] += dt
                else:
                    acc[idx]["below"] += dt
                if count_auc:
                    acc[idx]["auc"] += (max(0.0, v_start - 140) + max(0.0, v_end - 140)) / 2 * dt
            v_start = v_end
            t = seg_end
            steps += 1
            if steps > 1000:
                raise RuntimeError("loop runaway")

    sw = sorted(points)
    for i, (t, v) in enumerate(sw):
        ds = math.floor(t / DAY) * DAY
        if not (first_day_start <= ds <= now_day_start):
            continue
        idx = int((ds - first_day_start) / DAY)
        acc[idx]["vals"].append(v)
        if i == len(sw) - 1:
            add_day_interval(t, min(now, t + 60), v, v, count_auc=False)
            continue
        t2, v2 = sw[i + 1]
        dt = t2 - t
        if not (0 < dt <= MAX_GAP):
            continue
        add_day_interval(t, t2, v, v2, count_auc=True)

    def balance(count, tir, cv, auc):
        if count < 4:
            return None
        tn = clamp01((tir - 0.40) / 0.50)
        cn = clamp01((44 - cv) / 19)
        an = clamp01((2000 - auc) / (2000 - 2000 / 4))
        return round(100 * (0.5 * tn + 0.25 * cn + 0.25 * an))

    out = []
    for i in range(n):
        a = acc[i]
        s = dict(day=first_day_start + i * DAY, count=len(a["vals"]))
        if a["vals"]:
            vals = a["vals"]
            mean = sum(vals) / len(vals)
            var = sum((x - mean) ** 2 for x in vals) / len(vals)
            std = math.sqrt(var)
            s.update(mean=mean, cv=std / mean * 100 if mean > 0 else 0.0,
                     gmi=3.31 + 0.0239 * mean)
        if a["cov"] > 0:
            s.update(tir=a["inr"] / a["cov"], tar=a["above"] / a["cov"],
                     tbr=a["below"] / a["cov"], auc=a["auc"] / 60)
        if "tir" in s and "cv" in s and "auc" in s and s["count"] >= 4:
            s["balance"] = balance(s["count"], s["tir"], s["cv"], s["auc"])
        out.append(s)
    return out


def window(points, win, now):
    cutoff = now - win
    rec = sorted([p for p in points if cutoff <= p[0] <= now])
    if not rec:
        return dict(count=0)
    vals = [v for _, v in rec]
    mean = sum(vals) / len(vals)
    var = sum((x - mean) ** 2 for x in vals) / len(vals)
    std = math.sqrt(var)
    total = inr = above = below = below2 = 0.0
    auc = 0.0
    for i, (t, v) in enumerate(rec):
        if i == len(rec) - 1:
            end = min(now, t + 60)
        else:
            end = rec[i + 1][0]
        dt = end - t
        if not (0 < dt <= MAX_GAP):
            continue
        total += dt
        if 70 <= v <= 180:
            inr += dt
        if v > 180:
            above += dt
        if v < 70:
            below += dt
        if v < 54:
            below2 += dt
        if i < len(rec) - 1:
            v2 = rec[i + 1][1]
            auc += (max(0.0, v - 140) + max(0.0, v2 - 140)) / 2 * dt
    s = dict(count=len(vals), mean=mean, min=min(vals), max=max(vals), stdDev=std,
             cv=std / mean * 100 if mean > 0 else 0.0, gmi=3.31 + 0.0239 * mean)
    if total > 0:
        s.update(tir=inr / total, tar=above / total, tbr=below / total,
                 tbr2=below2 / total, auc=auc / 60, auc_share=auc / total / 140)
    return s


def balance_direct(count, tir, cv, auc):
    if count < 4:
        return None
    tn = clamp01((tir - 0.40) / 0.50)
    cn = clamp01((44 - cv) / 19)
    an = clamp01((2000 - auc) / (2000 - 2000 / 4))
    return round(100 * (0.5 * tn + 0.25 * cn + 0.25 * an))


def macro(p, c, f):
    pk = p * 4 if p is not None else None
    ck = c * 4 if c is not None else None
    fk = f * 9 if f is not None else None
    parts = [x for x in (pk, ck, fk) if x is not None]
    total = sum(parts) if parts else None

    def fr(x):
        if x is None or not total or total <= 0:
            return None
        return x / total

    return dict(proteinKcal=pk, carbsKcal=ck, fatKcal=fk, totalKcal=total,
                proteinFraction=fr(pk), carbsFraction=fr(ck), fatFraction=fr(fk))


def fmt(x, nd=10):
    if x is None:
        return "null"
    if isinstance(x, int):
        return str(x)
    s = f"{x:.{nd}f}".rstrip("0").rstrip(".")
    return s if s else "0"


# ---------------------------------------------------------------------------
# Fixture data (deterministic, hand-placed points)
# ---------------------------------------------------------------------------

def samples():
    """All point sets used by the fixtures, keyed by name."""
    out = {}

    # hourly-basic: now 2024-01-10 12:00 UTC, window 4 h, 10-min samples.
    out["hourly-basic"] = dict(
        now=1704888000.0, window=4 * 3600,
        samples=[(1704844800.0 + h * 3600 + m * 60, float({8: 100, 9: 200, 10: 60, 11: 100}[h]))
                 for h in (8, 9, 10, 11) for m in range(0, 60, 10)]
        + [(1704888000.0, 150.0)])

    # hourly-gap: now 12:30, window 3 h; a 30-min dropout at 10:00-10:20
    # must not count as covered time.
    out["hourly-gap"] = dict(
        now=1704889800.0, window=3 * 3600,
        samples=[(1704877200.0, 100), (1704877800.0, 120), (1704878400.0, 140),
                 (1704880200.0, 190), (1704880800.0, 185), (1704881400.0, 195),
                 (1704883800.0, 65), (1704884400.0, 60),
                 (1704886200.0, 100), (1704886800.0, 110), (1704887400.0, 120),
                 (1704888000.0, 130), (1704888600.0, 140)])

    # daily-basic: now 2024-01-10 12:30, 3 days, 10-min runs per day.
    out["daily-basic"] = dict(
        now=1704889800.0, days=3,
        samples=[(1704672000.0 + i * 600, float(v)) for i, v in enumerate([100, 120, 140, 160])]
        + [(1704758400.0 + 12 * 3600 + i * 600, float(v)) for i, v in enumerate([200, 220, 180, 160])]
        + [(1704844800.0 + 12 * 3600 + i * 600, float(v)) for i, v in enumerate([150, 155, 165, 170])])

    # daily-midnight: interval 23:55 → 00:05 crosses the UTC midnight;
    # covered time and AUC must split 5:5 across the two days.
    out["daily-midnight"] = dict(
        now=1704889800.0, days=2,
        samples=[(1704758400.0 + 23 * 3600 + (5 * i) * 60, float(v))
                 for i, v in enumerate([110, 115, 120, 125, 130])]
        + [(1704758400.0 + 23 * 3600 + 55 * 60, 100.0),
           (1704844800.0 + 5 * 60, 110.0)]
        + [(1704844800.0 + (15 + i * 10) * 60, float(v))
           for i, v in enumerate([200, 220, 190, 160, 150, 145, 135, 125])]
        + [(1704844800.0 + 12 * 3600 + 30 * 60, 130.0)])

    # window-basic: 2 h of 10-min samples ending exactly at now (13 samples).
    out["window-basic"] = dict(
        now=1704888000.0, window=2 * 3600,
        samples=[(1704888000.0 - (12 - i) * 600, float(100 + 10 * i)) for i in range(13)])

    # window-gap: a 40-min dropout inside the window must be dropped.
    out["window-gap"] = dict(
        now=1704888000.0, window=2 * 3600,
        samples=[(1704888000.0 - 7200 + off, float(v))
                 for off, v in zip([0, 600, 3000, 3600, 4200, 4800, 5400, 6000, 6600, 7200],
                                   [100, 110, 130, 140, 150, 160, 170, 180, 190, 200])])

    # window-severelow: a dip through the < 54 band then a rebound above 180,
    # so tbr2, tbr, tir and tar are all non-zero in one window.
    out["window-severelow"] = dict(
        now=1704888000.0, window=3600,
        samples=[(1704888000.0 - (6 - i) * 600, float(v))
                 for i, v in enumerate([50, 60, 68, 150, 190, 210, 185])])

    # window-few: < 4 samples → not meaningful (no balance).
    out["window-few"] = dict(
        now=1704888000.0, window=3600,
        samples=[(1704888000.0 - (2 - i) * 600, float(v))
                 for i, v in enumerate([100, 120, 140])])

    # window-empty: no points at all.
    out["window-empty"] = dict(now=1704888000.0, window=3600, samples=[])
    return out


# ---------------------------------------------------------------------------
# Fixture rendering
# ---------------------------------------------------------------------------

def hourly_expect(buckets):
    return {
        "bucketCount": len(buckets),
        "buckets": [
            dict(startEpochSeconds=b["start"], coveredSeconds=b["covered"],
                 tir=b["tir"], tar=b["tar"], tbr=b["tbr"],
                 minMgdl=b.get("min"), medianMgdl=b.get("med"), maxMgdl=b.get("max"))
            for b in buckets
        ],
    }


def daily_expect(days):
    return {
        "dayCount": len(days),
        "days": [
            dict(dayEpochSeconds=d["day"], count=d["count"],
                 mean=d.get("mean"), cv=d.get("cv"), gmi=d.get("gmi"),
                 tir=d.get("tir"), tar=d.get("tar"), tbr=d.get("tbr"),
                 aucAbove140=d.get("auc"), balance=d.get("balance"))
            for d in days
        ],
    }


def window_expect(s):
    if s.get("count", 0) == 0:
        return dict(count=0)
    return dict(count=s["count"], mean=s["mean"], min=s["min"], max=s["max"],
                stdDev=s["stdDev"], cv=s["cv"], gmi=s["gmi"], tir=s["tir"],
                tar=s["tar"], tbr=s["tbr"], tbr2=s["tbr2"],
                aucAbove140=s["auc"], aucShare=s["auc_share"])


def balance_cases():
    return [
        dict(name="perfect", stats=dict(count=100, tir=0.95, cv=20, aucAbove140=300)),
        dict(name="poor", stats=dict(count=100, tir=0.40, cv=44, aucAbove140=2000)),
        dict(name="mid", stats=dict(count=50, tir=0.65, cv=34.5, aucAbove140=1250)),
        dict(name="not-meaningful", stats=dict(count=3, tir=0.9, cv=10, aucAbove140=100)),
        dict(name="clamped-high", stats=dict(count=60, tir=0.999, cv=10, aucAbove140=0)),
        dict(name="clamped-low", stats=dict(count=60, tir=0.10, cv=60, aucAbove140=9999)),
    ]


def macro_cases():
    return [
        dict(name="full", totals=dict(proteinG=50, carbsG=200, fatG=60)),
        dict(name="partial", totals=dict(carbsG=100)),
        dict(name="none", totals=dict()),
    ]


def build_fixtures():
    s = samples()
    fixtures = {}

    fixtures["trends-hourly-basic.json"] = dict(
        name="hourly-basic",
        nowEpochSeconds=s["hourly-basic"]["now"],
        windowSeconds=s["hourly-basic"]["window"],
        samples=[dict(epochSeconds=t, mgdl=v) for t, v in s["hourly-basic"]["samples"]],
        expect=hourly_expect(hourly(s["hourly-basic"]["samples"],
                                    s["hourly-basic"]["window"], s["hourly-basic"]["now"])))

    fixtures["trends-hourly-gap.json"] = dict(
        name="hourly-gap",
        nowEpochSeconds=s["hourly-gap"]["now"],
        windowSeconds=s["hourly-gap"]["window"],
        samples=[dict(epochSeconds=t, mgdl=v) for t, v in s["hourly-gap"]["samples"]],
        expect=hourly_expect(hourly(s["hourly-gap"]["samples"],
                                    s["hourly-gap"]["window"], s["hourly-gap"]["now"])))

    fixtures["trends-daily-basic.json"] = dict(
        name="daily-basic",
        nowEpochSeconds=s["daily-basic"]["now"],
        days=3,
        samples=[dict(epochSeconds=t, mgdl=v) for t, v in s["daily-basic"]["samples"]],
        expect=daily_expect(daily(s["daily-basic"]["samples"], 3, s["daily-basic"]["now"])))

    fixtures["trends-daily-midnight.json"] = dict(
        name="daily-midnight",
        nowEpochSeconds=s["daily-midnight"]["now"],
        days=2,
        samples=[dict(epochSeconds=t, mgdl=v) for t, v in s["daily-midnight"]["samples"]],
        expect=daily_expect(daily(s["daily-midnight"]["samples"], 2, s["daily-midnight"]["now"])))

    for key, fname in [("window-basic", "trends-window-basic.json"),
                       ("window-gap", "trends-window-gap.json"),
                       ("window-severelow", "trends-window-severelow.json"),
                       ("window-few", "trends-window-few.json"),
                       ("window-empty", "trends-window-empty.json")]:
        fixtures[fname] = dict(
            name=key,
            nowEpochSeconds=s[key]["now"],
            windowSeconds=s[key]["window"],
            samples=[dict(epochSeconds=t, mgdl=v) for t, v in s[key]["samples"]],
            expect=window_expect(window(s[key]["samples"], s[key]["window"], s[key]["now"])))

    fixtures["trends-balance.json"] = dict(
        name="balance-cases",
        cases=[dict(name=c["name"],
                    stats=c["stats"],
                    expect=dict(balance=balance_direct(
                        c["stats"]["count"], c["stats"]["tir"],
                        c["stats"]["cv"], c["stats"]["aucAbove140"])))
               for c in balance_cases()])

    fixtures["trends-macro.json"] = dict(
        name="macro-cases",
        cases=[dict(name=c["name"], totals=c["totals"],
                    expect=macro(c["totals"].get("proteinG"),
                                 c["totals"].get("carbsG"),
                                 c["totals"].get("fatG")))
               for c in macro_cases()])
    return fixtures


def dump_fixtures():
    return {k: json.dumps(v, indent=2, sort_keys=True) + "\n"
            for k, v in build_fixtures().items()}


# ---------------------------------------------------------------------------
# Manual review printout
# ---------------------------------------------------------------------------

def main():
    s = samples()
    print("=== hourly-basic ===")
    for b in hourly(s["hourly-basic"]["samples"], 4 * 3600, s["hourly-basic"]["now"]):
        print({k: fmt(v) for k, v in b.items()})
    print("=== hourly-gap ===")
    for b in hourly(s["hourly-gap"]["samples"], 3 * 3600, s["hourly-gap"]["now"]):
        print({k: fmt(v) for k, v in b.items()})
    print("=== daily-basic ===")
    for b in daily(s["daily-basic"]["samples"], 3, s["daily-basic"]["now"]):
        print({k: fmt(v) for k, v in b.items()})
    print("=== daily-midnight ===")
    for b in daily(s["daily-midnight"]["samples"], 2, s["daily-midnight"]["now"]):
        print({k: fmt(v) for k, v in b.items()})
    for key in ("window-basic", "window-gap", "window-severelow", "window-few", "window-empty"):
        print(f"=== {key} ===")
        print({k: fmt(v) for k, v in window(s[key]["samples"], s[key]["window"], s[key]["now"]).items()})
    print("=== balance cases ===")
    for c in balance_cases():
        st = c["stats"]
        print(c["name"], balance_direct(st["count"], st["tir"], st["cv"], st["aucAbove140"]))
    print("=== macro cases ===")
    for c in macro_cases():
        m = macro(c["totals"].get("proteinG"), c["totals"].get("carbsG"), c["totals"].get("fatG"))
        print(c["name"], {k: fmt(v) for k, v in m.items()})


if __name__ == "__main__":
    import sys
    if "--write" in sys.argv:
        os.makedirs(RES_DIR, exist_ok=True)
        for fname, content in dump_fixtures().items():
            path = os.path.join(RES_DIR, fname)
            with open(path, "w", encoding="utf-8") as f:
                f.write(content)
            print(f"wrote {path}")
    else:
        main()
