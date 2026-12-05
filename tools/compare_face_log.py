r"""CP5: face labels of the native detector vs the WebView detector.

READ-ONLY: it reads saved `flutter run` console logs. Debug builds print one
line per face request in the Recognition screen:
    [face] path=native t=1733390000000 label=Question conf=0.620

Each log file is one run. Inside a run, a pause of --gap-s seconds or more
(you tapped listen again) starts the next face; the faces are expected in the
--order given (default neutral, happy, question, anger, then again).

Run from the hamkalaam folder (plain Python 3):
  python tools/compare_face_log.py face_web1.txt face_native1.txt face_native2.txt face_web2.txt
  python tools/compare_face_log.py --order neutral,happy,question,anger --gap-s 2.5 face_*.txt
"""
import argparse
import pathlib
import re
import sys
from collections import Counter, defaultdict

LINE = re.compile(r"\[face\] path=(native|webview) t=(\d+) label=(\w+) conf=([0-9.]+)")
EXPECT = {"neutral": "Neutral", "happy": "Happy", "sad": "Sad", "question": "Question", "anger": "Anger"}


def read_text(path):
    """PowerShell 5 Tee-Object writes UTF-16; others UTF-8."""
    raw = pathlib.Path(path).read_bytes()
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return raw.decode("utf-16")
    return raw.decode("utf-8", errors="replace")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("logs", nargs="+", help="saved flutter run console logs, one per run")
    ap.add_argument("--order", default="neutral,happy,question,anger")
    ap.add_argument("--gap-s", type=float, default=2.5, help="a pause this long = the next face (default 2.5)")
    a = ap.parse_args()
    order = [o.strip().lower() for o in a.order.split(",")]
    if any(o not in EXPECT for o in order):
        sys.exit(f"--order: use {', '.join(EXPECT)}")

    # (path, face) -> list of labels, and per run for the "both rounds" check
    labels = defaultdict(list)
    per_run = defaultdict(dict)
    for f in a.logs:
        rows = [(m.group(1), int(m.group(2)), m.group(3), float(m.group(4)))
                for m in LINE.finditer(read_text(f))]
        if not rows:
            print(f"{f}: no [face] lines (debug build? Recognition screen listening?)")
            continue
        rows.sort(key=lambda r: r[1])
        paths = Counter(r[0] for r in rows)
        segs = []
        for r in rows:
            if segs and (r[1] - segs[-1][-1][1]) / 1000.0 < a.gap_s:
                segs[-1].append(r)
            else:
                segs.append([r])
        print(f"\n{f}: {len(rows)} labels, detector {dict(paths)}, {len(segs)} face block(s)")
        if len(paths) > 1:
            print("  WARNING: both detectors in one file - a fallback happened?")
        for i, s in enumerate(segs):
            face = order[i % len(order)]
            path = Counter(r[0] for r in s).most_common(1)[0][0]
            got = Counter(r[2] for r in s)
            share = got[EXPECT[face]] / len(s)
            secs = (s[-1][1] - s[0][1]) / 1000.0
            print(f"  block {i + 1}: expected {face:9s} {len(s):3d} labels in {secs:4.1f} s   "
                  f"{EXPECT[face]} {100 * share:5.1f}%   all: {dict(got.most_common())}")
            labels[(path, face)].extend(r[2] for r in s)
            per_run[(path, face)][f"{f}#{i + 1}"] = share
        if len(segs) % len(order):
            print(f"  NOTE: {len(segs)} blocks is not a multiple of {len(order)} faces - check the split")

    print("\n== Share of the expected label, per detector ==")
    print(f"  {'face':9s} {'webview':>14s} {'native':>14s} {'diff':>7s}")
    for face in order:
        cells, shares = [], {}
        for p in ("webview", "native"):
            ls = labels.get((p, face), [])
            if ls:
                shares[p] = sum(1 for x in ls if x == EXPECT[face]) / len(ls)
                cells.append(f"{100 * shares[p]:5.1f}% ({len(ls):3d})")
            else:
                cells.append(f"{'-':>14s}")
        diff = ""
        flag = ""
        if len(shares) == 2:
            d = 100 * (shares["native"] - shares["webview"])
            diff = f"{d:+6.1f}"
            runs_w = list(per_run[("webview", face)].values())
            runs_n = list(per_run[("native", face)].values())
            # meaningful only if > 20 points AND every native run is on the same side of every web run
            if abs(d) > 20 and runs_w and runs_n and (
                    min(runs_n) > max(runs_w) if d > 0 else max(runs_n) < min(runs_w)):
                flag = "  <- REAL difference"
        print(f"  {face:9s} {cells[0]:>14s} {cells[1]:>14s} {diff:>7s}{flag}")
    print("\n  A difference counts only if it is over 20 points AND holds in every round;"
          " otherwise it is noise.")


if __name__ == "__main__":
    main()
