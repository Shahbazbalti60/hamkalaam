package com.example.hamkalaam

/**
 * The page's continuous segmenter and window recording, ported line for line
 * from lib/services/webview_page.dart (= web/mediapipe_bridge.js):
 *   SEG, resetSegmenter, processFrame, finishSegment, popSegment,
 *   getSegmentStatus, resample, startWindow / stopWindow, MAX_BUFFER.
 * [Segmenter.flush] and the extra fields of [SignWindow] come from the analysis
 * copy (anMakeSegmenter), for the video analyser (CP4). The live code does not
 * use them.
 *
 * Pure Kotlin (no Android classes), so SegmenterTest can run it on the PC
 * against output of the real JavaScript (tools/gen_segmenter_fixture.py).
 * Times are in ms, as doubles, like performance.now().
 */
object Seg {
    const val START_HAND_MS = 120.0 // hand must be present this long to start a word
    const val END_GAP_MS = 700.0 // no hand this long = the word is finished
    const val MAX_MS = 3500.0 // force-cut a very long segment
    const val MIN_MS = 400.0 // ignore shorter segments (hand just passing by)
    const val MIN_HAND_FRAMES = 5 // ignore segments with fewer hand frames
    const val PRE_ROLL_MS = 300.0 // keep a little time before the first hand frame
    const val POST_ROLL_MS = 300.0 // ... and after the last one

    const val WINDOW_FRAMES = 60 // frames the model expects
    const val MAX_BUFFER = 600 // window safety cap (about 20 s at 30 fps)
}

/** One processed camera frame: time (ms), the 126 packed numbers, hand seen. */
class HandFrame(val t: Double, val flat: DoubleArray, val hand: Boolean)

/**
 * A finished sign or window: 60 frames already rounded to 5 decimals.
 * The live JSON has only frames, handFrames, rawCount, durationMs.
 */
class SignWindow(
    val frames: List<DoubleArray>,
    val handFrames: Int,
    val rawCount: Int,
    val durationMs: Long,
    // analysis copy only
    val rawHandFrames: Int = 0,
    val startT: Double = 0.0,
    val endT: Double = 0.0,
    val cutAtLimit: Boolean = false,
)

/**
 * Pick [target] items evenly spaced in TIME (nearest real frame, no blending,
 * so "no hand" zeros are never mixed into real landmarks). JS resample().
 */
fun <T> resample(buf: List<T>, target: Int, time: (T) -> Double): List<T> {
    val n = buf.size
    if (n == 0) return emptyList()
    val t0 = time(buf[0])
    val t1 = time(buf[n - 1])
    val out = ArrayList<T>(target)
    var j = 0
    for (i in 0 until target) {
        val want = if (target == 1) t0 else t0 + ((t1 - t0) * i) / (target - 1)
        while (j < n - 1 && Math.abs(time(buf[j + 1]) - want) <= Math.abs(time(buf[j]) - want)) {
            j++
        }
        out.add(buf[j])
    }
    return out
}

class Segmenter {
    private var ring = ArrayList<HandFrame>() // recent frames (for pre-roll)
    private var signing = false // segState: "idle" | "signing"
    private var handRunStart: Double? = null
    private var segFrames = ArrayList<HandFrame>()
    private var lastHandT = 0.0 // last frame time that had a hand (in segment)
    private var lastHandSeenT = 0.0 // last frame time that had a hand (anywhere)
    private var lastFrameT = 0.0
    private val queue = ArrayDeque<SignWindow>()
    var discarded = 0
        private set

    val state: String get() = if (signing) "signing" else "idle"
    val queued: Int get() = queue.size

    /** JS: Math.round(lastFrameT - lastHandSeenT). */
    val msSinceHand: Long get() = Math.round(lastFrameT - lastHandSeenT)

