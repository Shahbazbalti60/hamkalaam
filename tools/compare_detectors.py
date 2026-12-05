r"""CP5: native detector vs WebView detector, from Live Accuracy Test clips.

READ-ONLY: it reads the server's live-test clips file and (optionally) saved
`flutter run` console logs. It writes nothing anywhere.

Which clip came from which detector:
  * --log FILE ...  : console logs of the app runs. Each saved clip prints
                      "[live-test] clip <id> path=native|webview ..." (debug builds).
  * --blocks ...    : the clips are split into blocks wherever there is a gap of
                      --gap-min minutes or more; you name the blocks in order.
  Both may be given: the log wins, and any disagreement is reported.
  More rounds later: just run again with the longer --blocks list / more logs.

Run from the hamkalaam folder (plain Python 3, no extra packages):
  python tools/compare_detectors.py --since "2026-12-05 10:00" --show
  python tools/compare_detectors.py --since "2026-12-05 10:00" --blocks web,native --log pre_web.txt pre_native.txt
  python tools/compare_detectors.py --since "2026-12-05 10:00" --blocks web,native,native,web --words
"""
import argparse
import json
import math
import os
import pathlib
import re
import statistics
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_CLIPS = ROOT.parent / "hamkalaam_backend" / "uploads" / "live_test" / "clips.jsonl"
LOG_LINE = re.compile(r"\[live-test\] clip (\w+) path=(native|webview)")
NAMES = {"web": "webview", "webview": "webview", "native": "native"}


def read_text(path):
    """Console logs saved by PowerShell 5 Tee-Object are UTF-16; others UTF-8."""
    raw = pathlib.Path(path).read_bytes()
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return raw.decode("utf-16")
    return raw.decode("utf-8", errors="replace")


