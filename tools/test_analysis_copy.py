r"""Checks that the analysis copy in web/mediapipe_bridge.js matches the live code.

Run from the hamkalaam folder (needs Google Chrome and internet, because the
bridge imports MediaPipe from the CDN):
    python tools/test_analysis_copy.py
    python tools/test_analysis_copy.py OLD_BRIDGE.js   (also: live code of OLD == live code now)

What it checks (nothing in the project is changed):
  1. the analysis packing code is the live packing code (same text, variable names aside)
  2. segmenter: thousands of made-up frame streams go through the LIVE segmenter
     (processFrame/popSegment) and through the analysis copy; the signs must be identical
  3. resample: live resample() and the copy give identical picks
  4. with OLD_BRIDGE.js: the live segmenter/resample of the old file and of the
     current file give identical output (the live code did not change)
"""
import http.server
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
BRIDGE = ROOT / "web" / "mediapipe_bridge.js"
CHROME = r"C:\Program Files\Google\Chrome\Application\chrome.exe"
PORT = 8771

PAGE = r"""<!doctype html><html><head><meta charset="utf-8"></head><body><script type="module">
const out = { checks: [], errors: [] };
window.onerror = (m) => out.errors.push(String(m));
function lcg(seed) { let s = seed >>> 0; return () => ((s = (s * 1664525 + 1013904223) >>> 0) / 4294967296); }
function makeStream(seed) {
  const r = lcg(seed);
  const frames = [];
  let t = 1000 + r() * 500;
  const n = 30 + Math.floor(r() * 400);
  let hand = r() < 0.3;
  let left = 1 + Math.floor(r() * 40);
  for (let i = 0; i < n; i++) {
    if (--left <= 0) { hand = !hand; left = 1 + Math.floor(r() * (hand ? 120 : 40)); }
    const flat = [];
    for (let k = 0; k < 126; k++) flat.push(hand && (k < 63 || r() < 0.5) ? r() : 0);
    frames.push({ t: t, flat: flat, hand: hand });
    t += r() < 0.05 ? 200 + r() * 900 : 15 + r() * 250;   // irregular frame times
  }
  return frames;
}
function liveSegments(mp, frames) {
  mp.stopContinuous();                       // fresh live segmenter state
  const segs = [];
  for (const f of frames) {
    mp._processFrameForTest(f.t, f.flat, f.hand);
    let s = mp.popSegment();
    while (s) { segs.push(JSON.parse(s)); s = mp.popSegment(); }
  }
  mp.stopContinuous();
  return segs;
}
const core = (s) => JSON.stringify({ frames: s.frames, handFrames: s.handFrames, rawCount: s.rawCount, durationMs: s.durationMs });
try {
  const params = new URLSearchParams(location.search);
  await import("./bridge_now.js");
  const now = window.hamkalaamMediaPipe;
  let old = null;
  if (params.get("old")) { window.hamkalaamMediaPipe = undefined; await import("./bridge_old.js"); old = window.hamkalaamMediaPipe; window.hamkalaamMediaPipe = now; }

  const STREAMS = 3000;
  let segTotal = 0, same = 0, flushExtra = 0, liveVsOld = 0, oldSegs = 0, cutMax = 0;
  for (let seed = 1; seed <= STREAMS; seed++) {
    const frames = makeStream(seed);
    const live = liveSegments(now, frames);
    const an = now._anSegmentForTest(frames).segments;
    // the copy also finishes a sign still open at the end (flush); the live code
    // keeps it open until more frames come, so the copy may have ONE extra at the end
    let ok = an.length === live.length || an.length === live.length + 1;
    for (let i = 0; i < live.length && ok; i++) ok = core(live[i]) === core(an[i]);
    if (an.length === live.length + 1) flushExtra++;
    segTotal += live.length;
    cutMax += an.filter((s) => s.cutAtLimit).length;
    if (ok) same++;
    if (old) {
      const o = liveSegments(old, frames);
      oldSegs += o.length;
      if (JSON.stringify(o) === JSON.stringify(live)) liveVsOld++;
    }
  }
  out.checks.push({ name: "segmenter: analysis copy == live", streams: STREAMS, same: same, liveSigns: segTotal, extraSignAtEndFromFlush: flushExtra, cutAt35s: cutMax, pass: same === STREAMS && segTotal > 1000 && cutMax > 50 });
  if (old) out.checks.push({ name: "live segmenter: before == after", streams: STREAMS, same: liveVsOld, signs: oldSegs, pass: liveVsOld === STREAMS });

  let rs = 0, rsOld = 0; const RS = 2000;
  for (let seed = 1; seed <= RS; seed++) {
    const r = lcg(seed * 7919);
    const buf = []; let t = r() * 100; const n = 1 + Math.floor(r() * 300);
    for (let i = 0; i < n; i++) { buf.push({ t: t, id: i }); t += r() * 200; }
    const target = [1, 5, 60, 90][seed % 4];
    const a = now._resampleForTest(buf, target).map((f) => f.id).join(",");
    if (a === now._anResampleForTest(buf, target).map((f) => f.id).join(",")) rs++;
    if (old && a === old._resampleForTest(buf, target).map((f) => f.id).join(",")) rsOld++;
  }
  out.checks.push({ name: "resample: analysis copy == live", cases: RS, same: rs, pass: rs === RS });
  if (old) out.checks.push({ name: "live resample: before == after", cases: RS, same: rsOld, pass: rsOld === RS });
} catch (e) { out.errors.push(String((e && e.stack) || e)); }
out.done = true;
await fetch("/result", { method: "POST", body: JSON.stringify(out) });
</script></body></html>
"""


