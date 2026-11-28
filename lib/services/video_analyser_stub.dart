import 'dart:typed_data';

import 'package:flutter/widgets.dart';

/// Browser build: video analysis is not available (yet).
class VideoAnalyser {
  bool get supported => false;
  bool get ready => false;
  String? get lastError => 'Video analysis is only available on the phone.';
  String? get device => null;
  Widget? get view => null;

  Future<bool> load() async => false;

  Future<Map<String, dynamic>> analyse(Uint8List bytes,
          {String mime = 'video/mp4', double rate = 0.25}) async =>
      {'ok': false, 'error': lastError};

  void dispose() {}
}
