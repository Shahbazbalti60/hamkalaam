import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hamkalaam/services/sample_payload.dart';

/// A small analysis result shaped like mp.analyseVideo() returns it.
Map<String, dynamic> fakeAnalysis({int n = 90, int handFrom = 10, int handTo = 80}) {
  final frames = <Map<String, dynamic>>[];
  for (int i = 0; i < n; i++) {
    final on = i >= handFrom && i < handTo;
    frames.add({
      't': (i * 1000 / 30 * 10).round() / 10,
      'h': on ? 1 : 0,
      'f': List<double>.generate(126, (k) => on && k < 63 ? 0.5 + (k % 3) * 0.01 : 0.0),
    });
  }
  final handT = frames.where((f) => f['h'] == 1).map((f) => f['t'] as num).toList();
  return {
    'ok': true,
    'analysisMs': 12000,
    'rate': 0.25,
    'delegate': null,
    'videoWidth': 480,
    'videoHeight': 720,
    'aspectRef': 1.5,
    'kx': 0.4444,
    'durationMs': 3000,
    'frameCount': n,
    'dropped': 31,
    'errors': 0,
    'fps': 29.9,
    'light': {'avg': 140.2, 'min': 120.0, 'max': 160.0},
    'handFrames': handTo - handFrom,
    'twoHandFrames': 0,
    'segments': [
      {'startT': handT.first, 'endT': handT.last, 'durationMs': 2300, 'rawCount': 70, 'rawHandFrames': 70, 'handFrames': 60, 'cutAtLimit': false}
    ],
    'discarded': 0,
    'best': {
      'frames': List.generate(60, (_) => frames[handFrom]['f']),
      'handFrames': 60,
      'rawCount': 70,
      'durationMs': 2300,
      'rawHandFrames': 70,
      'startT': handT.first,
      'endT': handT.last,
      'cutAtLimit': false,
    },
    'frames': frames,
    'pageMs': 12100,
    'sendMs': 400,
    'totalMs': 12600,
  };
}

void main() {
  test('payload: schema 1, app part, analysis without timing and ok', () {
    final text = buildSamplePayload(
      analysis: fakeAnalysis(),
      minLight: 80,
      maxLight: 200,
      recordedAt: DateTime.utc(2026, 11, 28, 18, 0),
      device: 'Android 14; SM-A145F',
      lightMeterBefore: 131.6,
      requestedFps: 30,
      stopwatchMs: 3120,
    );
    final p = jsonDecode(text) as Map<String, dynamic>;
    expect(p['schema'], 1);
    final app = p['app'] as Map<String, dynamic>;
    expect(app['device'], 'Android 14; SM-A145F');
    expect(app['camera'], 'front');
    expect(app['limits'], {'min': 80.0, 'max': 200.0});
    expect(app['requested_fps'], 30);
    expect(app['video_stored'], false);
    expect(app['recorded_at'], '2026-11-28T18:00:00.000Z');
    expect((app['detector'] as String).length, lessThanOrEqualTo(100));
    expect((app['analysis_timing'] as Map)['totalMs'], 12600);
    final a = p['analysis'] as Map<String, dynamic>;
    expect(a.containsKey('ok'), isFalse);
    expect(a.containsKey('sendMs'), isFalse);
    expect(a.containsKey('totalMs'), isFalse);
    expect((a['frames'] as List).length, 90); // EVERY frame
    expect(((a['best'] as Map)['frames'] as List).length, 60);
    expect(a['dropped'], 31);
    expect(a['rate'], 0.25);

    // also give the JSON to the server-side check (run by hand, see the notes)
    final out = Platform.environment['HK_PAYLOAD_OUT'];
    if (out != null && out.isNotEmpty) File(out).writeAsStringSync(text);
  });

  test('the analysis map passed in is not changed', () {
    final a = fakeAnalysis();
    buildSamplePayload(analysis: a, minLight: 80, maxLight: 200, recordedAt: DateTime.now());
    expect(a['ok'], true);
    expect(a['sendMs'], 400);
  });

  test('invalid numbers cannot be sent', () {
    final a = fakeAnalysis()..['fps'] = double.nan;
    expect(
        () => buildSamplePayload(analysis: a, minLight: 80, maxLight: 200, recordedAt: DateTime.now()),
        throwsA(anything));
  });

  test('analysisUsable', () {
    expect(analysisUsable(fakeAnalysis()), isTrue);
    expect(analysisUsable({'ok': false, 'error': 'x'}), isFalse);
    expect(analysisUsable({'ok': true, 'frames': []}), isFalse);
    expect(analysisUsable({'ok': true}), isFalse);
  });

  test('countdown text', () {
    expect(secondsLeftText(0, 5000), '5 s left');
    expect(secondsLeftText(1200, 5000), '4 s left');
    expect(secondsLeftText(4999, 5000), '1 s left');
    expect(secondsLeftText(5000, 5000), '0 s left');
    expect(secondsLeftText(5600, 5000), '0 s left');
  });

  test('every server flag has a readable name', () {
    const serverFlags = [
      'dark', 'bright', 'no_sign', 'few_hand_frames', 'many_no_hand',
      'hand_at_edge', 'cut_at_limit', 'multiple_signs', 'low_fps', 'dropped_frames',
    ];
    for (final f in serverFlags) {
      expect(kFlagLabels.containsKey(f), isTrue, reason: f);
    }
    expect(flagLabel('something_new'), 'something_new');
  });
}
