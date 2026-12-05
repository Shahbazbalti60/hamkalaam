package com.example.hamkalaam

import android.content.Context
import android.content.pm.ApplicationInfo
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.TotalCaptureResult
import androidx.annotation.OptIn
import androidx.camera.camera2.interop.Camera2Interop
import androidx.camera.camera2.interop.ExperimentalCamera2Interop
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Paint
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.UseCase
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.core.Delegate
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.facelandmarker.FaceLandmarker
import com.google.mediapipe.tasks.vision.handlandmarker.HandLandmarker
import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max

/**
 * Native Android version of the WebView detector page (web/mediapipe_bridge.js +
 * the page script in lib/services/webview_page.dart).
 *
 * It sends the SAME JSON messages as the page ("log", "ready", "started",
 * "stopped", "error", "tick", ...) through [emit], so the Dart side can parse
 * them with the code it already has.
 *
 * Threads: models, frames, ticks and all frame state run on ONE thread
 * ("hk-detector"), like the page's one JavaScript thread. The camera is bound
 * and unbound on the main thread.
 */
class NativeDetector(
    private val context: Context,
    private val owner: LifecycleOwner,
    private val emit: (String) -> Unit,
) {
    companion object {
        const val TAG = "HKNative"
        const val FACE_EVERY_MS = 120.0 // as FACE_EVERY_MS in the page
        const val TICK_MS = 150L // as the page's 150 ms pump
        const val FACE_PIC = 64
        const val STATS_EVERY_MS = 5000.0

        // The same 68 FaceMesh points as the page and app/ai/face_landmarks.py.
        val FACE_INDICES = intArrayOf(
            46, 53, 52, 65, 55, 70, 63, 105, 66, 107, 276, 283, 282, 295, 285, 300, 293, 334, 296, 336,
            33, 160, 159, 158, 133, 153, 145, 144, 163, 7, 362, 385, 386, 387, 263, 249, 390, 373, 374, 380,
            61, 146, 91, 181, 84, 17, 314, 405, 321, 375, 291, 409, 270, 269, 267, 0, 37, 39, 40, 185,
            168, 6, 197, 195, 5, 4, 1, 19,
        )
    }

    private val exec: ExecutorService = Executors.newSingleThreadExecutor { r -> Thread(r, "hk-detector") }
    private val main = Handler(Looper.getMainLooper())

    // ---- models (hk-detector thread) ----
    @Volatile private var handLm: HandLandmarker? = null
    private var faceLm: FaceLandmarker? = null
    @Volatile var loaded = false
        private set
    @Volatile private var loading = false
    private var handDelegate = "?"
    private var faceDelegate = "none"

    // ---- camera (main thread) ----
    private var provider: ProcessCameraProvider? = null
    private var analysis: ImageAnalysis? = null
    private var preview: Preview? = null
    private var previewView: PreviewView? = null // the picture on screen (DetectorPlugin)
    private val runId = AtomicInteger(0) // frames and ticks of an old run are ignored
    @Volatile private var running = false
    private var tickRun = -1

    // ---- frame state (hk-detector thread) ----
    private var lastTs = 0L
    private var lastFaceT = -1000.0
    private var flat = DoubleArray(126)
    private var handCount = 0
    private var facePoints = DoubleArray(0)
    private var faceCrop = ""
    private var faceDetected = false
    private var vw = 0
    private var vh = 0

    // ---- segmenter + window recording (hk-detector thread), as the page ----
    private val seg = Segmenter()
    private var contActive = false
    private val win = WindowRecorder()

    // frame buffers (hk-detector thread)
    private var bmp: Bitmap? = null
    private var wide: Bitmap? = null
    private var spare: ByteBuffer? = null
    // Never cleared between crops, like the page's reused canvas.
    private val facePic = Bitmap.createBitmap(FACE_PIC, FACE_PIC, Bitmap.Config.ARGB_8888)
    private val faceCanvas = Canvas(facePic)
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val px = IntArray(FACE_PIC * FACE_PIC)
    private val grey = ByteArray(FACE_PIC * FACE_PIC)

    // speed numbers for the log (hk-detector thread)
    private var statT0 = -1.0
    private var statFrames = 0
    private var statHandMs = 0.0
    private var statFaceMs = 0.0
    private var statFaceRuns = 0
    private var errors = 0
    private val cameraFrames = AtomicInteger(0) // camera thread -> read on hk-detector
    private var statCam0 = 0
    private val debuggable =
        (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    // ------------------------------------------------------------------ messages

    private fun send(o: JSONObject) = emit(o.toString())

    private fun log(stage: String?, message: String) {
        Log.i(TAG, message)
        val o = JSONObject().put("type", "log").put("message", message)
        if (stage != null) o.put("stage", stage)
        send(o)
    }

    private fun error(where: String, message: String?) {
        Log.e(TAG, "error $where: $message")
        send(JSONObject().put("type", "error").put("where", where).put("message", message ?: "unknown"))
    }

    // ------------------------------------------------------------------ models

    private fun base(file: String, d: Delegate) =
        BaseOptions.builder().setModelAssetPath(file).setDelegate(d).build()

    // Confidence values = the MediaPipe defaults the page uses (it sets none).
    private fun makeHand(d: Delegate) = HandLandmarker.createFromOptions(
        context, HandLandmarker.HandLandmarkerOptions.builder()
            .setBaseOptions(base("hand_landmarker.task", d))
            .setRunningMode(RunningMode.VIDEO).setNumHands(2)
            .setMinHandDetectionConfidence(0.5f).setMinHandPresenceConfidence(0.5f)
            .setMinTrackingConfidence(0.5f).build()
    )

    private fun makeFace(d: Delegate) = FaceLandmarker.createFromOptions(
        context, FaceLandmarker.FaceLandmarkerOptions.builder()
            .setBaseOptions(base("face_landmarker.task", d))
            .setRunningMode(RunningMode.VIDEO).setNumFaces(1)
            .setMinFaceDetectionConfidence(0.5f).setMinFacePresenceConfidence(0.5f)
            .setMinTrackingConfidence(0.5f).build()
    )

    /** Loads the models (GPU, else CPU), then sends "ready" or an "error" (where: init). */
    fun init() {
        if (loaded) {
            send(JSONObject().put("type", "ready"))
            return
        }
        if (loading) return
        loading = true
        exec.execute {
            try {
                log("Loading hand model...", "native detector: loading hand model")
                handLm = try {
                    makeHand(Delegate.GPU).also { handDelegate = "GPU" }
                } catch (t: Throwable) {
                    Log.w(TAG, "hand GPU failed, using CPU", t)
                    makeHand(Delegate.CPU).also { handDelegate = "CPU" }
                }
                log("Loading face model...", "hand model ready ($handDelegate)")
                // Optional, as in the page: without it the hands still work.
                faceLm = try {
                    try {
                        makeFace(Delegate.GPU).also { faceDelegate = "GPU" }
                    } catch (t: Throwable) {
                        Log.w(TAG, "face GPU failed, using CPU", t)
                        makeFace(Delegate.CPU).also { faceDelegate = "CPU" }
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "face model could not be loaded", t)
                    faceDelegate = "none"
                    null
                }
                log(null, "face model " + (if (faceLm != null) "ready ($faceDelegate)" else "NOT loaded"))
                loaded = true
                send(JSONObject().put("type", "ready"))
            } catch (t: Throwable) {
                error("init", t.message ?: t.toString())
            } finally {
                loading = false
            }
        }
    }

    // ------------------------------------------------------------------ camera

    /** facing: "user" (front) or "environment" (back), as the page's hkStart. */
    fun start(facing: String) {
        if (!loaded) {
            error("start", "detector not loaded")
            return
        }
        val id = runId.incrementAndGet()
        val fut = ProcessCameraProvider.getInstance(context)
        fut.addListener({
            if (id != runId.get()) return@addListener // stopped meanwhile
            try {
                val cp = fut.get()
                provider = cp
                unbindOurs()
                val selector = if (facing == "environment") CameraSelector.DEFAULT_BACK_CAMERA
                else CameraSelector.DEFAULT_FRONT_CAMERA
                if (!cp.hasCamera(selector)) throw IllegalStateException("this phone has no $facing camera")
                // As the page asks: 1280 x 720 (the WebView got 720 x 1280 portrait).
                val sel = ResolutionSelector.Builder()
                    .setAspectRatioStrategy(AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY)
                    .setResolutionStrategy(
                        ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)
                    ).build()
                val anb = ImageAnalysis.Builder().setResolutionSelector(sel)
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                    .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
                    .setOutputImageRotationEnabled(true) // upright picture, like the page's video
                if (debuggable) countCameraFrames(anb)
                val an = anb.build()
                exec.execute { resetFrameState() } // runs before the first frame (one thread, in order)
                an.setAnalyzer(exec) { analyze(it, id) }
                analysis = an
                // The camera picture for the screen. Without a view (yet) it shows
                // nothing; setPreviewView() connects it when the view appears.
                val pv = Preview.Builder().setResolutionSelector(sel).build()
                pv.setSurfaceProvider(previewView?.surfaceProvider)
                preview = pv
                val cases = ArrayList<UseCase>()
                cases.add(an)
                cases.add(pv)
                cp.bindToLifecycle(owner, selector, *cases.toTypedArray())
                running = true
                startTicks(id)
                log(null, "native camera started ($facing)")
                send(JSONObject().put("type", "started"))
            } catch (t: Throwable) {
                error("start", t.message ?: t.toString())
            }
        }, ContextCompat.getMainExecutor(context))
    }

    /** Camera off; models kept (the page's hkStop). */
    fun stop() {
        runId.incrementAndGet()
        running = false
        tickRun = -1
        unbindOurs()
        exec.execute {
            // hkStop: stopContinuous() + stopDetection() (window off and emptied)
            contActive = false
            seg.reset(0.0)
            win.clear()
            resetFrameState()
        }
        send(JSONObject().put("type", "stopped"))
    }

    /** hkContinuous(on): live segmenter on (fresh) or off (queued signs dropped). */
    fun continuous(on: Boolean) {
        exec.execute {
            if (on) {
                seg.reset(nowMs())
                contActive = true
            } else {
                contActive = false
                seg.reset(0.0)
            }
        }
    }

    /** hkWindow(on): start recording, or stop and send {type:'window', data}. */
    fun window(on: Boolean) {
        exec.execute {
            if (on) {
                win.start()
            } else {
                val data: Any = try {
                    windowJson(win.stop())
                } catch (t: Throwable) {
                    Log.e(TAG, "window not made", t)
                    JSONObject.NULL // the page posts data:null on an error
                }
                send(JSONObject().put("type", "window").put("data", data))
            }
        }
    }

    /** {frames:[[126]...], handFrames, rawCount, durationMs}, as the page's JSON. */
    private fun windowJson(w: SignWindow): JSONObject {
        val frames = JSONArray()
        for (f in w.frames) frames.put(JSONArray(f))
        return JSONObject().put("frames", frames).put("handFrames", w.handFrames)
            .put("rawCount", w.rawCount).put("durationMs", w.durationMs)
    }

    /** Only OUR use cases, never unbindAll(): the camera plugin shares the provider. */
    private fun unbindOurs() {
        val cp = provider ?: return
        analysis?.let {
            it.clearAnalyzer()
            cp.unbind(it)
        }
        analysis = null
        preview?.let { cp.unbind(it) }
        preview = null
    }

    /** Main thread. The PreviewView shown by Dart (null = it went away). */
    fun setPreviewView(v: PreviewView?) {
        previewView = v
        preview?.setSurfaceProvider(v?.surfaceProvider)
    }

    /** Camera off and models closed (logout / app closing). */
    fun dispose() {
        stop()
        exec.execute {
            try { handLm?.close() } catch (_: Throwable) {}
            try { faceLm?.close() } catch (_: Throwable) {}
            handLm = null
            faceLm = null
            loaded = false
        }
        exec.shutdown()
    }

    // ------------------------------------------------------------------ frames

    private fun resetFrameState() {
        flat = DoubleArray(126)
        handCount = 0
        faceDetected = false
        facePoints = DoubleArray(0)
        faceCrop = ""
        lastFaceT = -1000.0
        statT0 = -1.0
    }

    private fun nowMs(): Double = SystemClock.elapsedRealtimeNanos() / 1e6

    private fun analyze(ip: ImageProxy, id: Int) {
        try {
            if (id != runId.get() || !running) return
            val hl = handLm ?: return
            val bm = toBitmap(ip)
            val img = BitmapImageBuilder(bm).build()
            val tMs = nowMs()
            var ts = tMs.toLong()
            if (ts <= lastTs) ts = lastTs + 1 // detector timestamps must always increase
            lastTs = ts

            val a = System.nanoTime()
            try {
                val res = hl.detectForVideo(img, ts)
                val lms = res.landmarks()
                val hands = ArrayList<FloatArray>(2)
                for (k in 0 until minOf(2, lms.size)) {
                    val hand = lms[k]
                    val arr = FloatArray(63)
                    for (p in 0 until 21) {
                        arr[p * 3] = hand[p].x()
                        arr[p * 3 + 1] = hand[p].y()
                        arr[p * 3 + 2] = hand[p].z()
                    }
                    hands.add(arr)
                }
                flat = Packing.pack(hands, vw, vh, Packing.ASPECT_REF)
                handCount = lms.size

                // As detectLoop: the window keeps EVERY processed frame (also
                // no-hand frames); the segmenter only runs while continuous is on.
                val hasHand = handCount > 0
                win.add(HandFrame(tMs, flat, hasHand))
                if (contActive) seg.processFrame(tMs, flat, hasHand)
            } catch (t: Throwable) {
                errors++
                Log.e(TAG, "hand detect error", t)
            }
            statHandMs += (System.nanoTime() - a) / 1e6

            // Face (separate try, so a face problem never stops the hands)
            val fl = faceLm
            if (fl != null && tMs - lastFaceT >= FACE_EVERY_MS) {
                lastFaceT = tMs
                val b = System.nanoTime()
                try {
                    val fr = fl.detectForVideo(img, ts)
                    val face = fr.faceLandmarks().firstOrNull()
                    if (face != null) {
                        val pts = DoubleArray(FACE_INDICES.size * 2)
                        for (i in FACE_INDICES.indices) {
                            val p = face[FACE_INDICES[i]]
                            pts[2 * i] = Math.round(p.x().toDouble() * vw * 100) / 100.0
                            pts[2 * i + 1] = Math.round(p.y().toDouble() * vh * 100) / 100.0
                        }
                        var minX = 1.0; var minY = 1.0; var maxX = 0.0; var maxY = 0.0
                        for (p in face) {
                            val x = p.x().toDouble(); val y = p.y().toDouble()
                            if (x < minX) minX = x
                            if (x > maxX) maxX = x
                            if (y < minY) minY = y
                            if (y > maxY) maxY = y
                        }
                        facePoints = pts
                        faceCrop = cropFace(bm, minX, minY, maxX, maxY)
                        faceDetected = true
                    } else {
                        faceDetected = false
                        facePoints = DoubleArray(0)
                        faceCrop = ""
                    }
                } catch (t: Throwable) {
                    errors++
                    Log.e(TAG, "face detect error", t)
                }
                statFaceMs += (System.nanoTime() - b) / 1e6
                statFaceRuns++
            }
            stats(tMs)
        } catch (t: Throwable) {
            errors++
            Log.e(TAG, "frame error", t)
        } finally {
            ip.close()
        }
    }

    /**
     * Debug builds only: counts every frame the camera delivers (Camera2 capture
     * results), also the ones ImageAnalysis drops while the detector is busy.
     * Same method as the speed-test app.
     */
    @OptIn(ExperimentalCamera2Interop::class)
    private fun countCameraFrames(b: ImageAnalysis.Builder) {
        Camera2Interop.Extender(b).setSessionCaptureCallback(object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(s: CameraCaptureSession, q: CaptureRequest, r: TotalCaptureResult) {
                cameraFrames.incrementAndGet()
            }
        })
    }

    private fun stats(tMs: Double) {
        if (statT0 < 0) {
            statT0 = tMs; statFrames = 0; statHandMs = 0.0; statFaceMs = 0.0; statFaceRuns = 0
            statCam0 = cameraFrames.get()
            return
        }
        statFrames++
        val span = tMs - statT0
        if (span >= STATS_EVERY_MS) {
            // camera fps: debug builds only (the capture callback is not installed otherwise)
            val cam = if (debuggable) String.format(java.util.Locale.US, " (camera %.1f fps)",
                (cameraFrames.get() - statCam0) * 1000.0 / span) else ""
            val msg = String.format(
                java.util.Locale.US,
                "native: %.1f fps%s, hands %.0f ms, face %.0f ms (%d runs), %dx%d, hand %s, face %s, errors %d",
                statFrames * 1000.0 / span, cam, statHandMs / max(1, statFrames), statFaceMs / max(1, statFaceRuns),
                statFaceRuns, vw, vh, handDelegate, faceDelegate, errors,
            )
            log(null, msg)
            statT0 = tMs; statFrames = 0; statHandMs = 0.0; statFaceMs = 0.0; statFaceRuns = 0
            statCam0 = cameraFrames.get()
        }
    }

    /** RGBA ImageProxy -> reused Bitmap (handles row padding). From the speed-test project. */
    private fun toBitmap(ip: ImageProxy): Bitmap {
        vw = ip.width
        vh = ip.height
        val pl = ip.planes[0]
        val stride = pl.rowStride / pl.pixelStride
        val b = bmp?.takeIf { it.width == vw && it.height == vh }
            ?: Bitmap.createBitmap(vw, vh, Bitmap.Config.ARGB_8888).also { bmp = it }
        var buf = pl.buffer
        buf.rewind()
        if (buf.remaining() < stride * vh * 4) { // some phones leave out the last row's padding
            val full = spare?.takeIf { it.capacity() == stride * vh * 4 }
                ?: ByteBuffer.allocateDirect(stride * vh * 4).also { spare = it }
            full.clear(); full.put(buf); full.position(0); full.limit(full.capacity()); buf = full
        }
        if (stride == vw) {
            b.copyPixelsFromBuffer(buf)
        } else {
            val t = wide?.takeIf { it.width == stride && it.height == vh }
                ?: Bitmap.createBitmap(stride, vh, Bitmap.Config.ARGB_8888).also { wide = it }
            t.copyPixelsFromBuffer(buf)
            Canvas(b).drawBitmap(t, 0f, 0f, null)
        }
        return b
    }

    /**
     * The page's faceCrop(): a square 1.1 x the larger face side, scaled to
     * 64 x 64, grey = 0.299 R + 0.587 G + 0.114 B, base64 of 4096 bytes.
     * "" if the side is 20 px or less.
     */
    private fun cropFace(bm: Bitmap, minX: Double, minY: Double, maxX: Double, maxY: Double): String {
        return try {
            val cx = ((minX + maxX) / 2) * vw
            val cy = ((minY + maxY) / 2) * vh
            val side = max((maxX - minX) * vw, (maxY - minY) * vh) * 1.1
            if (!(side > 20)) return ""
            val m = Matrix()
            m.setTranslate((-(cx - side / 2)).toFloat(), (-(cy - side / 2)).toFloat())
            m.postScale((FACE_PIC / side).toFloat(), (FACE_PIC / side).toFloat())
            faceCanvas.drawBitmap(bm, m, paint)
            facePic.getPixels(px, 0, FACE_PIC, 0, 0, FACE_PIC, FACE_PIC)
            for (i in px.indices) {
                val c = px[i]
                grey[i] = Math.round(
                    0.299 * (c shr 16 and 255) + 0.587 * (c shr 8 and 255) + 0.114 * (c and 255)
                ).toInt().toByte()
            }
            Base64.encodeToString(grey, Base64.NO_WRAP)
        } catch (t: Throwable) {
            ""
        }
    }

    // ------------------------------------------------------------------ tick

    private fun startTicks(id: Int) {
        tickRun = id
        main.postDelayed(object : Runnable {
            override fun run() {
                if (tickRun != id || id != runId.get()) return
                exec.execute {
                    if (id == runId.get()) {
                        // as the page's pump: the tick first, then every finished sign
                        emit(buildTick())
                        while (true) {
                            val s = seg.pop() ?: break
                            try {
                                emit(JSONObject().put("type", "segment").put("data", windowJson(s)).toString())
                            } catch (t: Throwable) {
                                Log.e(TAG, "segment not sent", t) // the Dart side would drop it too
                            }
                        }
                    }
                }
                main.postDelayed(this, TICK_MS)
            }
        }, TICK_MS)
    }

    /** {type:'tick', hand:{...}, face:{...}, status:{...}}, as the page's pump. */
    private fun buildTick(): String {
        val hand = JSONObject()
            .put("handDetected", handCount > 0)
            .put("handCount", handCount)
            .put("landmarks", JSONArray(flat))
        val face = JSONObject()
            .put("detected", faceDetected)
            .put("points", JSONArray(facePoints))
            .put("crop", faceCrop)
        // getSegmentStatus(), read before the pump pops the signs
        val status = JSONObject().put("state", seg.state).put("queued", seg.queued)
            .put("msSinceHand", seg.msSinceHand).put("discarded", seg.discarded)
        return JSONObject().put("type", "tick").put("hand", hand).put("face", face)
            .put("status", status).toString()
    }
}
