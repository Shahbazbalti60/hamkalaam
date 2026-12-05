// Development check for the native Android detector (checkpoints 1 and 2).
//
// NOT part of the app: it has its own main() and is only started with
//   flutter run -t lib/dev/native_detector_check.dart
// It talks to the native detector channels directly and shows what the
// "tick" messages carry. The real screens are not touched.

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _methods = MethodChannel('hamkalaam/detector');
const _events = EventChannel('hamkalaam/detector_events');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: _Check()));
}

class _Check extends StatefulWidget {
  const _Check();

  @override
  State<_Check> createState() => _CheckState();
}

class _CheckState extends State<_Check> {
  StreamSubscription<dynamic>? _sub;
  final List<String> _log = [];
  Map<String, dynamic>? _tick;
  int _ticks = 0;
  final Stopwatch _clock = Stopwatch()..start();
  ui.Image? _crop;
  String _cropFor = '';
  int _segments = 0;
  String _lastSegment = '-';
  String _lastWindow = '-';

  @override
  void initState() {
    super.initState();
    _sub = _events.receiveBroadcastStream().listen(_onEvent);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _methods.invokeMethod('stop');
    super.dispose();
  }

  void _add(String s) {
    debugPrint('[native check] $s');
    setState(() {
      _log.insert(0, s);
      if (_log.length > 12) _log.removeLast();
    });
  }

  void _onEvent(dynamic e) {
    final msg = jsonDecode(e as String) as Map<String, dynamic>;
    if (msg['type'] == 'tick') {
      _ticks++;
      _tick = msg;
      final crop = (msg['face'] as Map)['crop'] as String? ?? '';
      if (crop.isNotEmpty && crop != _cropFor) {
        _cropFor = crop;
        _showCrop(crop);
      }
      setState(() {});
    } else if (msg['type'] == 'segment') {
      _segments++;
      _lastSegment = _describe(msg['data']);
      _add('segment $_segments: $_lastSegment');
    } else if (msg['type'] == 'window') {
      _lastWindow = _describe(msg['data']);
      _add('window: $_lastWindow');
    } else {
      _add('${msg['type']}: ${msg['message'] ?? msg['where'] ?? ''}');
    }
  }

  /// A sign / window: 60 frames x 126 numbers, as the page sends it.
  String _describe(dynamic data) {
    if (data == null) return 'null (error)';
    final d = (data as Map).cast<String, dynamic>();
    final frames = (d['frames'] as List?) ?? const [];
    final widths = frames.map((f) => (f as List).length).toSet();
    return '${frames.length} frames x $widths numbers, hand frames ${d['handFrames']}, '
        'raw ${d['rawCount']}, ${d['durationMs']} ms';
  }

  /// 4096 grey bytes -> a 64 x 64 picture on screen.
  void _showCrop(String b64) {
    final grey = base64Decode(b64);
    if (grey.length != 4096) return;
    final rgba = Uint8List(4096 * 4);
    for (var i = 0; i < 4096; i++) {
      rgba[i * 4] = grey[i];
      rgba[i * 4 + 1] = grey[i];
      rgba[i * 4 + 2] = grey[i];
      rgba[i * 4 + 3] = 255;
    }
    ui.decodeImageFromPixels(rgba, 64, 64, ui.PixelFormat.rgba8888, (img) {
      if (mounted) setState(() => _crop = img);
    });
  }

  /// Camera permission, the same way MediaPipeService asks for it.
  Future<void> _permission() async {
    try {
      final cams = await availableCameras();
      final cc = CameraController(cams.first, ResolutionPreset.low, enableAudio: false);
      await cc.initialize();
      await cc.dispose();
      _add('camera permission OK');
    } catch (e) {
      _add('camera permission refused: $e');
    }
  }

  Future<void> _call(String m, [Map<String, dynamic>? args]) async {
    try {
      await _methods.invokeMethod(m, args);
    } catch (e) {
      _add('$m failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _tick;
    final hand = (t?['hand'] as Map?)?.cast<String, dynamic>() ?? {};
    final face = (t?['face'] as Map?)?.cast<String, dynamic>() ?? {};
    final lm = (hand['landmarks'] as List?) ?? const [];
    final pts = (face['points'] as List?) ?? const [];
    final crop = (face['crop'] as String?) ?? '';
    final secs = _clock.elapsedMilliseconds / 1000.0;
    String n(int i) => i < lm.length ? (lm[i] as num).toStringAsFixed(4) : '-';

    return Scaffold(
      appBar: AppBar(title: const Text('Native detector check (CP2)')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Wrap(spacing: 8, runSpacing: 8, children: [
            ElevatedButton(onPressed: _permission, child: const Text('1. Permission')),
            ElevatedButton(onPressed: () => _call('init'), child: const Text('2. Init')),
            ElevatedButton(
                onPressed: () => _call('start', {'facing': 'user'}),
                child: const Text('3. Start front')),
            ElevatedButton(
                onPressed: () => _call('start', {'facing': 'environment'}),
                child: const Text('Start back')),
            ElevatedButton(onPressed: () => _call('stop'), child: const Text('Stop')),
            ElevatedButton(
                onPressed: () => _call('continuous', {'on': true}),
                child: const Text('Continuous on')),
            ElevatedButton(
                onPressed: () => _call('continuous', {'on': false}),
                child: const Text('Continuous off')),
            ElevatedButton(
                onPressed: () => _call('window', {'on': true}),
                child: const Text('Window on')),
            ElevatedButton(
                onPressed: () => _call('window', {'on': false}),
                child: const Text('Window off')),
            ElevatedButton(
                onPressed: () async {
                  final a = await _methods.invokeMethod('alive');
                  _add('alive: $a');
                },
                child: const Text('Alive?')),
          ]),
          const SizedBox(height: 12),
          Text('ticks: $_ticks  (${(secs > 0 ? _ticks / secs : 0).toStringAsFixed(1)} per s since open)'),
          Text('hands: ${hand['handCount'] ?? '-'}   handDetected: ${hand['handDetected'] ?? '-'}'),
          Text('landmarks: ${lm.length} numbers (must be 126)'),
          Text('hand 1 wrist x,y,z: ${n(0)}, ${n(1)}, ${n(2)}'),
          Text('hand 2 wrist x,y,z: ${n(63)}, ${n(64)}, ${n(65)}'),
          Text('face: ${face['detected'] ?? '-'}   points: ${pts.length} (must be 136)'),
          Text('crop: ${crop.length} base64 chars (4096 bytes = 5464 chars)'),
          Text('status: ${t?['status'] ?? '-'}'),
          Text('signs received: $_segments'),
          Text('last sign: $_lastSegment'),
          Text('last window: $_lastWindow'),
          const SizedBox(height: 8),
          if (_crop != null)
            Row(children: [
              const Text('face crop: '),
              SizedBox(
                width: 128,
                height: 128,
                child: RawImage(image: _crop, fit: BoxFit.fill, filterQuality: FilterQuality.none),
              ),
            ]),
          const Divider(),
          const Text('Messages (newest first):', style: TextStyle(fontWeight: FontWeight.bold)),
          for (final l in _log) Text(l, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}
