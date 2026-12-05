package com.example.hamkalaam

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.BeforeClass
import org.junit.Test
import kotlin.math.floor

/**
 * Segmenter.kt / Packing.kt against the REAL page JavaScript.
 *
 * src/test/resources/segmenter_fixture.json is made by
 * tools/gen_segmenter_fixture.py, which runs the code of
 * lib/services/webview_page.dart in Chrome. This test makes the same frame
 * streams (same random generator, same frame contents) and must get exactly
 * the same signs, picks, status, windows and packing.
 *
 * Run: cd android; .\gradlew :app:testDebugUnitTest
 */
class SegmenterTest {
    companion object {
        private lateinit var fx: JSONObject

        @BeforeClass
        @JvmStatic
        fun load() {
            val text = SegmenterTest::class.java.classLoader!!
                .getResourceAsStream("segmenter_fixture.json")!!
                .bufferedReader(Charsets.UTF_8).use { it.readText() }
            fx = JSONObject(text)
        }
    }

    // ---- the fixture's generators, ported from TEST_JS in the generator ----

    /** JS: s = (s * 1664525 + 1013904223) >>> 0; return s / 4294967296. */
    private class Lcg(seed: Long) {
        private var s = seed and 0xFFFFFFFFL
        fun next(): Double {
            s = (s * 1664525L + 1013904223L) and 0xFFFFFFFFL
            return s / 4294967296.0
        }
    }

    private class F(val t: Double, val i: Int, val hand: Boolean)

    private fun makeStream(seed: Int, nOverride: Int? = null): List<F> {
        val r = Lcg(seed.toLong())
        val frames = ArrayList<F>()
        var t = 1000 + r.next() * 500
        val nr = 30 + floor(r.next() * 400).toInt()
        val n = nOverride ?: nr
        var hand = r.next() < 0.3
        var left = 1 + floor(r.next() * 40).toInt()
        for (i in 0 until n) {
            left -= 1
            if (left <= 0) {
                hand = !hand
                left = 1 + floor(r.next() * (if (hand) 120 else 40)).toInt()
            }
            frames.add(F(t, i, hand))
            t += if (r.next() < 0.05) 200 + r.next() * 900 else 15 + r.next() * 250
        }
        return frames
    }

    private fun flatOf(i: Int): DoubleArray = DoubleArray(126) { k ->
        var v = ((i * 126 + k).toDouble() * 0.6180339887) % 1.0
        if (k % 3 == 2) v -= 0.5
        v
    }

    private fun expectedFrame(i: Int): DoubleArray {
        val f = flatOf(i)
        return DoubleArray(126) { Packing.round5(f[it]) }
    }

    private fun d(o: JSONObject, k: String) = (o.get(k) as Number).toDouble()

    private fun checkFrames(what: String, idx: JSONArray, frames: List<DoubleArray>) {
        assertEquals("$what: frame count", idx.length(), frames.size)
        for (j in 0 until idx.length()) {
            assertArrayEquals("$what: frame $j", expectedFrame(idx.getInt(j)), frames[j], 0.0)
        }
    }

    // ---------------------------------------------------------------- tests

    @Test
    fun numbersAreThePageNumbers() {
        val n = fx.getJSONObject("numbers")
        for (key in listOf("SEG", "AN_SEG")) {
            val s = n.getJSONObject(key)
            assertEquals(key, Seg.START_HAND_MS, d(s, "startHandMs"), 0.0)
            assertEquals(key, Seg.END_GAP_MS, d(s, "endGapMs"), 0.0)
            assertEquals(key, Seg.MAX_MS, d(s, "maxMs"), 0.0)
            assertEquals(key, Seg.MIN_MS, d(s, "minMs"), 0.0)
            assertEquals(key, Seg.MIN_HAND_FRAMES, s.getInt("minHandFrames"))
            assertEquals(key, Seg.PRE_ROLL_MS, d(s, "preRollMs"), 0.0)
            assertEquals(key, Seg.POST_ROLL_MS, d(s, "postRollMs"), 0.0)
            assertEquals(key + " has extra numbers", 7, s.length())
        }
        assertEquals(Seg.WINDOW_FRAMES, n.getInt("WINDOW_FRAMES"))
        assertEquals(Seg.MAX_BUFFER, n.getInt("MAX_BUFFER"))
    }

