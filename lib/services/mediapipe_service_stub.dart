import 'dart:async';
import 'dart:convert';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'detector_flags.dart';
import 'hand_detection_result.dart';
import 'face_reading.dart';
import 'hand_window.dart';
import 'webview_page.dart';

/// Android / iOS implementation.
///
/// The hand and face detector (MediaPipe) is JavaScript, so on the phone it
/// runs inside a WebView that is shown as the camera picture. This class
/// has the same public methods as the web version, so the recognition
/// screen does not care which one it is talking to.
///
/// With [kUseNativeDetector] (Android only) the same messages come from the
/// native detector instead (NativeDetector.kt, channels "hamkalaam/detector"
/// and "hamkalaam/detector_events"), and the camera picture is a native
/// CameraX PreviewView. Every hk...() page call has a native method of the
/// same name. If the native detector cannot load or start, this run of the
/// app falls back to the WebView.
class MediaPipeService {
  MediaPipeService();

  /// ONE detector for the whole app on the phone: the WebView, the page and the
  /// hand + face models stay loaded between screens. Screens call [release]
  /// when they close (camera off), never [dispose].
  static MediaPipeService? _shared;
  static MediaPipeService get shared => _shared ??= MediaPipeService();

  /// Logout: camera off and the shared WebView thrown away.
  static void resetShared() {
    _shared?._destroy();
    _shared = null;
  }

  WebViewController? _controller;
  final _results = StreamController<HandDetectionResult>.broadcast();

  Completer<bool>? _readyC;
  Completer<bool>? _startedC;
  Completer<HandWindow>? _windowC;
  bool _ready = false;
  bool _started = false;
  String? _lastError;
  String _facing = 'user'; // 'user' = front camera, 'environment' = back

  bool _broken = false; // the page reported an error -> rebuild on next open
  bool _reused = false; // this open uses an already-loaded page
  bool _wantRunning = false; // false once the screen has released the camera
  Future<bool>? _permission; // Android camera permission check (runs while the page loads)
  final Stopwatch _clock = Stopwatch();

  /// Short loading text for the screens ("Loading hand model..." etc.), '' when done.
  final ValueNotifier<String> stage = ValueNotifier<String>('');

  FaceReading _face = FaceReading.none;
  SegmentStatus _status = SegmentStatus.idle;
  final List<HandWindow> _segments = [];

  // ---- native detector (kUseNativeDetector) ----
  static const _methods = MethodChannel('hamkalaam/detector');
  static const _eventChannel = EventChannel('hamkalaam/detector_events');
  static bool _nativeGaveUp = false; // failed once in this app run -> WebView
  bool _native = false; // the current build is the native detector
  bool _nativeBuilt = false;
  int _nativeId = 0; // a new preview view for every build
  StreamSubscription<dynamic>? _events;
  Future<bool>? _building; // one build (with its fallback) at a time

  bool get _wantNative =>
      kUseNativeDetector &&
      !_nativeGaveUp &&
      defaultTargetPlatform == TargetPlatform.android;

  /// A detector has been built (WebView created, or native init asked for).
  bool get _built => _native ? _nativeBuilt : _controller != null;

  Stream<HandDetectionResult> get results => _results.stream;

  /// True only while the NATIVE detector is the one running (false with the
  /// WebView, also after a fallback). For test logs (CP5).
  bool get usingNativeDetector => _native && _nativeBuilt;

  /// True while the back camera is in use.
  bool get usingBackCamera => _facing == 'environment';

  /// The last problem text (for the screen to show), or null.
  String? get lastError => _lastError;

  /// The camera picture. Null until [init] has been called.
  Widget? get previewWidget {
    if (_native) {
      if (!_nativeBuilt) return null;
      // CameraX PreviewView (DetectorPlugin.kt, "hamkalaam/preview")
      return AndroidView(
        key: ValueKey('hk-native-preview-$_nativeId'),
        viewType: 'hamkalaam/preview',
        creationParamsCodec: const StandardMessageCodec(),
      );
    }
    final c = _controller;
    return c == null ? null : WebViewWidget(key: ObjectKey(c), controller: c);
  }

  // ---- loading ---------------------------------------------------------

  /// Creates the WebView (immediately, before the first await, so the
  /// screen can show it) and loads the detector. Safe to call twice.
  /// A detector that is already loaded is reused (after a quick check that
  /// it still answers); a failed or broken one is rebuilt.
  Future<bool> init() {
    if (_building != null) return _building!; // a build (or its fallback) is running
    // already loaded: make sure the page still answers, otherwise build a new one
    if (_ready && !_broken && _built) {
      _clock
        ..reset()
        ..start();
      return _isAlive().then((alive) {
        if (alive) {
          _reused = true;
          _log('reusing the loaded detector');
          return true;
        }
        _log('kept detector did not answer - rebuilding');
        _destroy();
        return init();
      });
    }
    if (_readyC != null && !_readyC!.isCompleted) return _readyC!.future; // still loading
    if (_built) {
      _log('last load failed or reported an error - rebuilding');
      _destroy();
    }
    final f = _build();
    _building = f;
    f.whenComplete(() {
      if (identical(_building, f)) _building = null;
    });
    return f;
  }

