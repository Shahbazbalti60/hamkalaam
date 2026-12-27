import 'dart:async';

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../data/psl_words_ur.dart';
import '../../services/auth_service.dart';
import '../../services/hand_window.dart';
import '../../services/live_test_service.dart';
import '../../services/mediapipe_service.dart';

/// Live Accuracy Test - records ONE sign at a time for a chosen word.
///
/// Uses the normal live pipeline (same WebView detector, picture-shape fix and
/// automatic word cutting as the recognition screen); the finished sign is sent
/// with its TRUE word and saved on the server. TEST ONLY - never used for training.
class LiveTestRecordScreen extends StatefulWidget {
  final List<String> words; // all model words, in order
  final int startIndex;
  final Map<String, int> clipsPerWord; // already recorded (current model)

  const LiveTestRecordScreen({
    super.key,
    required this.words,
    required this.startIndex,
    required this.clipsPerWord,
  });

  @override
  State<LiveTestRecordScreen> createState() => _LiveTestRecordScreenState();
}

class _LiveTestRecordScreenState extends State<LiveTestRecordScreen> {
  static const Color _navy = Color(0xFF1F3864);
  static const int _waitForSignMs = 15000; // give up if nobody signs

  final MediaPipeService _mp = MediaPipeService.shared; // front camera again on every open
  final LiveTestService _service = LiveTestService();
  late final Map<String, int> _counts = Map.of(widget.clipsPerWord);
  late int _index = widget.startIndex;

  StreamSubscription? _handSub;
  Timer? _timer;
  bool _ready = false;
  String? _error;
  bool _hand = false;
  bool _switching = false;

  // recording state: idle -> waiting (armed) -> signing -> sending -> idle
  String _state = 'idle';
  DateTime _armedAt = DateTime.now();
  Map<String, dynamic>? _last; // last saved clip (server answer)
  String? _message;
  bool _messageIsError = false;
  bool _deleting = false;

  String get _word => widget.words[_index];
  String _ur(String w) => pslUrdu[w] ?? w;
  String? get _token => Provider.of<AuthService>(context, listen: false).accessToken;

  @override
  void initState() {
    super.initState();
    // The detector needs an upright picture: portrait only on this screen.
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _mp.stage.addListener(_onStage);
    _handSub = _mp.results.listen((r) {
      if (mounted && r.handDetected != _hand) setState(() => _hand = r.handDetected);
    });
    _startCamera();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _handSub?.cancel();
    _mp.stage.removeListener(_onStage);
    _mp.release(); // camera off; detector stays loaded for next time
    SystemChrome.setPreferredOrientations([]); // back to the system default
    super.dispose();
  }

  /// Redraw when the detector's loading text changes or its WebView is rebuilt.
  void _onStage() {
    if (mounted) setState(() {});
  }

  Future<void> _startCamera() async {
    if (kIsWeb) {
      setState(() => _error = 'The live test runs on the phone app only.');
      return;
    }
    final loading = _mp.init(); // creates the WebView at once, so it can be shown
    if (mounted) setState(() {});
    final ok = await loading;
    if (!mounted) return;
    if (!ok) {
      setState(() => _error = _mp.lastError ?? 'Could not start the sign detector.');
      return;
    }
    final started = await _mp.startDetection();
    if (!mounted) return;
    if (!started) {
      setState(() => _error = _mp.lastError ?? 'Could not start the camera.');
      return;
    }
    setState(() => _ready = true);
  }

  Future<void> _switchCamera() async {
    if (_switching || _state != 'idle') return;
    setState(() => _switching = true);
    final ok = await _mp.switchCamera();
    if (!mounted) return;
    setState(() => _switching = false);
    if (!ok) _show(_mp.lastError ?? 'That camera could not be started.', error: true);
  }

  void _show(String text, {bool error = false}) {
    setState(() {
      _message = text;
      _messageIsError = error;
    });
  }

  // ---- recording -------------------------------------------------------

