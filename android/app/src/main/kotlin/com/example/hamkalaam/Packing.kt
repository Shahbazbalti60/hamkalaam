package com.example.hamkalaam

/**
 * The 126-number hand packing, ported line for line from web/mediapipe_bridge.js
 * (detectLoop and anPack). Pure Kotlin, so the JVM test can check it.
 *
 * 2 hands x 21 points x (x, y, z), zeros when a hand is absent, in MediaPipe's
 * own hand order (the server puts the hands in a fixed order, hand_tidy.py).
 *
 * Picture-shape correction: x (and z, same scale) is shrunk around the middle
 * of the picture by kx = (width / height) / aspectRef. aspectRef 0 = off.
 */
object Packing {
    /** Same value the WebView page sets (mp.setAspectRef(1.5)). */
    const val ASPECT_REF = 1.5

    fun kx(vw: Int, vh: Int, ref: Double): Double =
        if (ref > 0 && vw > 0 && vh > 0) (vw.toDouble() / vh) / ref else 1.0

    /**
     * [hands]: up to 2 hands, each 63 floats (x0, y0, z0, x1, ...) as MediaPipe
     * gives them. Extra hands are ignored, as in the page.
     */
    fun pack(hands: List<FloatArray>, vw: Int, vh: Int, ref: Double): DoubleArray {
        val flat = DoubleArray(126)
        val kx = kx(vw, vh, ref)
        for (h in 0 until 2) {
            val hand = hands.getOrNull(h)
            for (p in 0 until 21) {
                val o = (h * 21 + p) * 3
                if (hand == null) continue // stays 0, like `point ? point.x : 0`
                val x = hand[p * 3].toDouble()
                val y = hand[p * 3 + 1].toDouble()
                val z = hand[p * 3 + 2].toDouble()
                if (kx != 1.0) {
                    flat[o] = 0.5 + (x - 0.5) * kx
                    flat[o + 1] = y
                    flat[o + 2] = z * kx
                } else {
                    flat[o] = x
                    flat[o + 1] = y
                    flat[o + 2] = z
                }
            }
        }
        return flat
    }

    /** JS: Math.round(v * 100000) / 100000 (both round .5 up). */
    fun round5(v: Double): Double = Math.round(v * 100000.0) / 100000.0
}
