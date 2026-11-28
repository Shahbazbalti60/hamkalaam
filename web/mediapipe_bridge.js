// web/mediapipe_bridge.js
//
// Bridges MediaPipe's HandLandmarker (loaded from CDN) into a set of
// plain functions on `window.hamkalaamMediaPipe` that Dart can call via
// dart:js_interop. Runs its own independent hidden camera stream for
// detection, completely separate from the visible Flutter `camera`
// package preview.
//
// startWindow()/stopWindow(): fixed-window recording (60 x 126).
// startContinuous()/popSegment()/getSegmentStatus(): automatic mode.
// A small state machine cuts the live frame stream into one segment per
// signed word (hand appears -> hand gone for END_GAP_MS), resamples each
// segment to 60 frames and queues it for the classifier.

import {
  FilesetResolver,
  HandLandmarker,
  FaceLandmarker,
} from "https://cdn.jsdelivr.net/npm/@mediapipe/tasks-vision@0.10.20/vision_bundle.mjs";

window.hamkalaamMediaPipe = (function () {
  let handLandmarker = null;
  let hiddenVideo = null;
  let ownVideo = false;   // true when we use the page's visible <video id="hk-video">
  let stream = null;
  let running = false;
  let lastVideoTime = -1;

  const WINDOW_FRAMES = 60;      // frames the model expects
  const MAX_BUFFER = 600;        // safety cap (about 20 s at 30 fps)
  let recording = false;
  let windowBuffer = [];         // [{t: ms, flat: [126 numbers], hand: bool}]

  let latestResult = { handDetected: false, handCount: 0, landmarks: [] };

  // ---- picture-shape correction (phone) --------------------------------
  // MediaPipe gives x as a fraction of the picture WIDTH and y as a fraction
  // of the HEIGHT. A tall phone picture therefore stretches the hands sideways
  // compared with the wide pictures the model was trained on. When
  // aspectRef > 0, x (and z, which uses the same scale) is shrunk around the
  // middle of the picture by  (width/height) / aspectRef.  0 = off (web).
  let aspectRef = 0;
  function setAspectRef(v) { aspectRef = Number(v) || 0; }

  // ---- face landmarks for the expression CNN (SRDS FR-20) ------------
  // The same 68 MediaPipe FaceMesh points as app/ai/face_landmarks.py on the
  // server (eyebrows 20, eyes 20, lips 20, nose bridge 8), in this order.
  const FACE_INDICES = [46, 53, 52, 65, 55, 70, 63, 105, 66, 107, 276, 283, 282, 295, 285, 300, 293, 334, 296, 336, 33, 160, 159, 158, 133, 153, 145, 144, 163, 7, 362, 385, 386, 387, 263, 249, 390, 373, 374, 380, 61, 146, 91, 181, 84, 17, 314, 405, 321, 375, 291, 409, 270, 269, 267, 0, 37, 39, 40, 185, 168, 6, 197, 195, 5, 4, 1, 19];
  const FACE_EVERY_MS = 120;           // face is checked about 8 times a second
  let faceLandmarker = null;
  let lastFaceT = -1000;
  let latestFace = { detected: false, points: [], crop: "" };

  // A 64 x 64 grey picture of the face for the server's expression CNN (FER+).
  // Returned as base64 text of 4096 bytes. "" if it cannot be made.
  const FACE_PIC = 64;
  let facePicCanvas = null;
  let facePicCtx = null;
  function faceCrop(face, W, H) {
    try {
      let minX = 1, minY = 1, maxX = 0, maxY = 0;
      for (let i = 0; i < face.length; i++) {
        const p = face[i];
        if (p.x < minX) minX = p.x;
        if (p.x > maxX) maxX = p.x;
        if (p.y < minY) minY = p.y;
        if (p.y > maxY) maxY = p.y;
      }
      const cx = ((minX + maxX) / 2) * W;
      const cy = ((minY + maxY) / 2) * H;
      const side = Math.max((maxX - minX) * W, (maxY - minY) * H) * 1.1;
      if (!(side > 20)) return "";
      if (!facePicCanvas) {
        facePicCanvas = document.createElement("canvas");
        facePicCanvas.width = FACE_PIC;
        facePicCanvas.height = FACE_PIC;
        facePicCtx = facePicCanvas.getContext("2d", { willReadFrequently: true });
      }
      facePicCtx.drawImage(hiddenVideo, cx - side / 2, cy - side / 2, side, side, 0, 0, FACE_PIC, FACE_PIC);
      const d = facePicCtx.getImageData(0, 0, FACE_PIC, FACE_PIC).data;
      const grey = new Uint8Array(FACE_PIC * FACE_PIC);
      for (let i = 0, j = 0; i < d.length; i += 4, j++) {
        grey[j] = Math.round(0.299 * d[i] + 0.587 * d[i + 1] + 0.114 * d[i + 2]);
      }
      let s = "";
      for (let i = 0; i < grey.length; i += 1024) {
        s += String.fromCharCode.apply(null, grey.subarray(i, i + 1024));
      }
      return btoa(s);
    } catch (e) {
      return "";
    }
  }

  async function init() {
    if (handLandmarker) return true; // already initialized
    const log = (stage, m) => { try { if (window.hkLog) window.hkLog(stage, m); } catch (e) {} };
    log("Loading the sign detector...", "loading MediaPipe library");
    const vision = await FilesetResolver.forVisionTasks(
      "https://cdn.jsdelivr.net/npm/@mediapipe/tasks-vision@0.10.20/wasm"
    );
    log("Loading hand model...", "library ready");
    const makeHand = (delegate) =>
      HandLandmarker.createFromOptions(vision, {
        baseOptions: {
          modelAssetPath:
            "https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task",
          delegate: delegate,
        },
        runningMode: "VIDEO",
        numHands: 2,
      });
    let handDelegate = "GPU";
    try {
      handLandmarker = await makeHand("GPU");
    } catch (e) {
      console.warn("GPU delegate failed, using CPU:", e);
      handDelegate = "CPU";
      handLandmarker = await makeHand("CPU");
    }
    log("Loading face model...", "hand model ready (" + handDelegate + ")");

    // The face model is optional: if it cannot be loaded the hand
    // recognition still works and the expression badge says "no face".
    try {
      const makeFace = (delegate) =>
        FaceLandmarker.createFromOptions(vision, {
          baseOptions: {
            modelAssetPath:
              "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task",
            delegate: delegate,
          },
          runningMode: "VIDEO",
          numFaces: 1,
        });
      try {
        faceLandmarker = await makeFace("GPU");
      } catch (e) {
        faceLandmarker = await makeFace("CPU");
      }
    } catch (e) {
      console.warn("Face model could not be loaded:", e);
      faceLandmarker = null;
    }
    log(null, "face model " + (faceLandmarker ? "ready" : "NOT loaded"));
    return true;
  }

  async function startDetection(facing) {
    if (running) return true;
    if (!handLandmarker) {
      await init();
    }

    // Ask for a sharper picture (the browser gives the best the webcam can do).
    stream = await navigator.mediaDevices.getUserMedia({
      video: {
        facingMode: facing || "user",
        width: { ideal: 1280 },
        height: { ideal: 720 },
      },
    });

    const existing = document.getElementById("hk-video");
    ownVideo = !!existing;
    hiddenVideo = existing || document.createElement("video");
    if (!existing) hiddenVideo.style.display = "none";
    hiddenVideo.autoplay = true;
    hiddenVideo.playsInline = true;
    hiddenVideo.muted = true;
    hiddenVideo.srcObject = stream;
    if (!existing) document.body.appendChild(hiddenVideo);
    await hiddenVideo.play();

    running = true;
    lastVideoTime = -1;
    requestAnimationFrame(detectLoop);
    return true;
  }

  function stopDetection() {
    running = false;
    recording = false;
    windowBuffer = [];
    if (stream) {
      stream.getTracks().forEach((t) => t.stop());
      stream = null;
    }
    if (hiddenVideo) {
      if (ownVideo) hiddenVideo.srcObject = null;
      else hiddenVideo.remove();
      hiddenVideo = null;
    }
    latestResult = { handDetected: false, handCount: 0, landmarks: [] };
    latestFace = { detected: false, points: [], crop: "" };
  }

  function round5(v) {
    return Math.round(v * 100000) / 100000;
  }

  // ---- continuous segmenter -----------------------------------------
  const SEG = {
    startHandMs: 120,   // hand must be present this long to start a word
    endGapMs: 700,      // no hand this long = the word is finished
    maxMs: 3500,        // force-cut a very long segment
    minMs: 400,         // ignore shorter segments (hand just passing by)
    minHandFrames: 5,   // ignore segments with fewer hand frames
    preRollMs: 300,     // keep a little time before the first hand frame
    postRollMs: 300,    // ... and after the last one
  };
  let contActive = false;
  let ring = [];            // recent frames (for pre-roll)
  let segState = "idle";    // "idle" | "signing"
  let handRunStart = null;
  let segFrames = [];
  let lastHandT = 0;        // last frame time that had a hand (in segment)
  let lastHandSeenT = 0;    // last frame time that had a hand (anywhere)
  let lastFrameT = 0;
  let segQueue = [];
  let discarded = 0;

  function resetSegmenter(t0) {
    ring = [];
    segState = "idle";
    handRunStart = null;
    segFrames = [];
    segQueue = [];
    discarded = 0;
    lastHandT = t0;
    lastHandSeenT = t0;
    lastFrameT = t0;
  }

  function startContinuous() {
    resetSegmenter(performance.now());
    contActive = true;
  }

  function stopContinuous() {
    contActive = false;
    resetSegmenter(0);
  }

  function finishSegment() {
    const keepUntil = lastHandT + SEG.postRollMs;
    const trimmed = segFrames.filter((f) => f.t <= keepUntil);
    segFrames = [];
    segState = "idle";
    handRunStart = null;
    const handFrames = trimmed.filter((f) => f.hand).length;
    const dur = trimmed.length ? trimmed[trimmed.length - 1].t - trimmed[0].t : 0;
    if (handFrames < SEG.minHandFrames || dur < SEG.minMs) {
      discarded++;
      return;
    }
    const picked = resample(trimmed, WINDOW_FRAMES);
    segQueue.push({
      frames: picked.map((f) => f.flat.map(round5)),
      handFrames: picked.filter((f) => f.hand).length,
      rawCount: trimmed.length,
      durationMs: Math.round(dur),
    });
  }

  function processFrame(t, flat, hasHand) {
    lastFrameT = t;
    const frame = { t: t, flat: flat, hand: hasHand };
    if (hasHand) lastHandSeenT = t;

    if (segState === "idle") {
      ring.push(frame);
      while (ring.length && t - ring[0].t > SEG.preRollMs + SEG.startHandMs + 200) {
        ring.shift();
      }
      if (hasHand) {
        if (handRunStart === null) handRunStart = t;
        if (t - handRunStart >= SEG.startHandMs) {
          segState = "signing";
          segFrames = ring.filter((f) => f.t >= handRunStart - SEG.preRollMs);
          lastHandT = t;
          ring = [];
        }
      } else {
        handRunStart = null;
      }
    } else {
      segFrames.push(frame);
      if (hasHand) lastHandT = t;
      if (t - lastHandT >= SEG.endGapMs) {
        finishSegment();
      } else if (t - segFrames[0].t >= SEG.maxMs) {
        finishSegment();
      }
    }
  }

  // Returns JSON of the oldest finished segment, or "" if none.
  function popSegment() {
    if (segQueue.length === 0) return "";
    return JSON.stringify(segQueue.shift());
  }

  function getSegmentStatus() {
    return JSON.stringify({
      state: segState,
      queued: segQueue.length,
      msSinceHand: Math.round(lastFrameT - lastHandSeenT),
      discarded: discarded,
    });
  }

  function detectLoop() {
    if (!running || !handLandmarker || !hiddenVideo) return;

    if (
      hiddenVideo.currentTime !== lastVideoTime &&
      hiddenVideo.readyState >= 2
    ) {
      lastVideoTime = hiddenVideo.currentTime;
      const nowMs = performance.now();
      try {
        const result = handLandmarker.detectForVideo(hiddenVideo, nowMs);
        const count = result.landmarks ? result.landmarks.length : 0;

        // 2 hands x 21 points x 3 coords = 126 values, zeros when absent.
        const flat = [];
        const vw = hiddenVideo.videoWidth, vh = hiddenVideo.videoHeight;
        const kx = (aspectRef > 0 && vw > 0 && vh > 0) ? (vw / vh) / aspectRef : 1;
        for (let h = 0; h < 2; h++) {
          const hand = result.landmarks && result.landmarks[h];
          for (let p = 0; p < 21; p++) {
            const point = hand && hand[p];
            if (point && kx !== 1) {
              flat.push(0.5 + (point.x - 0.5) * kx);
              flat.push(point.y);
              flat.push(point.z * kx);
            } else {
              flat.push(point ? point.x : 0);
              flat.push(point ? point.y : 0);
              flat.push(point ? point.z : 0);
            }
          }
        }

        latestResult = {
          handDetected: count > 0,
          handCount: count,
          landmarks: flat,
        };

        // Window recording: keep EVERY processed frame, including
        // frames with no hand (all zeros) - the dataset has those too.
        if (recording && windowBuffer.length < MAX_BUFFER) {
          windowBuffer.push({ t: nowMs, flat: flat, hand: count > 0 });
        }

        if (contActive) processFrame(nowMs, flat, count > 0);
      } catch (e) {
        console.error("MediaPipe detectForVideo error:", e);
      }

      // Face landmarks (separate try, so a face problem never stops the hands)
      if (faceLandmarker && nowMs - lastFaceT >= FACE_EVERY_MS) {
        lastFaceT = nowMs;
        try {
          const fr = faceLandmarker.detectForVideo(hiddenVideo, nowMs);
          const face = fr.faceLandmarks && fr.faceLandmarks[0];
          if (face) {
            const W = hiddenVideo.videoWidth;
            const H = hiddenVideo.videoHeight;
            const pts = [];
            for (let i = 0; i < FACE_INDICES.length; i++) {
              const p = face[FACE_INDICES[i]];
              pts.push(Math.round(p.x * W * 100) / 100);
              pts.push(Math.round(p.y * H * 100) / 100);
            }
            latestFace = { detected: true, points: pts, crop: faceCrop(face, W, H) };
          } else {
            latestFace = { detected: false, points: [], crop: "" };
          }
        } catch (e) {
          console.error("FaceLandmarker error:", e);
        }
      }
    }

    requestAnimationFrame(detectLoop);
  }

  function getLatestResult() {
    return JSON.stringify(latestResult);
  }

  // 68 face points as 136 numbers (x1,y1,x2,y2,...) in camera pixels
  function getLatestFace() {
    return JSON.stringify(latestFace);
  }

  // ---- window recording -------------------------------------------

  function startWindow() {
    windowBuffer = [];
    recording = true;
  }

  // Pick `target` frames evenly spaced in TIME (nearest real frame, no
  // blending, so "no hand" zeros are never mixed into real landmarks).
  function resample(buf, target) {
    const n = buf.length;
    if (n === 0) return [];
    const t0 = buf[0].t;
    const t1 = buf[n - 1].t;
    const out = [];
    let j = 0;
    for (let i = 0; i < target; i++) {
      const want = target === 1 ? t0 : t0 + ((t1 - t0) * i) / (target - 1);
      while (j < n - 1 && Math.abs(buf[j + 1].t - want) <= Math.abs(buf[j].t - want)) {
        j++;
      }
      out.push(buf[j]);
    }
    return out;
  }

  // Stops recording and returns JSON:
  // {frames: [[126],...60], handFrames: n, rawCount: n, durationMs: n}
  function stopWindow() {
    recording = false;
    const buf = windowBuffer;
    windowBuffer = [];
    if (buf.length < 5) {
      return JSON.stringify({ frames: [], handFrames: 0, rawCount: buf.length, durationMs: 0 });
    }
    const picked = resample(buf, WINDOW_FRAMES);
    let handFrames = 0;
    const frames = picked.map((f) => {
      if (f.hand) handFrames++;
      return f.flat.map(round5);
    });
    return JSON.stringify({
      frames: frames,
      handFrames: handFrames,
      rawCount: buf.length,
      durationMs: Math.round(buf[buf.length - 1].t - buf[0].t),
    });
  }

  // ---- light meter (admin dataset capture) --------------------------
  // Average brightness (0-255) of the camera picture, using the same
  // formula as the SRDS: 0.299 R + 0.587 G + 0.114 B.
  let lightStream = null;
  let lightVideo = null;
  let lightTimer = null;
  let lightValue = -1;

  async function startLightMeter() {
    if (lightTimer) return true;
    lightStream = await navigator.mediaDevices.getUserMedia({
      video: { facingMode: "user" },
    });
    lightVideo = document.createElement("video");
    lightVideo.style.display = "none";
    lightVideo.autoplay = true;
    lightVideo.playsInline = true;
    lightVideo.muted = true;
    lightVideo.srcObject = lightStream;
    document.body.appendChild(lightVideo);
    await lightVideo.play();

    const canvas = document.createElement("canvas");
    canvas.width = 32;
    canvas.height = 24;
    const ctx = canvas.getContext("2d", { willReadFrequently: true });
    lightTimer = setInterval(() => {
      if (!lightVideo || lightVideo.readyState < 2) return;
      try {
        ctx.drawImage(lightVideo, 0, 0, 32, 24);
        const d = ctx.getImageData(0, 0, 32, 24).data;
        let sum = 0;
        for (let i = 0; i < d.length; i += 4) {
          sum += 0.299 * d[i] + 0.587 * d[i + 1] + 0.114 * d[i + 2];
        }
        lightValue = sum / (d.length / 4);
      } catch (e) {
        /* ignore a bad frame */
      }
    }, 300);
    return true;
  }

  function stopLightMeter() {
    if (lightTimer) {
      clearInterval(lightTimer);
      lightTimer = null;
    }
    if (lightStream) {
      lightStream.getTracks().forEach((t) => t.stop());
      lightStream = null;
    }
    if (lightVideo) {
      lightVideo.remove();
      lightVideo = null;
    }
    lightValue = -1;
  }

  function getBrightness() {
    return lightValue;
  }

  // ---- offline analysis of a recorded video (admin dataset capture) --------
  // Runs the SAME hand detector (handLandmarker, settings above) on every
  // frame of a recorded video file and cuts the sign with the SAME rules.
  // The packing, segmenter and resample below are a SEPARATE COPY of the live
  // code above (same numbers, same logic) so the live code stays untouched.
  // Keep them identical: tools/test_analysis_copy.html checks this.
  const AN_SEG = {
    startHandMs: 120,
    endGapMs: 700,
    maxMs: 3500,
    minMs: 400,
    minHandFrames: 5,
    preRollMs: 300,
    postRollMs: 300,
  };
  let anLastTs = 0; // detector timestamps must always increase

  function anRound5(v) {
    return Math.round(v * 100000) / 100000;
  }

  // Copy of the live packing: 2 hands x 21 points x 3 = 126, zeros when absent.
  function anPack(result, vw, vh, ref) {
    const flat = [];
    const kx = (ref > 0 && vw > 0 && vh > 0) ? (vw / vh) / ref : 1;
    for (let h = 0; h < 2; h++) {
      const hand = result.landmarks && result.landmarks[h];
      for (let p = 0; p < 21; p++) {
        const point = hand && hand[p];
        if (point && kx !== 1) {
          flat.push(0.5 + (point.x - 0.5) * kx);
          flat.push(point.y);
          flat.push(point.z * kx);
        } else {
          flat.push(point ? point.x : 0);
          flat.push(point ? point.y : 0);
          flat.push(point ? point.z : 0);
        }
      }
    }
    return flat;
  }

  // Copy of resample(): `target` frames evenly spaced in time, nearest real frame.
  function anResample(buf, target) {
    const n = buf.length;
    if (n === 0) return [];
    const t0 = buf[0].t;
    const t1 = buf[n - 1].t;
    const out = [];
    let j = 0;
    for (let i = 0; i < target; i++) {
      const want = target === 1 ? t0 : t0 + ((t1 - t0) * i) / (target - 1);
      while (j < n - 1 && Math.abs(buf[j + 1].t - want) <= Math.abs(buf[j].t - want)) {
        j++;
      }
      out.push(buf[j]);
    }
    return out;
  }

  // Copy of the live segmenter (processFrame / finishSegment), with its own
  // state. flush() also finishes a sign that is still open at the end.
  function anMakeSegmenter() {
    let ring = [];
    let segState = "idle";
    let handRunStart = null;
    let segFrames = [];
    let lastHandT = 0;
    const segs = [];
    let discarded = 0;

    function finishSegment(reason) {
      const keepUntil = lastHandT + AN_SEG.postRollMs;
      const trimmed = segFrames.filter((f) => f.t <= keepUntil);
      segFrames = [];
      segState = "idle";
      handRunStart = null;
      const handFrames = trimmed.filter((f) => f.hand).length;
      const dur = trimmed.length ? trimmed[trimmed.length - 1].t - trimmed[0].t : 0;
      if (handFrames < AN_SEG.minHandFrames || dur < AN_SEG.minMs) {
        discarded++;
        return;
      }
      const picked = anResample(trimmed, WINDOW_FRAMES);
      segs.push({
        frames: picked.map((f) => f.flat.map(anRound5)),
        handFrames: picked.filter((f) => f.hand).length,
        rawCount: trimmed.length,
        durationMs: Math.round(dur),
        // extra facts for the dataset (not used by the live code)
        rawHandFrames: handFrames,
        startT: trimmed[0].t,
        endT: trimmed[trimmed.length - 1].t,
        cutAtLimit: reason === "max",
      });
    }

    function processFrame(t, flat, hasHand) {
      const frame = { t: t, flat: flat, hand: hasHand };
      if (segState === "idle") {
        ring.push(frame);
        while (ring.length && t - ring[0].t > AN_SEG.preRollMs + AN_SEG.startHandMs + 200) {
          ring.shift();
        }
        if (hasHand) {
          if (handRunStart === null) handRunStart = t;
          if (t - handRunStart >= AN_SEG.startHandMs) {
            segState = "signing";
            segFrames = ring.filter((f) => f.t >= handRunStart - AN_SEG.preRollMs);
            lastHandT = t;
            ring = [];
          }
        } else {
          handRunStart = null;
        }
      } else {
        segFrames.push(frame);
        if (hasHand) lastHandT = t;
        if (t - lastHandT >= AN_SEG.endGapMs) {
          finishSegment("gap");
        } else if (t - segFrames[0].t >= AN_SEG.maxMs) {
          finishSegment("max");
        }
      }
    }

    function flush() {
      if (segState === "signing") finishSegment("end");
    }

    return { processFrame, flush, segments: () => segs, discarded: () => discarded };
  }

  // Cuts a list of frames {t, flat, hand} like the live segmenter would.
  // Returns {segments, discarded}; the last open sign is finished at the end.
  function anSegment(frames) {
    const seg = anMakeSegmenter();
    for (const f of frames) seg.processFrame(f.t, f.flat, f.hand);
    seg.flush();
    return { segments: seg.segments(), discarded: seg.discarded() };
  }

  function anWait(el, name, ms) {
    return new Promise((resolve) => {
      let done = false;
      const on = () => finish(true);
      const finish = (ok) => {
        if (!done) { done = true; el.removeEventListener(name, on); resolve(ok); }
      };
      el.addEventListener(name, on);
      setTimeout(() => finish(false), ms);
    });
  }

  // Analyses a recorded video (url = blob URL). The video is played at
  // `rate` (default 0.25 = four times slower) and the detector runs on every
  // decoded frame (requestVideoFrameCallback). The browser applies the file's
  // rotation flag itself, so the picture is upright.
  // Returns an object (see the end of this function); never throws.
  async function analyseVideo(url, opts) {
    opts = opts || {};
    const rate = opts.rate > 0 ? opts.rate : 0.25;
    const ref = opts.aspectRef != null ? Number(opts.aspectRef) : aspectRef;
    const started = performance.now();
    let v = null;
    try {
      if (!handLandmarker) await init();
      v = document.createElement("video");
      v.muted = true;
      v.playsInline = true;
      v.preload = "auto";
      // kept on screen (tiny) so the WebView keeps decoding frames
      v.style.cssText = "position:fixed;left:0;top:0;width:4px;height:4px;opacity:0.01";
      document.body.appendChild(v);
      const loaded = anWait(v, "loadeddata", 15000);
      v.src = url;
      if (!(await loaded)) return { ok: false, error: "the video could not be opened" };
      if (!("requestVideoFrameCallback" in v)) {
        return { ok: false, error: "requestVideoFrameCallback is not supported here" };
      }
      const vw = v.videoWidth, vh = v.videoHeight;
      const kx = (ref > 0 && vw > 0 && vh > 0) ? (vw / vh) / ref : 1;
      const canvas = document.createElement("canvas");
      canvas.width = 32;
      canvas.height = 24;
      const ctx = canvas.getContext("2d", { willReadFrequently: true });

      const frames = [];
      const lights = [];
      let lastPresented = null;
      let dropped = 0;
      let errors = 0;
      const tsBase = Math.max(performance.now(), anLastTs + 2000);

      let playing = false;
      await new Promise(async (resolve) => {
        let finished = false;
        const finish = () => { if (!finished) { finished = true; resolve(); } };
        const onFrame = (now, meta) => {
          if (finished) return;
          if (lastPresented !== null && meta.presentedFrames > lastPresented + 1) {
            dropped += meta.presentedFrames - lastPresented - 1;
          }
          lastPresented = meta.presentedFrames;
          const tMs = meta.mediaTime * 1000;
          if (!frames.length || tMs > frames[frames.length - 1].t) {
            try {
              const ts = tsBase + tMs;
              const result = handLandmarker.detectForVideo(v, ts);
              anLastTs = ts;
              const count = result.landmarks ? result.landmarks.length : 0;
              frames.push({ t: tMs, flat: anPack(result, vw, vh, ref), hand: count > 0, hands: count });
            } catch (e) {
              errors++;
            }
            try {
              ctx.drawImage(v, 0, 0, 32, 24);
              const d = ctx.getImageData(0, 0, 32, 24).data;
              let sum = 0;
              for (let i = 0; i < d.length; i += 4) {
                sum += 0.299 * d[i] + 0.587 * d[i + 1] + 0.114 * d[i + 2];
              }
              lights.push(sum / (d.length / 4));
            } catch (e) {
              /* light is optional */
            }
          }
          if (playing && !v.ended) v.requestVideoFrameCallback(onFrame);
        };
        // Frame 0 is already on screen after loading and gets no callback
        // while playing. Seeking to 0 presents it again, so it is analysed
        // first. (It matters: the detector tracks a hand it found on an
        // earlier frame, so a missed first frame can lose a whole sign start.)
        const firstDone = new Promise((res) => {
          let got = false;
          v.requestVideoFrameCallback((now, meta) => { got = true; onFrame(now, meta); res(true); });
          setTimeout(() => { if (!got) res(false); }, 1500);
        });
        v.currentTime = 0;
        await firstDone;
        v.addEventListener("ended", () => setTimeout(finish, 300));
        const limit = (isFinite(v.duration) ? v.duration : 30) * 1000 / rate + 20000;
        setTimeout(finish, limit);
        v.playbackRate = rate;
        playing = true;
        v.requestVideoFrameCallback(onFrame);
        v.play().catch(() => finish());
      });

      const cut = anSegment(frames);
      let best = null;
      for (const s of cut.segments) if (!best || s.rawHandFrames > best.rawHandFrames) best = s;
      const n = frames.length;
      const span = n > 1 ? frames[n - 1].t - frames[0].t : 0;
      const lightAvg = lights.length ? lights.reduce((a, b) => a + b, 0) / lights.length : null;
      return {
        ok: true,
        analysisMs: Math.round(performance.now() - started),
        rate: rate,
        delegate: null, // GPU/CPU is only known inside init(), which is not changed
        videoWidth: vw,
        videoHeight: vh,
        aspectRef: ref,
        kx: kx,
        durationMs: isFinite(v.duration) ? Math.round(v.duration * 1000) : Math.round(span),
        frameCount: n,
        dropped: dropped,
        errors: errors,
        fps: span > 0 ? (n - 1) * 1000 / span : null,
        light: lights.length
          ? { avg: lightAvg, min: Math.min.apply(null, lights), max: Math.max.apply(null, lights) }
          : null,
        handFrames: frames.filter((f) => f.hand).length,
        twoHandFrames: frames.filter((f) => f.hands >= 2).length,
        segments: cut.segments.map((s) => ({
          startT: s.startT, endT: s.endT, durationMs: s.durationMs, rawCount: s.rawCount,
          rawHandFrames: s.rawHandFrames, handFrames: s.handFrames, cutAtLimit: s.cutAtLimit,
        })),
        discarded: cut.discarded,
        best: best,
        frames: frames.map((f) => ({ t: Math.round(f.t * 10) / 10, h: f.hands, f: f.flat.map(anRound5) })),
      };
    } catch (e) {
      return { ok: false, error: String((e && e.message) || e) };
    } finally {
      if (v) {
        try { v.pause(); v.removeAttribute("src"); v.load(); v.remove(); } catch (e) { /* ignore */ }
      }
    }
  }

  return {
    init, setAspectRef, startDetection, stopDetection, getLatestResult, getLatestFace,
    startWindow, stopWindow,
    startContinuous, stopContinuous, popSegment, getSegmentStatus,
    startLightMeter, stopLightMeter, getBrightness,
    analyseVideo,
    _anSegmentForTest: anSegment,
    _anResampleForTest: anResample,
    _anPackForTest: anPack,
    _resampleForTest: resample,
    _processFrameForTest: processFrame,
  };
})();
