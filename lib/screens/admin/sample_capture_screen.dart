import 'dart:async';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../services/auth_service.dart';
import '../../services/camera_helper.dart';
import '../../services/camera_light_meter.dart';
import '../../services/dataset_service.dart';
import '../../services/mediapipe_service.dart';
import '../../services/sample_payload.dart';
import '../../services/take_files.dart';
import '../../services/video_analyser.dart';

/// Records dataset samples for ONE word.
///
/// Each take: tap the red button, sign the word once (2-3 s), tap again
/// (or it stops by itself after 5 s). The phone then finds the hand
/// landmarks in the take with the app's own detector, uploads ONLY the
/// landmarks (every frame + the chosen 60-frame sign) and deletes the video.
/// No video is ever uploaded or kept. Every take is saved: problems are
/// warnings (quality flags from the server), never a reason to refuse it.
class SampleCaptureScreen extends StatefulWidget {
  final int wordId;
  final String urduWord;
  final String gloss;
  final int initialSampleCount;

  const SampleCaptureScreen({
    super.key,
    required this.wordId,
    required this.urduWord,
    required this.gloss,
    required this.initialSampleCount,
  });

  @override
  State<SampleCaptureScreen> createState() => _SampleCaptureScreenState();
}

/// A take whose video is still on the phone (not uploaded yet).
class _Take {
  final String path;
  final int stopwatchMs;
  final double? lightBefore;
  final DateTime recordedAt;
  String? payload; // landmark JSON, once analysed
  String? error; // why it is not uploaded (shown with Retry / Discard)

  _Take(this.path, this.stopwatchMs, this.lightBefore, this.recordedAt);
}

class _SampleCaptureScreenState extends State<SampleCaptureScreen> {
  static const int _targetSamples = 50;
  static const int _maxMs = 5000; // a take stops by itself after 5 s
  static const int _longSignMs = 3500; // the segmenter cuts a sign here
  static const double _minSeconds = 0.8;
  static const int _wantedFps = 30;

  final DatasetService _datasetService = DatasetService();

  CameraController? _controller;
  String? _cameraError;
  bool _initializing = true;
  String _cameraStatus = 'Starting camera...';
  int? _requestedFps; // 30, or null if the camera did not accept it

  bool _isRecording = false;
  bool _isAnalysing = false;
  bool _isUploading = false;
  DateTime? _startedAt;
  int _elapsedMs = 0;
  Timer? _tick;

  _Take? _pending; // a take that is not uploaded yet
  final Set<String> _takePaths = {}; // every take file of this screen
  String? _takeDir;

  late int _sampleCount = widget.initialSampleCount;
  int _savedThisSession = 0;

  // --- lighting check (SRDS FR-15): a warning, never a block ---
  // Brightness is 0-255 (0.299R + 0.587G + 0.114B). Both limits are adjustable.
  // Browser: the MediaPipe light meter. Phone: the camera picture stream,
  // before a take only (it is paused while recording). The light saved with a
  // sample is measured from the take's own frames during the analysis.
  static const double _defaultMinLight = 80;
  static const double _defaultMaxLight = 200;
  static const double _minLightLow = 20, _minLightHigh = 180;
  static const double _maxLightLow = 150, _maxLightHigh = 250;
  static const String _prefKeyMin = 'light_threshold';
  static const String _prefKeyMax = 'light_max_threshold';
  final MediaPipeService? _webMeter = kIsWeb ? MediaPipeService() : null;
  final CameraLightMeter _phoneMeter = CameraLightMeter();
  Timer? _lightTimer;
  double? _brightness; // null = no current value (no meter, or paused)
  bool _lightPaused = false; // phone delivers no pictures while recording
  double _minLight = _defaultMinLight;
  double _maxLight = _defaultMaxLight;

  // --- hand landmarks: the app's detector runs on the recorded take ---
  static const String _prefKeyRate = 'analysis_rate';
  final VideoAnalyser? _analyser = kIsWeb ? null : VideoAnalyser();
  double _analysisRate = 0.25; // video playback speed during the analysis
  String? _analysisText;