    /** resetSegmenter(t0). startContinuous = reset(now); stopContinuous = reset(0). */
    fun reset(t0: Double) {
        ring = ArrayList()
        signing = false
        handRunStart = null
        segFrames = ArrayList()
        queue.clear()
        discarded = 0
        lastHandT = t0
        lastHandSeenT = t0
        lastFrameT = t0
    }

    private fun finishSegment(reason: String) {
        val keepUntil = lastHandT + Seg.POST_ROLL_MS
        val trimmed = segFrames.filter { it.t <= keepUntil }
        segFrames = ArrayList()
        signing = false
        handRunStart = null
        val handFrames = trimmed.count { it.hand }
        val dur = if (trimmed.isNotEmpty()) trimmed[trimmed.size - 1].t - trimmed[0].t else 0.0
        if (handFrames < Seg.MIN_HAND_FRAMES || dur < Seg.MIN_MS) {
            discarded++
            return
        }
        val picked = resample(trimmed, Seg.WINDOW_FRAMES) { it.t }
        queue.addLast(
            SignWindow(
                frames = picked.map { f -> DoubleArray(f.flat.size) { Packing.round5(f.flat[it]) } },
                handFrames = picked.count { it.hand },
                rawCount = trimmed.size,
                durationMs = Math.round(dur),
                rawHandFrames = handFrames,
                startT = trimmed[0].t,
                endT = trimmed[trimmed.size - 1].t,
                cutAtLimit = reason == "max",
            )
        )
    }

    fun processFrame(t: Double, flat: DoubleArray, hasHand: Boolean) {
        lastFrameT = t
        val frame = HandFrame(t, flat, hasHand)
        if (hasHand) lastHandSeenT = t

        if (!signing) {
            ring.add(frame)
            while (ring.isNotEmpty() && t - ring[0].t > Seg.PRE_ROLL_MS + Seg.START_HAND_MS + 200) {
                ring.removeAt(0)
            }
            if (hasHand) {
                if (handRunStart == null) handRunStart = t
                val start = handRunStart!!
                if (t - start >= Seg.START_HAND_MS) {
                    signing = true
                    segFrames = ArrayList(ring.filter { it.t >= start - Seg.PRE_ROLL_MS })
                    lastHandT = t
                    ring = ArrayList()
                }
            } else {
                handRunStart = null
            }
        } else {
            segFrames.add(frame)
            if (hasHand) lastHandT = t
            if (t - lastHandT >= Seg.END_GAP_MS) {
                finishSegment("gap")
            } else if (t - segFrames[0].t >= Seg.MAX_MS) {
                finishSegment("max")
            }
        }
    }

    /** Analysis copy only: also finish a sign that is still open at the end. */
    fun flush() {
        if (signing) finishSegment("end")
    }

    /** popSegment(): the oldest finished segment, or null. */
    fun pop(): SignWindow? = queue.removeFirstOrNull()
}

/** The page's window recording (startWindow / stopWindow + MAX_BUFFER cap). */
class WindowRecorder {
    var recording = false
        private set
    private var buf = ArrayList<HandFrame>()

    fun start() {
        buf = ArrayList()
        recording = true
    }

    /** detectLoop: keep EVERY processed frame, including frames with no hand. */
    fun add(f: HandFrame) {
        if (recording && buf.size < Seg.MAX_BUFFER) buf.add(f)
    }

    /** stopDetection: recording off, buffer dropped. */
    fun clear() {
        recording = false
        buf = ArrayList()
    }

    fun stop(): SignWindow {
        recording = false
        val b = buf
        buf = ArrayList()
        if (b.size < 5) return SignWindow(emptyList(), 0, b.size, 0)
        val picked = resample(b, Seg.WINDOW_FRAMES) { it.t }
        return SignWindow(
            frames = picked.map { f -> DoubleArray(f.flat.size) { Packing.round5(f.flat[it]) } },
            handFrames = picked.count { it.hand },
            rawCount = b.size,
            durationMs = Math.round(b[b.size - 1].t - b[0].t),
        )
    }
}
