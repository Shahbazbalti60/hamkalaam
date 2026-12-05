package com.example.hamkalaam

import android.os.Handler
import android.os.Looper
import androidx.camera.view.PreviewView
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Connects [NativeDetector] to Dart.
 *
 *   MethodChannel "hamkalaam/detector"        (Dart -> native, like the page's hk* calls)
 *     init                 -> load models; answer comes as a "ready" / "error" message
 *     start {facing}       -> hkStart('user' | 'environment')
 *     stop                 -> hkStop()
 *     continuous {on}      -> hkContinuous(on)  (finished signs come as "segment" messages)
 *     window {on}          -> hkWindow(on)      (off sends one "window" message)
 *     alive                -> true when the models are loaded (the page's "typeof hkStart")
 *     dispose              -> camera off + models closed
 *
 *   EventChannel "hamkalaam/detector_events"  (native -> Dart)
 *     every event is ONE JSON string, exactly like the page's Hamkalaam.postMessage.
 */
class DetectorPlugin(private val activity: FlutterActivity, engine: FlutterEngine) {
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private val pending = ArrayDeque<String>() // messages sent before Dart listens
    private var detector: NativeDetector? = null
    private var previewView: PreviewView? = null // the camera picture on screen, if any

    private val methods = MethodChannel(engine.dartExecutor.binaryMessenger, "hamkalaam/detector")
    private val events = EventChannel(engine.dartExecutor.binaryMessenger, "hamkalaam/detector_events")

    init {
        engine.platformViewsController.registry
            .registerViewFactory("hamkalaam/preview", PreviewFactory(this))
        events.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, s: EventChannel.EventSink) {
                sink = s
                while (pending.isNotEmpty()) s.success(pending.removeFirst())
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
        methods.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "init" -> { detector().init(); result.success(true) }
                    "start" -> {
                        detector().start(call.argument<String>("facing") ?: "user")
                        result.success(true)
                    }
                    "stop" -> { detector?.stop(); result.success(true) }
                    "continuous" -> {
                        detector().continuous(call.argument<Boolean>("on") == true)
                        result.success(true)
                    }
                    "window" -> {
                        detector().window(call.argument<Boolean>("on") == true)
                        result.success(true)
                    }
                    "alive" -> result.success(detector?.loaded == true)
                    "dispose" -> { dispose(); result.success(true) }
                    else -> result.notImplemented()
                }
            } catch (t: Throwable) {
                result.error("detector", t.message, null)
            }
        }
    }

    private fun detector(): NativeDetector =
        detector ?: NativeDetector(activity, activity, ::emit).also {
            detector = it
            it.setPreviewView(previewView)
        }

    /** Main thread (PreviewFactory). */
    fun previewCreated(v: PreviewView) {
        previewView = v
        detector?.setPreviewView(v)
    }

    /** Main thread (PreviewFactory). A newer view may already have replaced it. */
    fun previewDisposed(v: PreviewView) {
        if (previewView !== v) return
        previewView = null
        detector?.setPreviewView(null)
    }

    /** Any thread -> the Dart stream (on the main thread). */
    private fun emit(json: String) {
        main.post {
            val s = sink
            if (s != null) {
                s.success(json)
            } else {
                pending.addLast(json)
                while (pending.size > 50) pending.removeFirst()
            }
        }
    }

    fun dispose() {
        detector?.dispose()
        detector = null
    }

    fun detach() {
        dispose()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }
}