  bool get _tooDark => _brightness != null && _brightness! < _minLight;
  bool get _tooBright => _brightness != null && _brightness! > _maxLight;
  bool get _badLight => _tooDark || _tooBright;
  bool get _busy => _isRecording || _isAnalysing || _isUploading;

  @override
  void initState() {
    super.initState();
    // The detector needs an upright picture: portrait only on this screen.
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _loadSettings();
    _initCamera();
    _analyser?.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _lightTimer?.cancel();
    _webMeter?.stopLightMeter();
    _webMeter?.dispose();
    _closeCamera(_controller);
    _controller = null;
    _analyser?.dispose();
    _deleteAllTakes();
    SystemChrome.setPreferredOrientations([]); // back to the system default
    super.dispose();
  }

  /// Screen closes: no take video may stay on the phone.
  void _deleteAllTakes() {
    final paths = Set<String>.of(_takePaths);
    final dir = _takeDir;
    () async {
      for (final p in paths) {
        await deleteTakeFile(p);
      }
      if (dir != null) await sweepTakeLeftovers(dir);
    }();
  }

  /// Stops the picture stream first (dispose() does not), then closes.
  Future<void> _closeCamera(CameraController? c) async {
    if (c == null) return;
    await _phoneMeter.stop();
    try {
      await c.dispose();
    } catch (_) {}
  }

