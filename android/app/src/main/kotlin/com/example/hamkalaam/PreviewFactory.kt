package com.example.hamkalaam

import android.content.Context
import android.view.View
import androidx.camera.view.PreviewView
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * The camera picture for Dart's AndroidView(viewType: "hamkalaam/preview").
 * A CameraX PreviewView: it mirrors the front camera by itself (like the
 * WebView's CSS scaleX(-1)) and fills its box (like object-fit: cover).
 * TextureView mode (COMPATIBLE), so Flutter can draw over it.
 */
class PreviewFactory(private val plugin: DetectorPlugin) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val view = PreviewView(context).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
        plugin.previewCreated(view)
        return object : PlatformView {
            override fun getView(): View = view
            override fun dispose() = plugin.previewDisposed(view)
        }
    }
}