def packing_text_check(src):
    """The live packing loop and the copy must be the same code (names aside)."""
    live = re.search(r"const kx = \(aspectRef > 0.*?\n(\s+for \(let h = 0; h < 2; h\+\+\) \{.*?\n\s+\}\n\s+\}\n)", src, re.S)
    copy = re.search(r"function anPack\(result, vw, vh, ref\) \{.*?const kx = \(ref > 0.*?\n(\s+for \(let h = 0; h < 2; h\+\+\) \{.*?\n\s+\}\n\s+\}\n)", src, re.S)
    if not live or not copy:
        return False, "could not find both packing blocks"
    norm = lambda s: re.sub(r"\s+", " ", s).strip()
    live_t = norm(live.group(1))
    copy_t = norm(copy.group(1))
    kx_live = re.search(r"const kx = \(aspectRef > 0 && vw > 0 && vh > 0\) \? \(vw / vh\) / aspectRef : 1;", src)
    kx_copy = re.search(r"const kx = \(ref > 0 && vw > 0 && vh > 0\) \? \(vw / vh\) / ref : 1;", src)
    ok = live_t == copy_t and bool(kx_live) and bool(kx_copy)
    return ok, f"{len(live_t)} characters compared"


def seg_numbers_check(src):
    live = re.search(r"const SEG = \{(.*?)\};", src, re.S).group(1)
    copy = re.search(r"const AN_SEG = \{(.*?)\};", src, re.S).group(1)
    nums = lambda s: dict(re.findall(r"(\w+):\s*(\d+)", s))
    return nums(live) == nums(copy), f"live {nums(live)}"


def main():
    src = BRIDGE.read_text(encoding="utf-8")
    results = []
    ok, info = packing_text_check(src)
    results.append(("packing: analysis copy == live (code text)", ok, info))
    ok, info = seg_numbers_check(src)
    results.append(("segmenter numbers: AN_SEG == SEG", ok, info))

    work = pathlib.Path(tempfile.mkdtemp(prefix="hk_analysis_copy_"))
    try:
        (work / "page.html").write_text(PAGE, encoding="utf-8")
        shutil.copy(BRIDGE, work / "bridge_now.js")
        old = len(sys.argv) > 1
        if old:
            shutil.copy(sys.argv[1], work / "bridge_old.js")
        res_file = work / "result.json"

        class H(http.server.SimpleHTTPRequestHandler):
            def translate_path(self, path):
                return str(work / path.split("?")[0].lstrip("/"))

            def do_POST(self):
                res_file.write_bytes(self.rfile.read(int(self.headers["Content-Length"])))
                self.send_response(200)
                self.end_headers()

            def log_message(self, *a):
                pass

        H.extensions_map[".js"] = "text/javascript"
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        prof = tempfile.mkdtemp(prefix="hk_chrome_")
        chrome = subprocess.Popen([CHROME, "--headless=new", f"--user-data-dir={prof}", "--no-first-run",
                                   f"http://127.0.0.1:{PORT}/page.html" + ("?old=1" if old else "")],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        t0 = time.time()
        while not res_file.exists() and time.time() - t0 < 300:
            time.sleep(0.5)
        time.sleep(0.3)
        chrome.kill()
        srv.shutdown()
        shutil.rmtree(prof, ignore_errors=True)
        if not res_file.exists():
            sys.exit("no result from Chrome (internet needed for the MediaPipe import)")
        out = json.loads(res_file.read_text(encoding="utf-8"))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    for e in out.get("errors", []):
        results.append(("page error", False, e))
    for c in out.get("checks", []):
        info = {k: v for k, v in c.items() if k not in ("name", "pass")}
        results.append((c["name"], c["pass"], json.dumps(info)))
    for name, ok, info in results:
        print(f"{'PASS' if ok else 'FAIL'}  {name}  {info}")
    passed = sum(1 for _, ok, _ in results if ok)
    print(f"\n{passed} of {len(results)} checks passed")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