  Future<void> _loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final min = prefs.getDouble(_prefKeyMin);
      final max = prefs.getDouble(_prefKeyMax);
      final rate = prefs.getDouble(_prefKeyRate);
      if (!mounted) return;
      setState(() {
        if (rate != null && const [0.25, 0.5, 1.0].contains(rate)) {
          _analysisRate = rate;
        }
        if (min != null) _minLight = min.clamp(_minLightLow, _minLightHigh);
        if (max != null) _maxLight = max.clamp(_maxLightLow, _maxLightHigh);
      });
    } catch (_) {}
  }

  Future<void> _saveSettings(double min, double max, double rate) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_prefKeyMin, min);
      await prefs.setDouble(_prefKeyMax, max);
      await prefs.setDouble(_prefKeyRate, rate);
    } catch (_) {}
  }

  /// Starts the brightness meter once the camera is up.
  Future<void> _startLightMeter() async {
    final bool ok;
    if (kIsWeb) {
      ok = await _webMeter!.startLightMeter();
    } else {
      final c = _controller;
      ok = c != null && await _phoneMeter.start(c);
    }
    if (!ok || !mounted) return;
    _lightTimer?.cancel();
    _lightTimer = Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (!mounted) return;
      double? b;
      bool paused = false;
      if (kIsWeb) {
        b = _webMeter!.brightness;
      } else if (_isRecording) {
        paused = true; // phone: no pictures are read during a take
      } else if (_phoneMeter.delivering) {
        b = _phoneMeter.value;
      }
      if (b != _brightness || paused != _lightPaused) {
        setState(() {
          _brightness = b;
          _lightPaused = paused;
        });
      }
    });
  }

  void _showLightSettings() {
    double min = _minLight;
    double max = _maxLight;
    double rate = _analysisRate;
    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final valid = min < max;
          return AlertDialog(
            title: const Text('Light and analysis'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Current picture brightness: '
                    '${_lightPaused ? "paused while recording" : _brightness == null ? "not available" : _brightness!.round()}'
                    ' / 255',
                  ),
                  const SizedBox(height: 12),
                  Text('Too dark below: ${min.round()}',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  Slider(
                    value: min,
                    min: _minLightLow,
                    max: _minLightHigh,
                    divisions: 32,
                    label: min.round().toString(),
                    onChanged: (v) => setDialogState(() => min = v),
                  ),
                  Text('Too bright above: ${max.round()}',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  Slider(
                    value: max,
                    min: _maxLightLow,
                    max: _maxLightHigh,
                    divisions: 20,
                    label: max.round().toString(),
                    onChanged: (v) => setDialogState(() => max = v),
                  ),
                  if (!valid)
                    const Text('"Too dark" must be lower than "too bright".',
                        style: TextStyle(fontSize: 12, color: Colors.red)),
                  const Text(
                    'Defaults are 80 and 200. Outside these limits you get a '
                    'warning (recording is not blocked) and the sample is '
                    'flagged.',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  if (_analyser != null) ...[
                    const SizedBox(height: 12),
                    const Text('Analysis speed',
                        style: TextStyle(fontWeight: FontWeight.w600)),
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final r in const [0.25, 0.5, 1.0])
                          ChoiceChip(
                            label: Text('${r}x'),
                            selected: rate == r,
                            onSelected: (_) => setDialogState(() => rate = r),
                          ),
                      ],
                    ),
                    const Text(
                      '0.25x is slower but loses fewer frames (default).',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => setDialogState(() {
                  min = _defaultMinLight;
                  max = _defaultMaxLight;
                  rate = 0.25;
                }),
                child: const Text('Reset'),
              ),
              ElevatedButton(
                onPressed: valid
                    ? () {
                        setState(() {
                          _minLight = min;
                          _maxLight = max;
                          _analysisRate = rate;
                        });
                        _saveSettings(min, max, rate);
                        Navigator.pop(context);
                      }
                    : null,
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
  }

  String? get _token =>
      Provider.of<AuthService>(context, listen: false).accessToken;

  // ───────────────────────── camera ─────────────────────────

  Future<void> _initCamera() async {
    setState(() {
      _initializing = true;
      _cameraError = null;
      _cameraStatus = 'Starting camera...';
    });

    if (_controller != null) {
      final old = _controller;
      _controller = null;
      await _closeCamera(old);
      _phoneMeter.clear();
    }

    Future<CameraController?> open(int? fps) => CameraHelper.openFrontCamera(
          // Phone: YUV pictures so the light meter can read the Y (luma) plane.
          imageFormatGroup: kIsWeb ? null : ImageFormatGroup.yuv420,
          fps: fps,
          onAttempt: (attempt, max) {
            if (!mounted) return;
            setState(() {
              _cameraStatus = attempt == 1
                  ? 'Starting camera...'
                  : 'Camera is waking up... (try $attempt of $max)';
            });
          },
          isCancelled: () => !mounted,
        );

    try {
      CameraController? controller;
      int? fps = kIsWeb ? null : _wantedFps;
      try {
        controller = await open(fps);
      } on NoCameraException {
        rethrow;
      } catch (e) {
        // The camera did not accept 30 fps: open it with its own choice.
        if (fps == null) rethrow;
        debugPrint('[record] camera refused $fps fps ($e) - opening without it');
        fps = null;
        controller = await open(null);
      }

      if (controller == null) return;
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _controller = controller;
        _requestedFps = fps;
        _initializing = false;
      });
      _startLightMeter();
    } on NoCameraException {
      if (!mounted) return;
      setState(() {
        _cameraError = 'No camera found on this device.';
        _initializing = false;
      });
    } catch (e) {
      if (!mounted) return;
      final text = e.toString();
      setState(() {
        _cameraError = text.contains('NotAllowed') || text.contains('AccessDenied')
            ? 'Camera access was denied. Allow camera permission and retry.'
            : 'Could not start the camera. Please try again.';
        _initializing = false;
      });
    }
  }

  // ───────────────────────── recording ─────────────────────────

  void _snack(String text,
      {Color color = const Color(0xFF1F3864),
      Duration duration = const Duration(seconds: 4)}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          content: Text(text), backgroundColor: color, duration: duration));
  }

  Future<void> _toggleRecording() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized || _isAnalysing || _isUploading) {
      return;
    }

    if (_isRecording) {
      await _stopTake();
      return;
    }
    if (kIsWeb || _analyser == null) {
      _snack('Recording dataset samples needs the phone app '
          '(the hand analysis runs on the phone).', color: Colors.orange[800]!);
      return;
    }
    if (_pending != null) {
      _snack('The last take is not uploaded yet: Retry or Discard it first.',
          color: Colors.orange[800]!);
      return;
    }
    // Bad light is only a warning (the banner); the take is flagged.

    final lightBefore = _brightness;
    try {
      // The meter's picture stream stops for the take, so the camera runs
      // only preview + video. Reading pictures during the take made some
      // phones turn the preview sideways and change how the video is stored.
      await _phoneMeter.stop();
      await c.startVideoRecording();
    } catch (e) {
      _phoneMeter.start(c);
      _snack('Could not start recording. Please try again.', color: Colors.red);
      return;
    }

    _startedAt = DateTime.now();
    _takeLightBefore = lightBefore;
    _tick = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted || _startedAt == null) return;
      final ms = DateTime.now().difference(_startedAt!).inMilliseconds;
      setState(() => _elapsedMs = ms);
      if (ms >= _maxMs && _isRecording) {
        _stopTake(); // auto-stop at 5 s
      }
    });
    setState(() {
      _isRecording = true;
      _elapsedMs = 0;
    });
  }

  double? _takeLightBefore;

  Future<void> _stopTake() async {
    final c = _controller;
    if (c == null || !_isRecording) return;
    _tick?.cancel();
    final startedAt = _startedAt ?? DateTime.now();
    final stopwatchMs = DateTime.now().difference(startedAt).inMilliseconds;

    XFile file;
    try {
      file = await c.stopVideoRecording();
    } catch (e) {
      if (mounted) setState(() => _isRecording = false);
      _phoneMeter.start(c);
      _snack('Recording failed. Please try again.', color: Colors.red);
      return;
    }
    _phoneMeter.start(c); // meter back on for the next take
    _takePaths.add(file.path);
    _takeDir ??= takeFolder(file.path);

    if (!mounted) return;
    setState(() {
      _isRecording = false;
      _lightPaused = false;
    });

    if (stopwatchMs < _minSeconds * 1000) {
      await _forgetTake(file.path);
      _snack('Too short — sign once more, a little longer.',
          color: Colors.orange[800]!);
      return;
    }
    _pending = _Take(file.path, stopwatchMs, _takeLightBefore, startedAt);
    await _processPending();
  }

  Future<void> _forgetTake(String path) async {
    await deleteTakeFile(path);
    _takePaths.remove(path);
  }

  /// Analyse (if not done yet) and upload the pending take. On success the
  /// video is deleted; on failure the take stays for Retry / Discard.
  Future<void> _processPending() async {
    final take = _pending;
    final analyser = _analyser;
    if (take == null || analyser == null) return;
    setState(() => take.error = null);

    if (take.payload == null) {
      setState(() {
        _isAnalysing = true;
        _analysisText = analyser.ready
            ? 'Finding the hands in the take (${_analysisRate}x)...'
            : 'Loading the hand detector, then analysing...';
      });
      Map<String, dynamic> a;
      int bytesLength = 0;
      try {
        final bytes = await XFile(take.path).readAsBytes();
        bytesLength = bytes.length;
        if (!analyser.ready) await analyser.load();
        a = await analyser.analyse(bytes, mime: 'video/mp4', rate: _analysisRate);
      } catch (e) {
        a = {'ok': false, 'error': 'the take could not be read ($e)'};
      }
      if (!mounted) return;
      final summary = _formatAnalysis(a, bytesLength);
      debugPrint('[analysis] ${summary.replaceAll('\n', ' | ')}');
      String? payload;
      String? error;
      if (!analysisUsable(a)) {
        error = 'Hand analysis failed: ${a['error'] ?? 'no frames'}';
      } else {
        try {
          payload = buildSamplePayload(
            analysis: a,
            minLight: _minLight,
            maxLight: _maxLight,
            recordedAt: take.recordedAt,
            device: analyser.device,
            lightMeterBefore: take.lightBefore,
            requestedFps: _requestedFps,
            stopwatchMs: take.stopwatchMs,
          );
        } catch (e) {
          error = 'Could not build the landmark file ($e)';
        }
      }
      setState(() {
        _isAnalysing = false;
        _analysisText = summary;
        take.payload = payload;
        take.error = error;
      });
      if (payload == null) return;
    }

    final token = _token;
    if (token == null) {
      setState(() => take.error = 'Not logged in.');
      return;
    }
    setState(() => _isUploading = true);
    final r = await _datasetService.uploadLandmarks(
      token: token,
      wordId: widget.wordId,
      landmarksJson: take.payload!,
      durationSeconds: take.stopwatchMs / 1000.0,
      lightingLevel: take.lightBefore,
    );
    if (!mounted) return;
    if (r['success'] == true) {
      await _forgetTake(take.path); // the video never stays on the phone
      setState(() {
        _isUploading = false;
        _pending = null;
        _sampleCount = r['sample_count'] as int;
        _savedThisSession++;
      });
      _showUploadResult(r);
    } else {
      setState(() {
        _isUploading = false;
        take.error = 'Upload failed: ${r['message'] ?? 'unknown error'}';
      });
    }
  }

  Future<void> _discardPending() async {
    final take = _pending;
    if (take == null) return;
    await _forgetTake(take.path);
    if (mounted) setState(() => _pending = null);
  }

  /// Leaving with a take that is not uploaded: ask first.
  Future<void> _onLeaveRequest() async {
    if (_busy) {
      _snack('Please wait until the take is analysed and saved.');
      return;
    }
    if (_pending == null) {
      if (mounted) Navigator.pop(context);
      return;
    }
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Take not uploaded'),
        content: const Text('This take is not uploaded. Leave anyway?\n'
            'The take will be deleted.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Stay')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Leave', style: TextStyle(color: Colors.red))),
        ],
      ),
    );
    if (leave == true && mounted) {
      await _discardPending();
      if (mounted) Navigator.pop(context);
    }
  }

  /// Result panel after each analysis: what the phone found and how long it took.
  String _formatAnalysis(Map<String, dynamic> a, int videoBytes) {
    double? n(Object? v) => v is num ? v.toDouble() : null;
    String s(Object? ms) =>
        n(ms) == null ? '?' : (n(ms)! / 1000).toStringAsFixed(1);
    if (a['ok'] != true) {
      return 'Analysis failed: ${a['error']} (after ${s(a['totalMs'])} s)';
    }
    final segs = (a['segments'] as List? ?? []).cast<Map>();
    final best = a['best'] as Map?;
    final light = a['light'] as Map?;
    final fps = n(a['fps']);
    final frames = n(a['frameCount']) ?? 0;
    final dropped = n(a['dropped']) ?? 0;
    final lostPct = frames + dropped > 0 ? 100 * dropped / (frames + dropped) : 0;
    return [
      'Analysis ${a['rate']}x: ${s(a['totalMs'])} s for a ${s(a['durationMs'])} s take '
          '(${(videoBytes / 1024 / 1024).toStringAsFixed(1)} MB, deleted after upload)',
      'Frames ${frames.round()} · lost ${dropped.round()} (${lostPct.round()} %) · '
          '${fps == null ? '?' : fps.toStringAsFixed(1)} fps · '
          'hand frames ${a['handFrames']} · signs ${segs.length}',
      best == null
          ? 'No sign found'
          : 'Sign ${s(best['durationMs'])} s · ${best['rawCount']} frames '
              '(${best['rawHandFrames']} with hand)'
              '${best['cutAtLimit'] == true ? ' · cut at 3.5 s' : ''}',
      if (light != null && n(light['avg']) != null)
        'Light ${n(light['avg'])!.round()} '
            '(${n(light['min'])?.round()}-${n(light['max'])?.round()})',
    ].join('\n');
  }

  /// "Sample 7 saved ✓ · sign 2.6 s · 78 frames (74 with hand) · 29.8 fps"
  /// plus the server's quality flags (orange when there are any).
  void _showUploadResult(Map<String, dynamic> r) {
    final flags = (r['flags'] as List?)?.cast<String>() ?? const <String>[];
    final signMs = r['sign_ms'] as int?;
    final fps = r['fps'] as double?;
    final parts = <String>[
      'Sample $_sampleCount saved ✓',
      if (signMs != null) 'sign ${(signMs / 1000).toStringAsFixed(1)} s',
      if (r['sign_frames'] != null) '${r['sign_frames']} frames',
      if (r['hand_frames'] != null) 'hands in ${r['hand_frames']}/${r['frame_count']}',
      if (fps != null) '${fps.toStringAsFixed(1)} fps',
    ];
    var text = parts.join(' · ');
    if (flags.isNotEmpty) {
      text += '\n⚠ ${flags.map(flagLabel).join(', ')}';
    }
    _snack(text,
        color: flags.isEmpty ? Colors.green[700]! : Colors.orange[800]!,
        duration: const Duration(seconds: 6));
  }

  // ───────────────────────── UI ─────────────────────────

  String get _lightLabel {
    if (_lightPaused) return 'Light: paused while recording';
    if (_brightness == null) return 'Light: n/a';
    return 'Light ${_brightness!.round()} '
        '(${_minLight.round()}-${_maxLight.round()})';
  }

  String get _statusText {
    if (_isAnalysing) return 'Finding the hands in the take...';
    if (_isUploading) return 'Saving the landmarks...';
    if (_isRecording) {
      final s = (_elapsedMs / 1000).toStringAsFixed(1);
      return 'REC $s s · ${secondsLeftText(_elapsedMs, _maxMs)}';
    }
    if (_pending != null) return 'The last take is not uploaded';
    if (kIsWeb) return 'Recording samples needs the phone app';
    return 'Tap the red button, sign once (2-3 s), tap again to stop';
  }

  @override
  Widget build(BuildContext context) {
    final progress = (_sampleCount / _targetSamples).clamp(0.0, 1.0);
    final done = _sampleCount >= _targetSamples;
    final canTap = _controller != null && !_isAnalysing && !_isUploading;

    return PopScope(
      canPop: !_busy && _pending == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onLeaveRequest();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: const Text('Record Samples',
              style: TextStyle(fontWeight: FontWeight.bold)),
        ),
        body: Column(
          children: [
            // Word + progress header
            Container(
              width: double.infinity,
              color: const Color(0xFF1F3864),
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        widget.urduWord,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 28,
                            fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '(${widget.gloss})',
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 15),
                        ),
                      ),
                      Text(
                        '$_sampleCount / $_targetSamples',
                        style: TextStyle(
                          color: done ? Colors.greenAccent : Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 6,
                      backgroundColor: Colors.white24,
                      valueColor: AlwaysStoppedAnimation<Color>(
                          done ? Colors.greenAccent : Colors.white),
                    ),
                  ),
                ],
              ),
            ),

            // Lighting warning (SRDS FR-15) - a warning only
            if (_badLight)
              Container(
                width: double.infinity,
                color: Colors.amber[700],
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(
                  _tooDark
                      ? 'Too dark (now ${_brightness!.round()}, '
                          'want at least ${_minLight.round()}). You can record, '
                          'but the sample will be flagged.'
                      : 'Too bright (now ${_brightness!.round()}, '
                          'max ${_maxLight.round()}). Avoid a window or lamp '
                          'behind you. You can record, but the sample will be flagged.',
                  style: const TextStyle(
                      color: Colors.black, fontWeight: FontWeight.w600),
                ),
              ),

            // Camera area
            Expanded(child: _buildCameraArea()),

            // Analysis result of the last take
            if (_analysisText != null)
              Container(
                width: double.infinity,
                color: const Color(0xFF14213D),
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Text(
                  _analysisText!,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 11.5, height: 1.35),
                ),
              ),

            // A take that is not uploaded: Retry / Discard
            if (_pending?.error != null && !_busy)
              Container(
                width: double.infinity,
                color: Colors.red[900],
                padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(_pending!.error!,
                          style: const TextStyle(color: Colors.white, fontSize: 12.5)),
                    ),
                    TextButton(
                      onPressed: _processPending,
                      child: const Text('Retry',
                          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                    TextButton(
                      onPressed: _discardPending,
                      child: const Text('Discard',
                          style: TextStyle(color: Colors.white70)),
                    ),
                  ],
                ),
              ),

            // Controls
            Container(
              width: double.infinity,
              color: Colors.black,
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _statusText,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: _isRecording && _elapsedMs > _longSignMs
                            ? Colors.orangeAccent
                            : Colors.white70,
                        fontSize: 13,
                        fontWeight: _isRecording ? FontWeight.bold : FontWeight.normal),
                  ),
                  const SizedBox(height: 6),
                  // countdown bar (orange after 3.5 s: the sign would be cut there)
                  SizedBox(
                    height: 5,
                    child: _isRecording
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: LinearProgressIndicator(
                              value: (_elapsedMs / _maxMs).clamp(0.0, 1.0),
                              backgroundColor: Colors.white12,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                  _elapsedMs > _longSignMs
                                      ? Colors.orange
                                      : Colors.redAccent),
                            ),
                          )
                        : null,
                  ),
                  const SizedBox(height: 10),
                  GestureDetector(
                    onTap: canTap ? _toggleRecording : null,
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                            color: (_pending != null && !_isRecording)
                                ? Colors.white24
                                : Colors.white,
                            width: 4),
                      ),
                      child: Center(
                        child: (_isAnalysing || _isUploading)
                            ? const SizedBox(
                                width: 28,
                                height: 28,
                                child: CircularProgressIndicator(
                                    strokeWidth: 3, color: Colors.white),
                              )
                            : AnimatedContainer(
                                duration: const Duration(milliseconds: 150),
                                width: _isRecording ? 26 : 54,
                                height: _isRecording ? 26 : 54,
                                decoration: BoxDecoration(
                                  color: Colors.red,
                                  borderRadius: BorderRadius.circular(
                                      _isRecording ? 6 : 27),
                                ),
                              ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _savedThisSession == 0
                        ? 'Tip: hands down before and after the sign. '
                            'Only the landmarks are saved, never the video.'
                        : '$_savedThisSession saved this session',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white38, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCameraArea() {
    if (_initializing) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(color: Colors.white38),
            const SizedBox(height: 14),
            Text(_cameraStatus,
                style: const TextStyle(color: Colors.white54, fontSize: 13)),
          ],
        ),
      );
    }

    if (_cameraError != null || _controller == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.videocam_off, size: 56, color: Colors.white24),
              const SizedBox(height: 12),
              Text(
                _cameraError ?? 'Camera not available.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54, fontSize: 13),
              ),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: _initCamera,
                icon: const Icon(Icons.refresh, color: Colors.white70),
                label: const Text('Retry',
                    style: TextStyle(color: Colors.white70)),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: Colors.white24),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final c = _controller!;
    return Stack(
      alignment: Alignment.center,
      children: [
        // CameraPreview sets its own (upright) shape, like the recognition
        // screen. An extra AspectRatio(c.value.aspectRatio) forced the
        // portrait picture into a landscape 3:2 box and stretched it.
        Center(child: CameraPreview(c)),
        Positioned(
          top: 12,
          right: 12,
          child: GestureDetector(
            onTap: _showLightSettings,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: (_badLight ? Colors.amber[800]! : Colors.black)
                    .withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.light_mode, color: Colors.white, size: 14),
                  const SizedBox(width: 4),
                  Text(
                    _lightLabel,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                  const SizedBox(width: 4),
                  const Icon(Icons.tune, color: Colors.white70, size: 14),
                ],
              ),
            ),
          ),
        ),
        // The analysis WebView must be on screen to decode video (tiny box).
        if (_analyser?.view != null)
          Positioned(
            left: 8,
            bottom: 8,
            width: 36,
            height: 36,
            child: IgnorePointer(child: _analyser!.view!),
          ),
        if (_isRecording)
          Positioned(
            top: 12,
            left: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: (_elapsedMs > _longSignMs ? Colors.orange : Colors.red)
                    .withValues(alpha: 0.9),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.fiber_manual_record,
                      color: Colors.white, size: 12),
                  const SizedBox(width: 6),
                  Text(
                      'REC ${(_elapsedMs / 1000).toStringAsFixed(1)} s · '
                      '${secondsLeftText(_elapsedMs, _maxMs)}',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.bold)),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
