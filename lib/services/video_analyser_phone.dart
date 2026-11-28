import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'webview_page.dart';

/// Phone: analyses a recorded sign video with the app's own hand detector.
///
/// It has its OWN WebView with the same detector page as live recognition
/// (webview_page.dart), but it never starts the camera (the Record screen
/// already uses it) and does not touch MediaPipeService.
/// The WebView must be on screen (it may be tiny) while it analyses, or
/// Android may pause its video decoding.
class VideoAnalyser {
  WebViewController? _controller;
  Completer<bool>? _readyC;
  Completer<Map<String, dynamic>>? _resultC;
  bool _ready = false;
  String? _lastError;

  String? _device;

  bool get supported => true;
  bool get ready => _ready;
  String? get lastError => _lastError;

  /// Phone model text from the WebView, e.g. "Android 14; SM-A145F" (or null).
  String? get device => _device;

  Future<void> _readDevice() async {
    try {
      final r = await _controller?.runJavaScriptReturningResult('navigator.userAgent');
      final ua = r?.toString() ?? '';
      final m = RegExp(r'\(Linux; ([^)]*)\)').firstMatch(ua);
      var d = (m?.group(1) ?? ua).replaceAll(RegExp(r'\s*Build/.*$'), '');
      d = d.replaceAll(RegExp(r';\s*wv$'), '').replaceAll('"', '').trim();
      _device = d.isEmpty ? null : (d.length > 100 ? d.substring(0, 100) : d);
    } catch (_) {}
  }

  /// The (tiny) WebView to put on screen.
  Widget? get view {
    final c = _controller;
    return c == null ? null : WebViewWidget(key: ObjectKey(c), controller: c);
  }

  /// Loads the detector page and its models (needs internet the first time).
  Future<bool> load() {
    if (_ready) return Future.value(true);
    if (_readyC != null && !_readyC!.isCompleted) return _readyC!.future;
    _readyC = Completer<bool>();
    _lastError = null;
    final c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..addJavaScriptChannel('Hamkalaam', onMessageReceived: _onMessage);
    _controller = c;
    c.loadHtmlString(kWebViewPageHtml, baseUrl: 'https://hamkalaam.app/');
    return _readyC!.future.timeout(const Duration(seconds: 90), onTimeout: () {
      _lastError ??= 'The detector took too long to load (internet?).';
      return false;
    });
  }

  void _onMessage(JavaScriptMessage m) {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(m.message) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (msg['type']) {
      case 'ready':
        _ready = true;
        _readDevice();
        if (_readyC != null && !_readyC!.isCompleted) _readyC!.complete(true);
        break;
      case 'error':
        _lastError = '${msg['where'] ?? ''}: ${msg['message'] ?? ''}';
        if (msg['where'] == 'init' && _readyC != null && !_readyC!.isCompleted) {
          _readyC!.complete(false);
        }
        break;
      case 'analysis':
        final data = msg['data'];
        if (_resultC != null && !_resultC!.isCompleted) {
          _resultC!.complete(data is Map<String, dynamic>
              ? data
              : {'ok': false, 'error': 'empty answer'});
        }
        break;
    }
  }

  /// Sends the video to the page and analyses every frame at [rate]
  /// (0.25 = four times slower than real time). Never throws.
  /// Adds 'sendMs' (sending the video) and 'totalMs' (whole wait) to the answer.
  Future<Map<String, dynamic>> analyse(Uint8List bytes,
      {String mime = 'video/mp4', double rate = 0.25}) async {
    final c = _controller;
    if (!_ready || c == null) {
      return {'ok': false, 'error': _lastError ?? 'detector not loaded'};
    }
    final total = Stopwatch()..start();
    try {
      await c.runJavaScript('hkAnalyseBegin()');
      // pieces of 3 x 64 KB, so every piece is complete base64
      const piece = 3 * 65536;
      for (int i = 0; i < bytes.length; i += piece) {
        final end = (i + piece < bytes.length) ? i + piece : bytes.length;
        final b64 = base64Encode(Uint8List.sublistView(bytes, i, end));
        await c.runJavaScript("hkAnalyseChunk('$b64')");
      }
      final sendMs = total.elapsedMilliseconds;
      _resultC = Completer<Map<String, dynamic>>();
      await c.runJavaScript("hkAnalyseRun('$mime', $rate)");
      // a 10 s video at 0.25x takes about 40 s; allow plenty
      final r = await _resultC!.future.timeout(const Duration(seconds: 150),
          onTimeout: () => {'ok': false, 'error': 'analysis took too long'});
      return {...r, 'sendMs': sendMs, 'totalMs': total.elapsedMilliseconds};
    } catch (e) {
      return {'ok': false, 'error': e.toString(), 'totalMs': total.elapsedMilliseconds};
    }
  }

  void dispose() {
    final c = _controller;
    _controller = null;
    _ready = false;
    if (c != null) {
      c.loadRequest(Uri.parse('about:blank')).catchError((_) {});
    }
  }
}