    @Test
    fun liveSegmenterMatchesThePage() {
        val streams = fx.getJSONArray("streams")
        var signs = 0
        for (s in 0 until streams.length()) {
            val st = streams.getJSONObject(s)
            val seed = st.getInt("seed")
            val frames = makeStream(seed)
            assertEquals("seed $seed: n", st.getInt("n"), frames.size)
            assertEquals("seed $seed: last t", d(st, "lastT"), frames.last().t, 0.0)

            val seg = Segmenter()
            seg.reset(frames[0].t)
            val want = st.getJSONArray("live")
            val states = st.getString("states")
            val ms = st.getJSONArray("msSinceHand")
            var w = 0
            for (f in frames) {
                seg.processFrame(f.t, flatOf(f.i), f.hand)
                // as the pump: status first, then pop everything
                val state = seg.state
                val since = seg.msSinceHand
                val queued = seg.queued
                var popped = 0
                while (true) {
                    val got = seg.pop() ?: break
                    popped++
                    assertTrue("seed $seed: extra sign at frame ${f.i}", w < want.length())
                    val e = want.getJSONObject(w++)
                    val tag = "seed $seed sign ${w - 1}"
                    assertEquals("$tag: finished at frame", e.getInt("at"), f.i)
                    assertEquals("$tag: handFrames", e.getInt("handFrames"), got.handFrames)
                    assertEquals("$tag: rawCount", e.getInt("rawCount"), got.rawCount)
                    assertEquals("$tag: durationMs", e.getLong("durationMs"), got.durationMs)
                    checkFrames(tag, e.getJSONArray("idx"), got.frames)
                }
                assertEquals("seed $seed frame ${f.i}: queued", popped, queued)
                assertEquals("seed $seed frame ${f.i}: state", if (states[f.i] == 's') "signing" else "idle", state)
                assertEquals("seed $seed frame ${f.i}: msSinceHand", ms.getLong(f.i), since)
            }
            assertEquals("seed $seed: sign count", want.length(), w)
            assertEquals("seed $seed: discarded", st.getInt("discarded"), seg.discarded)
            signs += w
        }
        assertTrue("too few signs to mean anything: $signs", signs > 1000)
    }

    @Test
    fun analysisCopyWithFlushMatchesThePage() {
        val streams = fx.getJSONArray("streams")
        var cut = 0
        for (s in 0 until streams.length()) {
            val st = streams.getJSONObject(s)
            val seed = st.getInt("seed")
            val seg = Segmenter()
            seg.reset(0.0) // anMakeSegmenter starts with lastHandT = 0
            for (f in makeStream(seed)) seg.processFrame(f.t, flatOf(f.i), f.hand)
            seg.flush()
            val want = st.getJSONArray("an")
            for (j in 0 until want.length()) {
                val got = seg.pop()!!
                val e = want.getJSONObject(j)
                val tag = "seed $seed an $j"
                assertEquals("$tag: handFrames", e.getInt("handFrames"), got.handFrames)
                assertEquals("$tag: rawCount", e.getInt("rawCount"), got.rawCount)
                assertEquals("$tag: durationMs", e.getLong("durationMs"), got.durationMs)
                assertEquals("$tag: rawHandFrames", e.getInt("rawHandFrames"), got.rawHandFrames)
                assertEquals("$tag: startT", d(e, "startT"), got.startT, 0.0)
                assertEquals("$tag: endT", d(e, "endT"), got.endT, 0.0)
                assertEquals("$tag: cutAtLimit", e.getBoolean("cutAtLimit"), got.cutAtLimit)
                if (got.cutAtLimit) cut++
                checkFrames(tag, e.getJSONArray("idx"), got.frames)
            }
            assertEquals("seed $seed: no extra signs", null, seg.pop())
            assertEquals("seed $seed: discarded", st.getInt("anDiscarded"), seg.discarded)
        }
        assertTrue("too few 3.5 s cuts: $cut", cut > 50)
    }