def parse_utc(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def parse_local(s):
    """'2026-12-05 10:00' in this PC's local time -> aware UTC datetime."""
    return datetime.fromisoformat(s).astimezone().astimezone(timezone.utc)


def local(dt):
    return dt.astimezone().strftime("%Y-%m-%d %H:%M:%S")


def load_clips(path, since, until):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if "_note" in r or "t" not in r:
                continue
            r["_t"] = parse_utc(r["t"])
            if since and r["_t"] < since:
                continue
            if until and r["_t"] >= until:
                continue
            rows.append(r)
    rows.sort(key=lambda r: r["_t"])
    return rows


def split_blocks(rows, gap_min):
    blocks = []
    for r in rows:
        if blocks and (r["_t"] - blocks[-1][-1]["_t"]).total_seconds() < gap_min * 60:
            blocks[-1].append(r)
        else:
            blocks.append([r])
    return blocks


def pct(a, n):
    return f"{100.0 * a / n:5.1f}%" if n else "   - "


def wrist_xs(frames):
    """x of every wrist that is present (hand slot 0 at index 0, slot 1 at index 63)."""
    out = []
    for fr in frames:
        for h in (0, 1):
            part = fr[h * 63:(h + 1) * 63]
            if any(abs(v) > 0 for v in part):
                out.append(part[0])
    return out


def binom_two_sided(b, c):
    n = b + c
    if n == 0:
        return 1.0
    k = min(b, c)
    tail = sum(math.comb(n, i) for i in range(k + 1)) / 2 ** n
    return min(1.0, 2 * tail)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--clips", default=os.environ.get("LIVE_TEST_CLIPS", str(DEFAULT_CLIPS)),
                    help="the server's clips.jsonl (read only)")
    ap.add_argument("--since", help='first clip time, local, e.g. "2026-12-05 10:00" (older clips are ignored)')
    ap.add_argument("--until", help="ignore clips from this local time on")
    ap.add_argument("--gap-min", type=float, default=3.0, help="a pause this long starts a new block (default 3)")
    ap.add_argument("--blocks", help="block names in order, e.g. web,native,native,web")
    ap.add_argument("--log", nargs="*", default=[], help="saved flutter run console logs")
    ap.add_argument("--show", action="store_true", help="only list the blocks found")
    ap.add_argument("--words", action="store_true", help="also print accuracy per word")
    ap.add_argument("--model", help="use only this model_version (default: the most common one)")
    a = ap.parse_args()

    if not a.since:
        print("WARNING: no --since given: ALL clips in the file are used (also older tests).\n")
    since = parse_local(a.since) if a.since else None
    until = parse_local(a.until) if a.until else None
    rows = load_clips(a.clips, since, until)
    if not rows:
        sys.exit("no clips found in that time range")

    blocks = split_blocks(rows, a.gap_min)
    log_path = {}
    for p in a.log:
        for m in LOG_LINE.finditer(read_text(p)):
            log_path[m.group(1)] = m.group(2)

    names = [n.strip().lower() for n in a.blocks.split(",")] if a.blocks else []
    bad = [n for n in names if n not in NAMES]
    if bad:
        sys.exit(f"unknown block name(s) {bad}: use web or native")

    print(f"Clips file: {a.clips}")
    print(f"{len(rows)} clips, {len(blocks)} block(s) (a new block after a {a.gap_min:g} min pause):")
    for i, b in enumerate(blocks):
        from_log = Counter(log_path.get(r["id"], "?") for r in b)
        name = NAMES[names[i]] if i < len(names) else "?"
        print(f"  block {i + 1}: {local(b[0]['_t'])} - {local(b[-1]['_t'])[11:]}  {len(b):3d} clips, "
              f"{len(set(r['true_word'] for r in b)):2d} words   named: {name:8s} log says: {dict(from_log)}")
    if a.show:
        return
    if names and len(names) != len(blocks):
        sys.exit(f"\n--blocks names {len(names)} block(s) but {len(blocks)} were found: "
                 "check the list above (or change --gap-min / --since)")

    # final detector of every clip
    mismatch = 0
    for i, b in enumerate(blocks):
        for r in b:
            by_block = NAMES[names[i]] if names else None
            by_log = log_path.get(r["id"])
            if by_log and by_block and by_log != by_block:
                mismatch += 1
            r["_path"] = by_log or by_block
    unknown = [r for r in rows if not r["_path"]]
    if unknown:
        sys.exit(f"\n{len(unknown)} clip(s) have no detector: give --blocks, or --log files that cover them")
    if mismatch:
        print(f"\nWARNING: {mismatch} clip(s): the log and the block name disagree (the log is used).")

    versions = Counter(r.get("model_version") for r in rows)
    model = a.model or versions.most_common(1)[0][0]
    if len(versions) > 1:
        print(f"\nWARNING: more than one model version {dict(versions)}; only {model} is used.")
    rows = [r for r in rows if r.get("model_version") == model]
    cams = Counter((r["_path"], r.get("camera")) for r in rows)
    print(f"\nModel: {model}   camera per detector: {dict(cams)}")
    if any(c != "front" for _, c in cams):
        print("WARNING: not all clips are front camera; the pairs below mix cameras.")

    by_path = {p: [r for r in rows if r["_path"] == p] for p in ("webview", "native")}

    # ---- 1. per detector -------------------------------------------------
    print("\n== Per detector ==")
    print(f"{'':9s} {'clips':>5s} {'words':>5s} {'correct':>8s} {'top-3':>7s} {'sure-ok':>8s} "
          f"{'mirrored':>9s} {'fps':>5s} {'sign ms':>8s} {'hand fr':>8s}")
    for p, rs in by_path.items():
        n = len(rs)
        if not n:
            print(f"{p:9s} {0:5d}")
            continue
        sure = [r for r in rs if (r.get("confidence") or 0) >= (r.get("threshold") or 0)]
        fps = [1000.0 * r["raw_count"] / r["duration_ms"] for r in rs if r.get("raw_count") and r.get("duration_ms")]
        dur = [r["duration_ms"] for r in rs if r.get("duration_ms")]
        hf = [r["hand_frames"] for r in rs if r.get("hand_frames") is not None]
        print(f"{p:9s} {n:5d} {len(set(r['true_word'] for r in rs)):5d} "
              f"{pct(sum(r['correct'] for r in rs), n):>8s} {pct(sum(r['in_top3'] for r in rs), n):>7s} "
              f"{pct(sum(r['correct'] for r in sure), len(sure)):>8s} "
              f"{pct(sum(1 for r in rs if r.get('mirrored')), n):>9s} "
              f"{statistics.median(fps) if fps else 0:5.1f} {statistics.median(dur) if dur else 0:8.0f} "
              f"{statistics.median(hf) if hf else 0:8.0f}")
    print("  (sure-ok = accuracy of guesses at or above the confidence threshold; "
          "fps, sign ms, hand fr = medians)")

    # ---- 2. mirror check ---------------------------------------------------
    print("\n== Mirror check (average wrist x per word) ==")
    mean_x = {}
    for p, rs in by_path.items():
        per = defaultdict(list)
        for r in rs:
            per[r["true_word"]].extend(wrist_xs(r.get("frames") or []))
        mean_x[p] = {w: sum(v) / len(v) for w, v in per.items() if v}
    common = sorted(set(mean_x["webview"]) & set(mean_x["native"]))
    if common:
        # Around the middle of the picture: same orientation -> both on the same
        # side (r near +1); mirrored -> opposite sides (r near -1).
        dw = [mean_x["webview"][w] - 0.5 for w in common]
        dn = [mean_x["native"][w] - 0.5 for w in common]
        same = sum(abs(n - w) for n, w in zip(dn, dw)) / len(common)
        flip = sum(abs(n + w) for n, w in zip(dn, dw)) / len(common)
        den = math.sqrt(sum(x * x for x in dw) * sum(x * x for x in dn))
        r = sum(n * w for n, w in zip(dn, dw)) / den if den else 0.0
        spread = sum(abs(x) for x in dw) / len(common)
        if len(common) < 8:
            verdict = f"UNCLEAR: only {len(common)} word(s) in both (need 8 or more)"
        elif spread < 0.02:
            verdict = "UNCLEAR: the signs are too close to the middle of the picture to tell"
        elif r > 0.5:
            verdict = "same orientation"
        elif r < -0.5:
            verdict = "MIRRORED: native x looks like 1 - WebView x"
        else:
            verdict = "UNCLEAR: no clear pattern"
        print(f"  {len(common)} words in both, average distance from the middle {spread:.3f}")
        print(f"  |native - web| = {same:.3f}   |native - (1 - web)| = {flip:.3f}   "
              f"r = {r:+.2f}  (+1 same side, -1 mirrored)")
        print(f"  -> {verdict}")
    else:
        print("  no word was signed with both detectors yet")

    # ---- 3. paired accuracy ------------------------------------------------
    print("\n== Paired accuracy (same word, same round) ==")
    rounds = {}
    for p, rs in by_path.items():
        per = defaultdict(list)
        for r in rs:  # rs is in time order
            per[r["true_word"]].append(r)
        rounds[p] = per
    both_ok = b = c = both_bad = 0
    for w in set(rounds["webview"]) & set(rounds["native"]):
        for rw, rn in zip(rounds["webview"][w], rounds["native"][w]):
            if rw["correct"] and rn["correct"]:
                both_ok += 1
            elif rw["correct"]:
                b += 1
            elif rn["correct"]:
                c += 1
            else:
                both_bad += 1
    pairs = both_ok + b + c + both_bad
    if pairs:
        need = 2 * math.sqrt(b + c)
        print(f"  {pairs} pairs: both right {both_ok}, both wrong {both_bad}")
        print(f"  b = WebView right, native wrong: {b}")
        print(f"  c = native right, WebView wrong: {c}")
        print(f"  WebView {pct(both_ok + b, pairs).strip()}  vs  native {pct(both_ok + c, pairs).strip()} "
              f"on these pairs")
        print(f"  rule |b - c| >= 2 x sqrt(b + c): |{b} - {c}| = {abs(b - c)}  vs  {need:.1f}   "
              f"(exact two-sided p = {binom_two_sided(b, c):.3f})")
        if b + c == 0:
            print("  -> no disagreement at all")
        elif abs(b - c) >= need:
            better = "WebView" if b > c else "native"
            print(f"  -> REAL difference: {better} is better")
        else:
            print("  -> no difference shown (it may still exist, but this test cannot see it)")
    else:
        print("  no pairs yet (each word needs clips from both detectors)")

    if a.words:
        print("\n== Per word (correct / clips) ==")
        for w in sorted(set(rounds["webview"]) | set(rounds["native"])):
            cells = []
            for p in ("webview", "native"):
                rs = rounds[p].get(w, [])
                cells.append(f"{sum(r['correct'] for r in rs)}/{len(rs)}")
            guesses = Counter(r["guess"] for p in rounds for r in rounds[p].get(w, []) if not r["correct"])
            wrong = ", ".join(f"{g} x{n}" for g, n in guesses.most_common(3))
            print(f"  {w:16s} web {cells[0]:>5s}   native {cells[1]:>5s}   {wrong}")


if __name__ == "__main__":
    main()
