r"""Makes the fixture for the native SegmenterTest from the REAL page JavaScript.

Run from the hamkalaam folder (needs Google Chrome; no internet needed):
    python tools/gen_segmenter_fixture.py

What it does (nothing else in the project is changed):
  1. cuts the segmenter, window, resample, round5 and packing code out of
     lib/services/webview_page.dart (the page the phone runs) and checks that
     the same text is in web/mediapipe_bridge.js;
  2. runs that code unchanged in headless Chrome on made-up frame streams;
  3. writes what it returned to
     android/app/src/test/resources/segmenter_fixture.json

The Kotlin test makes the same streams (same random generator) and must get
the same signs, frames, status and packing. Frame contents are a simple
function of the frame number, so the fixture stores frame NUMBERS, not 126
numbers per frame.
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
PAGE_DART = ROOT / "lib" / "services" / "webview_page.dart"
BRIDGE = ROOT / "web" / "mediapipe_bridge.js"
OUT = ROOT / "android" / "app" / "src" / "test" / "resources" / "segmenter_fixture.json"
CHROME = r"C:\Program Files\Google\Chrome\Application\chrome.exe"
PORT = 8772

# (name, start text, end text: the end text itself is not included)
BLOCKS = [
    ("WINDOW_FRAMES", "  const WINDOW_FRAMES = ", "\n"),
    ("MAX_BUFFER", "  const MAX_BUFFER = ", "\n"),
    ("round5", "  function round5(v) {", "\n  }\n"),
    ("live segmenter", "  const SEG = {", "  function detectLoop() {"),
    ("window + resample", "  function startWindow() {", "  // ---- light meter"),
    ("analysis copy", "  const AN_SEG = {", "  function anWait("),
]

TEST_JS = r"""
function lcg(seed) { let s = seed >>> 0; return () => ((s = (s * 1664525 + 1013904223) >>> 0) / 4294967296); }
// Same shape as tools/test_analysis_copy.py, but frames carry their number i.
function makeStream(seed, nOverride) {
  const r = lcg(seed);
  const frames = [];
  let t = 1000 + r() * 500;
  const nr = 30 + Math.floor(r() * 400);
  const n = nOverride === undefined ? nr : nOverride;
  let hand = r() < 0.3;
  let left = 1 + Math.floor(r() * 40);
  for (let i = 0; i < n; i++) {
    if (--left <= 0) { hand = !hand; left = 1 + Math.floor(r() * (hand ? 120 : 40)); }
    frames.push({ t: t, i: i, hand: hand });
    t += r() < 0.05 ? 200 + r() * 900 : 15 + r() * 250;
  }
  return frames;
}
// Frame contents: a fixed function of the frame number (Kotlin does the same).
function flatOf(i) {
  const a = [];
  for (let k = 0; k < 126; k++) {
    let v = ((i * 126 + k) * 0.6180339887) % 1;
    if (k % 3 === 2) v -= 0.5;
    a.push(v);
  }
  return a;
}
function withFlat(frames) { return frames.map((f) => ({ t: f.t, flat: flatOf(f.i), hand: f.hand, i: f.i })); }
// Output frame (rounded 126 numbers) -> frame number. Every frame is checked in full.
function mapper(frames) {
  const m = new Map();
  for (const f of frames) {
    const r = f.flat.map(round5);
    const k = r.slice(0, 6).join(",");
    if (m.has(k)) throw new Error("two frames with the same key");
    m.set(k, { i: f.i, full: r.join(",") });
  }
  return (fr) => {
    const e = m.get(fr.slice(0, 6).join(","));
    if (!e || e.full !== fr.join(",")) throw new Error("output frame is not an input frame");
    return e.i;
  };
}

const fx = {
  source: "lib/services/webview_page.dart",
  numbers: { SEG: SEG, AN_SEG: AN_SEG, WINDOW_FRAMES: WINDOW_FRAMES, MAX_BUFFER: MAX_BUFFER },
  streams: [], resample: [], windows: [], packing: [], round5: [],
};