    @Test
    fun resampleMatchesThePage() {
        val cases = fx.getJSONArray("resample")
        for (c in 0 until cases.length()) {
            val e = cases.getJSONObject(c)
            val seed = e.getInt("seed")
            val r = Lcg(seed.toLong() * 7919)
            val buf = ArrayList<Pair<Double, Int>>()
            var t = r.next() * 100
            val n = 1 + floor(r.next() * 300).toInt()
            for (i in 0 until n) {
                buf.add(t to i)
                t += r.next() * 200
            }
            assertEquals("resample seed $seed: n", e.getInt("n"), n)
            val got = resample(buf, e.getInt("target")) { it.first }.map { it.second }
            val want = e.getJSONArray("ids")
            assertEquals("resample seed $seed: count", want.length(), got.size)
            for (j in got.indices) assertEquals("resample seed $seed pick $j", want.getInt(j), got[j])
        }
    }

    @Test
    fun windowMatchesThePage() {
        val cases = fx.getJSONArray("windows")
        for (c in 0 until cases.length()) {
            val e = cases.getJSONObject(c)
            val wr = WindowRecorder()
            wr.start()
            for (f in makeStream(e.getInt("seed"), e.getInt("n"))) wr.add(HandFrame(f.t, flatOf(f.i), f.hand))
            val got = wr.stop()
            val tag = "window n=${e.getInt("n")}"
            assertEquals("$tag: handFrames", e.getInt("handFrames"), got.handFrames)
            assertEquals("$tag: rawCount", e.getInt("rawCount"), got.rawCount)
            assertEquals("$tag: durationMs", e.getLong("durationMs"), got.durationMs)
            checkFrames(tag, e.getJSONArray("idx"), got.frames)
            assertEquals("$tag: recording off", false, wr.recording)
        }
    }

    /** detectLoop pushes only while windowBuffer.length < MAX_BUFFER (read from the page code). */
    @Test
    fun windowKeepsAtMost600Frames() {
        val wr = WindowRecorder()
        wr.add(HandFrame(0.0, DoubleArray(126), true)) // not recording: ignored
        wr.start()
        for (i in 0 until 700) wr.add(HandFrame(i * 33.0, DoubleArray(126), true))
        val got = wr.stop()
        assertEquals(600, got.rawCount)
        assertEquals(Math.round(599 * 33.0), got.durationMs)
        assertEquals(0, wr.stop().rawCount) // buffer was emptied
    }

    @Test
    fun packingMatchesThePage() {
        val cases = fx.getJSONArray("packing")
        for (c in 0 until cases.length()) {
            val e = cases.getJSONObject(c)
            val hj = e.getJSONArray("hands")
            val hands = (0 until hj.length()).map { h ->
                val a = hj.getJSONArray(h)
                FloatArray(a.length()) { (a.get(it) as Number).toDouble().toFloat() }
            }
            val got = Packing.pack(hands, e.getInt("vw"), e.getInt("vh"), d(e, "ref"))
            val out = e.getJSONArray("out")
            val want = DoubleArray(out.length()) { (out.get(it) as Number).toDouble() }
            assertArrayEquals("packing case $c (${e.getInt("vw")}x${e.getInt("vh")}, ${hands.size} hands)", want, got, 0.0)
        }
    }

    @Test
    fun round5MatchesThePage() {
        val cases = fx.getJSONArray("round5")
        for (c in 0 until cases.length()) {
            val e = cases.getJSONArray(c)
            val v = (e.get(0) as Number).toDouble()
            assertEquals("round5($v)", (e.get(1) as Number).toDouble(), Packing.round5(v), 0.0)
            assertEquals("anRound5($v)", (e.get(2) as Number).toDouble(), Packing.round5(v), 0.0)
        }
    }
}
