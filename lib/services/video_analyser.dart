/// Analyses a recorded sign video with the app's own hand detector
/// (admin dataset capture). Phone: its own WebView with the detector page.
/// Browser build: not available yet.
library;

export 'video_analyser_stub.dart'
    if (dart.library.io) 'video_analyser_phone.dart';
