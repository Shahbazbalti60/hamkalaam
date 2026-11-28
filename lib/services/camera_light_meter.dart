import 'dart:typed_data';

import 'package:camera/camera.dart';

/// Average brightness 0-255 of one camera picture, sampled on a 32 x 24 grid.
///
/// YUV / NV21 (Android): the Y (luma) plane is used directly. Y is the camera's
/// own 0.299 R + 0.587 G + 0.114 B, the same formula as the browser meter.
/// BGRA (iOS): the formula is applied to the colour values.
/// Returns null if the picture data is not usable.
double? averageLuma({
  required Uint8List bytes,
  required int width,
  required int height,
  required int bytesPerRow,
  int bytesPerPixel = 1,
  bool bgra = false,
  int gridW = 32,
  int gridH = 24,
}) {
  if (width <= 0 || height <= 0 || bytesPerRow <= 0 || bytes.isEmpty) {
    return null;
  }
  double sum = 0;
  int n = 0;
  for (int gy = 0; gy < gridH; gy++) {
    final y = ((gy + 0.5) * height / gridH).floor();
    for (int gx = 0; gx < gridW; gx++) {
      final x = ((gx + 0.5) * width / gridW).floor();
      final i = y * bytesPerRow + x * bytesPerPixel;
      if (bgra) {
        if (i + 2 >= bytes.length) continue;
        sum += 0.114 * bytes[i] + 0.587 * bytes[i + 1] + 0.299 * bytes[i + 2];
      } else {
        if (i >= bytes.length) continue;
        sum += bytes[i];
      }
      n++;
    }
  }
  return n == 0 ? null : sum / n;
}

/// Brightness of one [CameraImage], or null if its format is not supported.
double? lumaOfCameraImage(CameraImage image) {
  if (image.planes.isEmpty) return null;
  final p = image.planes.first;
  switch (image.format.group) {
    case ImageFormatGroup.yuv420:
    case ImageFormatGroup.nv21:
      return averageLuma(
        bytes: p.bytes,
        width: image.width,
        height: image.height,
        bytesPerRow: p.bytesPerRow,
        bytesPerPixel: p.bytesPerPixel ?? 1,
      );
    case ImageFormatGroup.bgra8888:
      return averageLuma(
        bytes: p.bytes,
        width: image.width,
        height: image.height,
        bytesPerRow: p.bytesPerRow,
        bytesPerPixel: 4,
        bgra: true,
      );
    default:
      return null;
  }
}

/// Light meter for the phone, fed by the camera plugin's picture stream.
///
/// Before a take: [start] streams pictures and measures one every 300 ms.
/// The screen calls [stop] before recording and [start] again after it, so
/// the camera runs only preview + video during a take ("paused"). Reading
/// pictures while recording turned the preview sideways on a test phone.
class CameraLightMeter {
  static const Duration interval = Duration(milliseconds: 300);
  static const Duration staleAfter = Duration(milliseconds: 1200);

  CameraController? _controller;
  DateTime? _lastMeasured;
  DateTime? _lastFrameAt;
  double? _value;
  bool _streaming = false;

  double _takeSum = 0;
  int _takeCount = 0;

  /// Latest brightness 0-255, or null before the first measurement.
  double? get value => _value;

  /// True if a picture arrived recently.
  bool get delivering =>
      _lastFrameAt != null &&
      DateTime.now().difference(_lastFrameAt!) < staleAfter;

  /// Average over the pictures received during the current take (null = none).
  double? get takeAverage => _takeCount > 0 ? _takeSum / _takeCount : null;
  int get takeSamples => _takeCount;

  void resetTake() {
    _takeSum = 0;
    _takeCount = 0;
  }

  /// Handles one picture (from the stream or from the recording).
  void onImage(CameraImage image, {bool duringTake = false}) {
    final now = DateTime.now();
    _lastFrameAt = now;
    if (_lastMeasured != null && now.difference(_lastMeasured!) < interval) {
      return;
    }
    _lastMeasured = now;
    final v = lumaOfCameraImage(image);
    if (v == null) return;
    _value = v;
    if (duringTake) {
      _takeSum += v;
      _takeCount++;
    }
  }

  /// Starts the picture stream (not while recording). Returns false if the
  /// camera cannot stream pictures.
  Future<bool> start(CameraController controller) async {
    _controller = controller;
    if (_streaming) return true;
    if (!controller.value.isInitialized ||
        controller.value.isRecordingVideo ||
        !controller.supportsImageStreaming()) {
      return false;
    }
    try {
      if (!controller.value.isStreamingImages) {
        await controller.startImageStream((img) => onImage(img));
      }
      _streaming = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Stops the picture stream (before recording or closing the camera).
  Future<void> stop() async {
    final c = _controller;
    _streaming = false;
    if (c == null) return;
    try {
      if (c.value.isInitialized &&
          c.value.isStreamingImages &&
          !c.value.isRecordingVideo) {
        await c.stopImageStream();
      }
    } catch (_) {}
  }

  /// Forgets the old value (e.g. after the camera was reopened).
  void clear() {
    _value = null;
    _lastFrameAt = null;
    _lastMeasured = null;
  }
}