  Future<bool> _build() async {
    if (!_wantNative) return _buildWebView();
    if (await _buildNative()) return true;
    return _fallBack('loading');
  }

  /// The native detector failed: use the WebView for the rest of this run.
  Future<bool> _fallBack(String what) {
    _log('native detector failed ($what): ${_lastError ?? '?'} - using the WebView');
    _nativeGaveUp = true;
    final want = _wantRunning; // a startDetection() may be waiting on this init
    _destroy();
    _wantRunning = want;
    _lastError = null;
    _setStage('Loading the sign detector (WebView)...'); // the screens rebuild the preview
    return _buildWebView();
  }

  /// Android camera permission: the app itself has to ask for it.
  Future<bool> _askPermission() async {
    try {
      final cams = await availableCameras();
      final front = cams.firstWhere(
          (x) => x.lensDirection == CameraLensDirection.front,
          orElse: () => cams.first);
      final cc =
          CameraController(front, ResolutionPreset.low, enableAudio: false);
      await cc.initialize();
      await cc.dispose();
      _log('camera permission OK');
      return true;
    } catch (_) {
      _broken = true;
      _fail('Camera permission was refused. Allow the camera for this app '
          'in the phone settings and try again.');
      return false;
    }
  }

  Future<bool> _buildNative() {
    _readyC = Completer<bool>();
    _ready = false;
    _started = false;
    _broken = false;
    _reused = false;
    _lastError = null;
    _native = true;
    _nativeBuilt = true;
    _nativeId++;
    _clock
      ..reset()
      ..start();
    _log('starting the NATIVE detector');
    _setStage('Loading the sign detector...');

    _events ??= _eventChannel.receiveBroadcastStream().listen((e) {
      if (_native && e is String) _onJson(e);
    }, onError: (Object e) {
      _broken = true;
      _fail('Native detector events: $e');
    });
    // Asked BEFORE the camera starts: the camera plugin's dispose() unbinds
    // every CameraX use case, so it must be finished before ours are bound.
    _permission = _askPermission();
    () async {
      try {
        await _methods.invokeMethod('init');
      } catch (e) {
        _broken = true; // e.g. MissingPluginException
        _fail('Native detector: $e');
      }
    }();

    return _readyC!.future.timeout(const Duration(seconds: 60), onTimeout: () {
      _broken = true;
      _fail('The native hand detector took too long to load.');
      return false;
    });
  }

