import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hamkalaam/services/camera_light_meter.dart';

Uint8List _plane(int width, int height, int stride, int Function(int x, int y) v) {
  final b = Uint8List(stride * height);
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      b[y * stride + x] = v(x, y);
    }
    for (int x = width; x < stride; x++) {
      b[y * stride + x] = 255; // row padding must be ignored
    }
  }
  return b;
}

void main() {
  test('flat Y plane gives its own value', () {
    for (final level in [0, 16, 80, 128, 200, 255]) {
      final b = _plane(640, 480, 640, (_, _) => level);
      expect(averageLuma(bytes: b, width: 640, height: 480, bytesPerRow: 640),
          closeTo(level.toDouble(), 1e-9));
    }
  });

  test('row padding (stride > width) is ignored', () {
    final b = _plane(720, 480, 768, (_, _) => 50);
    expect(averageLuma(bytes: b, width: 720, height: 480, bytesPerRow: 768),
        closeTo(50, 1e-9));
  });

  test('half dark, half bright averages to the middle', () {
    final b = _plane(640, 480, 640, (x, _) => x < 320 ? 0 : 200);
    expect(averageLuma(bytes: b, width: 640, height: 480, bytesPerRow: 640),
        closeTo(100, 1e-9));
  });

  test('BGRA uses 0.299 R + 0.587 G + 0.114 B', () {
    const w = 64, h = 48;
    final b = Uint8List(w * h * 4);
    for (int i = 0; i < w * h; i++) {
      b[i * 4] = 10; // B
      b[i * 4 + 1] = 100; // G
      b[i * 4 + 2] = 200; // R
      b[i * 4 + 3] = 255;
    }
    expect(
        averageLuma(
            bytes: b, width: w, height: h, bytesPerRow: w * 4, bytesPerPixel: 4, bgra: true),
        closeTo(0.299 * 200 + 0.587 * 100 + 0.114 * 10, 1e-9));
  });

  test('unusable data gives null', () {
    expect(averageLuma(bytes: Uint8List(0), width: 640, height: 480, bytesPerRow: 640), isNull);
    expect(averageLuma(bytes: Uint8List(10), width: 0, height: 480, bytesPerRow: 640), isNull);
  });

  test('meter: not delivering before any picture, take average empty', () {
    final m = CameraLightMeter();
    expect(m.delivering, isFalse);
    expect(m.value, isNull);
    expect(m.takeAverage, isNull);
  });
}
