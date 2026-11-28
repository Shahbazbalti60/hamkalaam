import 'dart:convert';

/// Builds the landmark JSON of one dataset take (schema 1) and small helpers
/// for the Record Samples screen. No Flutter imports, so it is unit-testable.
///
/// The server (app/sample_landmarks.py) checks this JSON, recounts the frames
/// and computes the quality flags itself.

const int kSampleSchema = 1;

/// The app's hand detector (web/mediapipe_bridge.js init()): same for live
/// recognition and the dataset analysis.
const String kDetectorText =
    'tasks-vision 0.10.20 hand_landmarker f16/1 VIDEO 2 hands';

/// True if the analysis can be saved (it ran and found at least one frame).
bool analysisUsable(Map<String, dynamic> a) {
  final frames = a['frames'];
  return a['ok'] == true && frames is List && frames.isNotEmpty;
}

/// The JSON text that is uploaded for one take. Throws if it cannot be built
/// (for example an invalid number), so the caller can show an error.
String buildSamplePayload({
  required Map<String, dynamic> analysis,
  required double minLight,
  required double maxLight,
  required DateTime recordedAt,
  String? device,
  String camera = 'front',
  double? lightMeterBefore,
  int? requestedFps,
  int? stopwatchMs,
}) {
  final a = Map<String, dynamic>.from(analysis)
    ..remove('ok')
    ..remove('error');
  // how long the phone needed (kept apart from the analysis numbers)
  final timing = <String, dynamic>{
    'sendMs': a.remove('sendMs'),
    'totalMs': a.remove('totalMs'),
    'pageMs': a.remove('pageMs'),
    'analysisMs': a['analysisMs'],
  };
  return jsonEncode({
    'schema': kSampleSchema,
    'app': {
      'device': device,
      'camera': camera,
      'detector': kDetectorText,
      'limits': {'min': minLight, 'max': maxLight},
      'light_meter_before': lightMeterBefore,
      'requested_fps': requestedFps,
      'recorded_at': recordedAt.toUtc().toIso8601String(),
      'stopwatch_ms': stopwatchMs,
      'analysis_timing': timing,
      'video_stored': false,
    },
    'analysis': a,
  });
}

/// "3 s left" during a take of at most [maxMs].
String secondsLeftText(int elapsedMs, int maxMs) {
  final left = ((maxMs - elapsedMs) / 1000).ceil();
  return '${left < 0 ? 0 : left} s left';
}

/// Short, readable names of the server's quality flags.
const Map<String, String> kFlagLabels = {
  'dark': 'too dark',
  'bright': 'too bright',
  'no_sign': 'no sign found',
  'few_hand_frames': 'few hand frames',
  'many_no_hand': 'hand often missing',
  'hand_at_edge': 'hand at edge',
  'cut_at_limit': 'sign over 3.5 s',
  'multiple_signs': 'more than one sign',
  'low_fps': 'low fps',
  'dropped_frames': 'frames lost',
};

String flagLabel(String flag) => kFlagLabels[flag] ?? flag;