// 1. live segmenter (processFrame + popSegment + status) and the analysis copy
const STREAMS = 300;
for (let seed = 1; seed <= STREAMS; seed++) {
  const frames = withFlat(makeStream(seed));
  const idx = mapper(frames);
  resetSegmenter(frames[0].t);
  const live = [];
  let states = "";
  const ms = [];
  for (const f of frames) {
    processFrame(f.t, f.flat, f.hand);
    const st = JSON.parse(getSegmentStatus());   // as the pump: status first, then pop
    let s = popSegment();
    let popped = 0;
    while (s) {
      const o = JSON.parse(s);
      live.push({ at: f.i, idx: o.frames.map(idx), handFrames: o.handFrames, rawCount: o.rawCount, durationMs: o.durationMs });
      popped++;
      s = popSegment();
    }
    if (st.queued !== popped) throw new Error("queued != popped");
    states += st.state === "signing" ? "s" : "i";
    ms.push(st.msSinceHand);
  }
  const discarded = JSON.parse(getSegmentStatus()).discarded;
  const an = anSegment(frames);
  fx.streams.push({
    seed: seed, n: frames.length, lastT: frames[frames.length - 1].t,
    live: live, states: states, msSinceHand: ms, discarded: discarded,
    an: an.segments.map((g) => ({
      idx: g.frames.map(idx), handFrames: g.handFrames, rawCount: g.rawCount, durationMs: g.durationMs,
      rawHandFrames: g.rawHandFrames, startT: g.startT, endT: g.endT, cutAtLimit: g.cutAtLimit,
    })),
    anDiscarded: an.discarded,
  });
}
resetSegmenter(0);

// 2. resample (live) == anResample, picks as ids
for (let seed = 1; seed <= 400; seed++) {
  const r = lcg(seed * 7919);
  const buf = []; let t = r() * 100; const n = 1 + Math.floor(r() * 300);
  for (let i = 0; i < n; i++) { buf.push({ t: t, id: i }); t += r() * 200; }
  const target = [1, 5, 60, 90][seed % 4];
  const ids = resample(buf, target).map((f) => f.id);
  if (ids.join(",") !== anResample(buf, target).map((f) => f.id).join(",")) throw new Error("anResample != resample");
  fx.resample.push({ seed: seed, n: n, target: target, ids: ids });
}

// 3. window recording: stopWindow() on buffers of given lengths
for (const L of [0, 1, 4, 5, 6, 30, 59, 60, 61, 150, 429]) {
  const seed = 1000 + L;
  const frames = withFlat(makeStream(seed, L));
  windowBuffer = frames.map((f) => ({ t: f.t, flat: f.flat, hand: f.hand }));
  recording = true;
  const o = JSON.parse(stopWindow());
  const idx = frames.length ? mapper(frames) : null;
  fx.windows.push({ seed: seed, n: L, idx: o.frames.map((fr) => idx(fr)), handFrames: o.handFrames, rawCount: o.rawCount, durationMs: o.durationMs });
}

// 4. packing (anPack; tools/test_analysis_copy.py checks it is the live code)
const SHAPES = [[720, 1280, 1.5], [1280, 720, 1.5], [480, 640, 1.5], [1080, 1080, 1.5], [720, 1280, 0], [0, 0, 1.5], [1280, 960, 1.5]];
let c = 0;
for (const [vw, vh, ref] of SHAPES) {
  for (const count of [0, 1, 2, 3]) {
    const r = lcg(5000 + c++);
    const hands = [];
    for (let h = 0; h < count; h++) {
      const pts = [];
      for (let p = 0; p < 21; p++) pts.push({ x: Math.fround(r() * 1.2 - 0.1), y: Math.fround(r()), z: Math.fround(r() * 0.2 - 0.1) });
      hands.push(pts);
    }
    fx.packing.push({
      vw: vw, vh: vh, ref: ref,
      hands: hands.map((pts) => pts.flatMap((p) => [p.x, p.y, p.z])),
      out: anPack({ landmarks: hands }, vw, vh, ref),
    });
  }
}