  void _record() {
    if (!_ready || _state != 'idle') return;
    _mp.startContinuous(); // clears old segments, starts automatic word cutting
    _armedAt = DateTime.now();
    setState(() {
      _state = 'waiting';
      _last = null;
      _message = null;
    });
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(milliseconds: 150), (_) => _tick());
  }

  void _cancel({String? why}) {
    _timer?.cancel();
    _mp.stopContinuous();
    setState(() => _state = 'idle');
    if (why != null) _show(why, error: true);
  }

  Future<void> _tick() async {
    if (_state != 'waiting' && _state != 'signing') return;
    final status = _mp.getSegmentStatus();
    if (status.queued > 0) {
      final seg = _mp.popSegment();
      _timer?.cancel();
      _mp.stopContinuous(); // only ONE sign per tap
      if (seg != null) await _send(seg);
      return;
    }
    final signing = status.isSigning;
    if (signing && _state != 'signing') setState(() => _state = 'signing');
    if (!signing &&
        _state == 'waiting' &&
        DateTime.now().difference(_armedAt).inMilliseconds > _waitForSignMs) {
      _cancel(why: 'No sign seen. Tap Record and sign again.');
    }
  }

  Future<void> _send(HandWindow seg) async {
    final token = _token;
    if (token == null) {
      _cancel(why: 'Please log in again.');
      return;
    }
    setState(() => _state = 'sending');
    final res = await _service.saveClip(
      token: token,
      trueWord: _word,
      frames: seg.frames,
      camera: _mp.usingBackCamera ? 'back' : 'front',
      rawCount: seg.rawCount,
      durationMs: seg.durationMs,
      handFrames: seg.handFrames,
    );
    if (!mounted) return;
    setState(() => _state = 'idle');
    if (res['success'] != true) {
      _show((res['message'] as String?) ?? 'Could not save the clip.', error: true);
      return;
    }
    final d = res['data'] as Map<String, dynamic>;
    if (kDebugMode) {
      // CP5 test log: tools/compare_detectors.py --log reads these lines
      debugPrint('[live-test] clip ${d['id']} path=${_mp.usingNativeDetector ? 'native' : 'webview'} '
          'word=${d['true_word']} guess=${d['guess']} correct=${d['correct']}');
    }
    setState(() {
      _last = d;
      _counts[_word] = (d['clips_for_word'] as num?)?.toInt() ?? ((_counts[_word] ?? 0) + 1);
      _message = null;
    });
  }

  Future<void> _deleteLast() async {
    final id = _last?['id'] as String?;
    final token = _token;
    if (id == null || token == null || _deleting) return;
    setState(() => _deleting = true);
    final res = await _service.deleteClip(token, id);
    if (!mounted) return;
    setState(() => _deleting = false);
    if (res['success'] == true) {
      final w = _last?['true_word'] as String? ?? _word;
      setState(() {
        _counts[w] = ((_counts[w] ?? 1) - 1).clamp(0, 999);
        _last = null;
      });
      _show('Last clip deleted.');
    } else {
      _show((res['message'] as String?) ?? 'Could not delete.', error: true);
    }
  }

  void _goTo(int i) {
    if (_state != 'idle' || i < 0 || i >= widget.words.length) return;
    setState(() {
      _index = i;
      _last = null;
      _message = null;
    });
  }

  // ---- UI ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final n = _counts[_word] ?? 0;
    return PopScope(
      canPop: _state == 'idle',
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: _navy,
          foregroundColor: Colors.white,
          title: Text('Live Test  ${_index + 1}/${widget.words.length}'),
        ),
        body: Column(
          children: [
            _wordHeader(n),
            Expanded(child: _cameraView()),
            _bottomPanel(),
          ],
        ),
      ),
    );
  }

  Widget _wordHeader(int n) {
    return Container(
      width: double.infinity,
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 8),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Previous word',
            icon: const Icon(Icons.chevron_left),
            onPressed: _state == 'idle' && _index > 0 ? () => _goTo(_index - 1) : null,
          ),
          Expanded(
            child: Column(
              children: [
                Text(_word,
                    style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: _navy)),
                Text(_ur(_word), style: const TextStyle(fontSize: 20)),
                const SizedBox(height: 2),
                Text('Recorded: $n   (aim 3-5)',
                    style: TextStyle(
                        fontSize: 13,
                        color: n >= 3 ? Colors.green.shade700 : Colors.grey.shade700,
                        fontWeight: FontWeight.w600)),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Next word',
            icon: const Icon(Icons.chevron_right),
            onPressed: _state == 'idle' && _index < widget.words.length - 1
                ? () => _goTo(_index + 1)
                : null,
          ),
        ],
      ),
    );
  }

  Widget _cameraView() {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
        ),
      );
    }
    final preview = _mp.previewWidget;
    String? banner;
    if (_state == 'waiting') banner = 'Sign "$_word" now';
    if (_state == 'signing') banner = 'Signing...';
    if (_state == 'sending') banner = 'Checking...';
    return Stack(
      fit: StackFit.expand,
      children: [
        if (preview != null) preview,
        if (!_ready)
          Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const CircularProgressIndicator(color: Colors.white38),
              const SizedBox(height: 12),
              Text(_mp.stage.value.isEmpty ? 'Starting camera...' : _mp.stage.value,
                  style: const TextStyle(color: Colors.white54, fontSize: 13)),
            ]),
          ),
        if (_ready)
          Positioned(
            top: 10,
            left: 10,
            child: Material(
              color: Colors.black54,
              shape: const CircleBorder(),
              child: IconButton(
                tooltip: _mp.usingBackCamera ? 'Use front camera' : 'Use back camera',
                icon: _switching
                    ? const SizedBox(
                        width: 20, height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.cameraswitch, color: Colors.white),
                onPressed: _switching || _state != 'idle' ? null : _switchCamera,
              ),
            ),
          ),
        if (_ready)
          Positioned(
            top: 14,
            right: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: _hand ? Colors.green.withValues(alpha: 0.85) : Colors.black54,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Text(
                '${_mp.usingBackCamera ? 'Back' : 'Front'} · ${_hand ? 'hand seen' : 'no hand'}',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          ),
        if (banner != null)
          Positioned(
            bottom: 12,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(20)),
                child: Text(banner, style: const TextStyle(color: Colors.white, fontSize: 16)),
              ),
            ),
          ),
      ],
    );
  }

  Widget _bottomPanel() {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_last != null) _resultCard(_last!),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_message!,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _messageIsError ? Colors.red.shade700 : Colors.grey.shade800)),
              ),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _last != null && _state == 'idle' && !_deleting ? _deleteLast : null,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('Delete last'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: _state == 'idle'
                      ? ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                              backgroundColor: _navy,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 14)),
                          onPressed: _ready ? _record : null,
                          icon: const Icon(Icons.fiber_manual_record),
                          label: const Text('Record', style: TextStyle(fontSize: 16)),
                        )
                      : OutlinedButton(
                          onPressed: _state == 'sending' ? null : () => _cancel(),
                          child: const Text('Cancel'),
                        ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text('TEST ONLY - these clips are never used for training. Only hand landmarks are saved.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, color: Colors.grey.shade600)),
          ],
        ),
      ),
    );
  }

  Widget _resultCard(Map<String, dynamic> d) {
    final ok = d['correct'] == true;
    final guess = d['guess'] as String? ?? '-';
    final conf = ((d['confidence'] as num?)?.toDouble() ?? 0) * 100;
    final top3 = (d['top3'] as List? ?? [])
        .whereType<Map>()
        .map((e) => '${e['word']} ${(((e['confidence'] as num?)?.toDouble() ?? 0) * 100).round()}%')
        .join(',  ');
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: ok ? Colors.green.shade50 : Colors.red.shade50,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: ok ? Colors.green.shade300 : Colors.red.shade300),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(ok ? Icons.check_circle : Icons.cancel, color: ok ? Colors.green : Colors.red),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  ok ? 'Correct: $guess (${conf.round()}%)' : 'Wrong: model said $guess (${conf.round()}%)',
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                ),
              ),
              if (d['uncertain'] == true)
                const Text('uncertain', style: TextStyle(color: Colors.orange, fontSize: 12)),
            ],
          ),
          const SizedBox(height: 4),
          Text('Top 3: $top3', style: const TextStyle(fontSize: 13)),
        ],
      ),
    );
  }
}