  Future<bool> _buildWebView() {
    _native = false;
    _readyC = Completer<bool>();
    _ready = false;
    _started = false;
    _broken = false;
    _reused = false;
    _lastError = null;
    _clock
      ..reset()
      ..start();
    _log('building a new WebView');
    _setStage('Loading the sign detector...');

    final c = WebViewController(
      onPermissionRequest: (request) => request.grant(),
    )
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..addJavaScriptChannel('Hamkalaam', onMessageReceived: _onMessage)
      ..setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (e) {
          if (e.isForMainFrame == true) {
            _broken = true;
            _fail('Page error: ${e.description}');
          }
        },
      ));
    _controller = c;

    // The Android camera permission has to be asked for by the app itself.
    // It runs WHILE the page loads (before, the page waited for it).
    _permission = _askPermission();
    c.loadHtmlString(kWebViewPageHtml, baseUrl: 'https://hamkalaam.app/');

    // Safety net: the page should be ready well within a minute.
    return _readyC!.future.timeout(const Duration(seconds: 90), onTimeout: () {
      _broken = true;
      _fail('The hand detector took too long to load. Check the internet '
          'connection and try again.');
      return false;
    });
  }

  /// True when the kept page still runs our script (3 s limit).
  Future<bool> _isAlive() async {
    if (_native) {
      try {
        final r = await _methods
            .invokeMethod<bool>('alive')
            .timeout(const Duration(seconds: 3));
        return r == true;
      } catch (_) {
        return false;
      }
    }
    try {
      final r = await _controller!
          .runJavaScriptReturningResult('typeof window.hkStart')
          .timeout(const Duration(seconds: 3));
      return r.toString().contains('function');
    } catch (_) {
      return false;
    }
  }

  /// Camera off and the WebView thrown away (used for rebuild and logout).
  void _destroy() {
    if (_native) {
      // camera off + models closed (a new native detector on the next init)
      _nativeBuilt = false;
      _events?.cancel();
      _events = null;
      _methods.invokeMethod('dispose').catchError((_) => null);
    }
    final c = _controller;
    _controller = null;
    _ready = false;
    _started = false;
    _wantRunning = false;
    _readyC = null;
    _startedC = null;
    _segments.clear();
    _face = FaceReading.none;
    _status = SegmentStatus.idle;
    if (c != null) {
      () async {
        try {
          await c.runJavaScript('hkStop()');
        } catch (_) {}
        try {
          await c.loadRequest(Uri.parse('about:blank'));
        } catch (_) {}
      }();
    }
  }

  void _log(String text) =>
      debugPrint('[detector ${_clock.elapsedMilliseconds} ms] $text');

  void _setStage(String s) {
    if (stage.value != s) stage.value = s;
  }

  /// Runs a JavaScript line; a failure (page already closed) is ignored.
  Future<void> _js(String code) async {
    try {
      await _controller?.runJavaScript(code);
    } catch (_) {}
  }

  /// A detector command: the page's hk...() call, or the native method of the
  /// same meaning. A failure is logged and otherwise ignored, as for [_js].
  Future<void> _cmd(String js, String method, [Map<String, dynamic>? args]) async {
    if (!_native) return _js(js);
    if (!_nativeBuilt) return;
    try {
      await _methods.invokeMethod(method, args);
    } catch (e) {
      _log('native $method failed: $e');
    }
  }

  void _fail(String message) {
    _lastError ??= message;
    if (_readyC != null && !_readyC!.isCompleted) _readyC!.complete(false);
    if (_startedC != null && !_startedC!.isCompleted) _startedC!.complete(false);
  }

  void _onMessage(JavaScriptMessage m) {
    if (!_native) _onJson(m.message);
  }

  /// One message from the page or the native detector (the same JSON).
  void _onJson(String text) {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (msg['type']) {
      case 'log':
        _log('page: ${msg['message']}');
        final s = msg['stage'];
        if (s is String) _setStage(s);
        break;
      case 'ready':
        _ready = true;
        _log('READY (models loaded)');
        if (_readyC != null && !_readyC!.isCompleted) _readyC!.complete(true);
        break;
      case 'started':
        _started = true;
        if (_startedC != null && !_startedC!.isCompleted) {
          _startedC!.complete(true);
        }
        break;
      case 'error':
        _broken = true;
        _log('ERROR ${msg['where']}: ${msg['message']}');
        _fail('Detector error (${msg['where']}): ${msg['message']}');
        break;
      case 'tick':
        _onTick(msg);
        break;
      case 'segment':
        final w = _toWindow(msg['data']);
        if (w != null) _segments.add(w);
        break;
      case 'window':
        final w = _toWindow(msg['data']);
        if (_windowC != null && !_windowC!.isCompleted) {
          _windowC!.complete(w ?? HandWindow.empty);
        }
        break;
    }
  }

  void _onTick(Map<String, dynamic> msg) {
    final hand = (msg['hand'] as Map?)?.cast<String, dynamic>() ?? {};
    final face = (msg['face'] as Map?)?.cast<String, dynamic>() ?? {};
    final status = (msg['status'] as Map?)?.cast<String, dynamic>() ?? {};

    final raw = hand['landmarks'] as List<dynamic>? ?? [];
    _results.add(HandDetectionResult(
      handDetected: hand['handDetected'] == true,
      handCount: (hand['handCount'] as num?)?.toInt() ?? 0,
      landmarks: raw.map((v) => (v as num).toDouble()).toList(),
    ));

    if (face['detected'] == true) {
      final pts = (face['points'] as List<dynamic>)
          .map((v) => (v as num).toDouble())
          .toList();
      final crop = face['crop'] as String?;
      _face = pts.length == 136
          ? FaceReading(
              detected: true,
              points: pts,
              crop: (crop == null || crop.isEmpty) ? null : crop)
          : FaceReading.none;
    } else {
      _face = FaceReading.none;
    }

    _status = SegmentStatus(
      state: status['state'] as String? ?? 'idle',
      queued: _segments.length,
      msSinceHand: (status['msSinceHand'] as num?)?.toInt() ?? 0,
      discarded: (status['discarded'] as num?)?.toInt() ?? 0,
    );
  }

  HandWindow? _toWindow(dynamic data) {
    try {
      final d = (data as Map).cast<String, dynamic>();
      final raw = d['frames'] as List<dynamic>? ?? [];
      final frames = raw
          .map((f) =>
              (f as List<dynamic>).map((v) => (v as num).toDouble()).toList())
          .toList();
      return HandWindow(
        frames: frames,
        handFrames: (d['handFrames'] as num?)?.toInt() ?? 0,
        rawCount: (d['rawCount'] as num?)?.toInt() ?? 0,
        durationMs: (d['durationMs'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  // ---- camera ------------------------------------------------------------

  /// Starts the camera (the picture appears in [previewWidget]).
  /// A kept detector that cannot start the camera is rebuilt once.
  Future<bool> startDetection() async {
    if (_started) return true;
    _wantRunning = true;
    var ok = await _startOnce();
    if (!ok && _reused && _wantRunning) {
      _log('kept detector could not start the camera - rebuilding once');
      _destroy();
      _wantRunning = true;
      _lastError = null;
      ok = await _startOnce();
    }
    if (!ok && _native && _wantRunning) {
      // the native camera did not start: this run uses the WebView instead
      _log('native detector failed (camera): ${_lastError ?? '?'} - using the WebView');
      _nativeGaveUp = true;
      _destroy();
      _wantRunning = true;
      _lastError = null;
      _setStage('Loading the sign detector (WebView)...'); // the screens rebuild the preview
      ok = await _startOnce();
    }
    return ok;
  }

  Future<bool> _startOnce() async {
    final ok = await init();
    if (!ok || !_built) return false;
    if (_permission != null && !await _permission!) return false;
    if (!_wantRunning) return false; // the screen closed while loading
    _setStage('Starting camera...');
    _startedC = Completer<bool>();
    await _cmd("hkStart('$_facing')", 'start', {'facing': _facing});
    final started = await _startedC!.future
        .timeout(const Duration(seconds: 25), onTimeout: () {
      _broken = true;
      _fail('The camera did not start.');
      return false;
    });
    if (started && !_wantRunning) {
      _cmd('hkStop()', 'stop'); // screen closed while the camera was starting
      _started = false;
      return false;
    }
    if (started) {
      _log('camera started (${_reused ? 'kept' : 'new'} detector)');
      _setStage('');
    }
    return started;
  }

  /// Switches between the front and the back camera. Returns true when the
  /// new camera is running. (If it fails, the old camera is started again.)
  Future<bool> switchCamera() async {
    if (!_built || !_ready) return false;
    final previous = _facing;
    _facing = previous == 'user' ? 'environment' : 'user';
    _started = false;
    _segments.clear();
    _face = FaceReading.none;
    _lastError = null;
    await _cmd('hkStop()', 'stop');
    await Future.delayed(const Duration(milliseconds: 300));
    var ok = await startDetection();
    if (!ok) {
      // go back to the camera that worked
      _facing = previous;
      _started = false;
      _lastError = null;
      await _cmd('hkStop()', 'stop');
      await Future.delayed(const Duration(milliseconds: 300));
      await startDetection();
    }
    return ok;
  }

  void stopDetection() {
    _started = false;
    _segments.clear();
    _face = FaceReading.none;
    _status = SegmentStatus.idle;
    _cmd('hkStop()', 'stop');
    _results.add(HandDetectionResult.none);
  }

  // ---- fixed window (admin capture) ---------------------------------------

  Future<HandWindow> recordWindow({
    Duration duration = const Duration(milliseconds: 2500),
  }) async {
    if (!_built || !_started) {
      await Future.delayed(duration);
      return HandWindow.empty;
    }
    _windowC = Completer<HandWindow>();
    await _cmd('hkWindow(true)', 'window', {'on': true});
    await Future.delayed(duration);
    await _cmd('hkWindow(false)', 'window', {'on': false});
    return _windowC!.future
        .timeout(const Duration(seconds: 5), onTimeout: () => HandWindow.empty);
  }

  // ---- face --------------------------------------------------------------

  FaceReading get latestFace => _face;

  // ---- light meter (not available on the phone yet) ----------------------

  Future<bool> startLightMeter() async => false;

  void stopLightMeter() {}

  double? get brightness => null;

  // ---- automatic word cutting --------------------------------------------

  void startContinuous() {
    _segments.clear();
    _cmd('hkContinuous(true)', 'continuous', {'on': true});
  }

  void stopContinuous() {
    _cmd('hkContinuous(false)', 'continuous', {'on': false});
    _segments.clear();
  }

  SegmentStatus getSegmentStatus() => SegmentStatus(
        state: _status.state,
        queued: _segments.length,
        msSinceHand: _status.msSinceHand,
        discarded: _status.discarded,
      );

  HandWindow? popSegment() => _segments.isEmpty ? null : _segments.removeAt(0);

  void dispose() {
    stopDetection();
    _results.close();
  }

  /// A screen is closing: camera OFF (hkStop stops the camera tracks), page and
  /// models kept. The next screen starts with the front camera, as before.
  void release() {
    _wantRunning = false;
    stopContinuous();
    stopDetection();
    _facing = 'user';
    _windowC = null;
    _setStage('');
    _log('released (camera off, detector kept)');
  }
}