// 5. round5 edge values
for (const v of [0, 0.5, 0.123455, -0.123455, 0.000005, -0.000005, 0.0000049, 1e-7, -1e-7, 0.999995, 1.000005, 2.675, -2.675, 0.1 + 0.2, 123.456785, 0.30000000000000004]) {
  fx.round5.push([v, round5(v), anRound5(v)]);
}
return fx;
"""

PAGE = r"""<!doctype html><html><head><meta charset="utf-8"></head><body><script>
(async function () {
  let body;
  try {
    let windowBuffer = [];
    let recording = false;
    const fx = (function () {
/*CODE*/
/*TEST*/
    })();
    body = JSON.stringify({ ok: true, fixture: fx });
  } catch (e) {
    body = JSON.stringify({ ok: false, error: String((e && e.stack) || e) });
  }
  await fetch("/result", { method: "POST", body: body });
})();
</script></body></html>
"""


def cut(src, start, end):
    i = src.find(start)
    if i < 0:
        sys.exit(f"not found: {start!r}")
    j = src.find(end, i + len(start))
    if j < 0:
        sys.exit(f"end not found after: {start!r}")
    if end.strip().startswith("}"):  # keep the closing brace of a function
        j += len(end)
    return src[i:j]


def main():
    page = PAGE_DART.read_text(encoding="utf-8")
    bridge = BRIDGE.read_text(encoding="utf-8")
    code = []
    for name, start, end in BLOCKS:
        text = cut(page, start, end)
        if text not in bridge:
            sys.exit(f"block '{name}' differs between webview_page.dart and mediapipe_bridge.js")
        code.append(text)
    html = PAGE.replace("/*CODE*/", "\n".join(code)).replace("/*TEST*/", TEST_JS)

    work = pathlib.Path(tempfile.mkdtemp(prefix="hk_segfx_"))
    res_file = work / "result.json"
    try:
        (work / "page.html").write_text(html, encoding="utf-8")

        class H(http.server.SimpleHTTPRequestHandler):
            def translate_path(self, path):
                return str(work / path.split("?")[0].lstrip("/"))

            def do_POST(self):
                res_file.write_bytes(self.rfile.read(int(self.headers["Content-Length"])))
                self.send_response(200)
                self.end_headers()

            def log_message(self, *a):
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        prof = tempfile.mkdtemp(prefix="hk_chrome_")
        chrome = subprocess.Popen([CHROME, "--headless=new", f"--user-data-dir={prof}", "--no-first-run",
                                   f"http://127.0.0.1:{PORT}/page.html"],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        t0 = time.time()
        while not res_file.exists() and time.time() - t0 < 180:
            time.sleep(0.5)
        time.sleep(0.5)
        chrome.kill()
        srv.shutdown()
        shutil.rmtree(prof, ignore_errors=True)
        if not res_file.exists():
            sys.exit("no result from Chrome")
        res = json.loads(res_file.read_text(encoding="utf-8"))
    finally:
        shutil.rmtree(work, ignore_errors=True)

    if not res.get("ok"):
        sys.exit("page error: " + res.get("error", "?"))
    fx = res["fixture"]
    OUT.parent.mkdir(parents=True, exist_ok=True)
    # Python re-prints the numbers in their shortest exact form: same values.
    OUT.write_text(json.dumps(fx, separators=(",", ":")), encoding="utf-8")
    live = sum(len(s["live"]) for s in fx["streams"])
    an = sum(len(s["an"]) for s in fx["streams"])
    cutmax = sum(1 for s in fx["streams"] for g in s["an"] if g["cutAtLimit"])
    print(f"streams {len(fx['streams'])}, live signs {live}, analysis signs {an} ({cutmax} cut at 3.5 s), "
          f"resample cases {len(fx['resample'])}, windows {len(fx['windows'])}, packing cases {len(fx['packing'])}")
    print(f"written {OUT.relative_to(ROOT)} ({OUT.stat().st_size // 1024} KB)")


if __name__ == "__main__":
    main()
