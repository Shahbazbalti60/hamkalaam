import 'dart:async';
import '../config/app_config.dart';
import 'api_client.dart';
import 'package:dio/dio.dart';

/// Talks to the /api/recognition/* endpoints on the Flask backend.
/// The caller passes the JWT in; this class does not store the token.
///
/// - classifySequence: REAL trained LSTM (60 frames -> one word).
/// - classify:         old single-frame DUMMY (kept for now, to be removed).
/// - generate:         Urdu sentence (rule-based dummy until Day 4).
class RecognitionService {
  final Dio _dio = ApiClient.create();

  static const Duration faceRequestTimeout = Duration(seconds: 2); // only /expression-image

  static String get baseUrl => '${AppConfig.apiHost}/api/recognition';

  static const String offlineMessage =
      'Cannot reach the server. Check your internet connection.';

  /// Quick GET /api/health check. False only if the server gave no answer.
  Future<bool> serverReachable() async {
    try {
      await _dio.get(
        '${AppConfig.apiHost}/api/health',
        options: Options(receiveTimeout: const Duration(seconds: 8)),
      );
      return true;
    } on DioException catch (e) {
      return e.response != null;
    }
  }

  Options _authHeader(String token, {Duration? receiveTimeout}) {
    return Options(
      headers: {'Authorization': 'Bearer $token'},
      receiveTimeout: receiveTimeout,
      sendTimeout: receiveTimeout,
    );
  }

  /// GET /api/recognition/model-status
  /// Returns {'success': true, 'ready': bool, 'word_count': int}.
  Future<Map<String, dynamic>> modelStatus({required String token}) async {
    try {
      final response = await _dio.get(
        '$baseUrl/model-status',
        options: _authHeader(token, receiveTimeout: const Duration(seconds: 30)),
      );
      if (response.statusCode == 200 && response.data is Map) {
        return {
          'success': true,
          'ready': response.data['ready'] == true,
          'word_count': (response.data['word_count'] as num?)?.toInt() ?? 0,
        };
      }
    } on DioException catch (e) {
      return {'success': false, 'message': _errorMessage(e)};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// POST /api/recognition/classify-sequence
  /// [frames] = 60 frames x 126 numbers from MediaPipeService.recordWindow.
  /// Returns {'success': true, 'word': String?, 'confidence': double,
  /// 'top3': List, 'uncertain': bool, 'reason': String?, 'hands_found': ...}
  /// or {'success': false, 'message': String}.
  /// Optional: [camera] ('front' / 'back'), [rawCount] (real camera frames in
  /// the sign), [durationMs] and [handFrames] - the server logs them and uses
  /// the camera to keep one mirror tracker per camera.
  Future<Map<String, dynamic>> classifySequence({
    required String token,
    required List<List<double>> frames,
    String? camera,
    int? rawCount,
    int? durationMs,
    int? handFrames,
  }) async {
    try {
      final response = await _dio.post(
        '$baseUrl/classify-sequence',
        // NOTE: the JSON keys below must match SequenceSchema in recognition.py.
        data: {
          'frames': frames,
          if (camera != null) 'camera': camera,
          if (rawCount != null) 'raw_count': rawCount,
          if (durationMs != null) 'duration_ms': durationMs,
          if (handFrames != null) 'hand_frames': handFrames,
        },
        options: _authHeader(token, receiveTimeout: const Duration(seconds: 30)),
      );
      if (response.statusCode == 200 && response.data is Map) {
        final d = response.data as Map;
        return {
          'success': true,
          'word': d['word'],
          'confidence': (d['confidence'] as num?)?.toDouble() ?? 0.0,
          'top3': d['top3'] ?? [],
          'uncertain': d['uncertain'] == true,
          'reason': d['reason'],
          'hands_found': d['hands_found'],
        };
      }
    } on DioException catch (e) {
      return {
        'success': false,
        'offline': e.response == null,
        'message': _errorMessage(e),
      };
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// POST /api/recognition/expression   (SRDS FR-21)
  /// [vectors] = face vectors (136 numbers each) from MediaPipeService.latestFace.
  /// Returns {'success': true, 'results': [{'label': .., 'confidence': ..}]}
  /// or {'success': false, 'model_ready': false} while the server has no
  /// trained face model yet, or {'success': false, 'message': ..}.
  Future<Map<String, dynamic>> classifyExpression({
    required String token,
    required List<List<double>> vectors,
    List<String>? crops, // 64 x 64 grey face pictures (base64), if available
  }) async {
    // 1. The picture-based expression CNN (FER+). If the server does not have
    //    it (404 / 503), fall back to the landmark model below.
    if (crops != null && crops.isNotEmpty) {
      final cancel = CancelToken();
      final timer = Timer(faceRequestTimeout, () => cancel.cancel('face request timeout'));
      try {
        final response = await _dio.post(
          '$baseUrl/expression-image',
          data: {'faces': crops},
          options: _authHeader(token),
          cancelToken: cancel,
        );
        if (response.statusCode == 200 && response.data is Map) {
          return {
            'success': true,
            'results': List<Map<String, dynamic>>.from(
                (response.data['results'] as List)
                    .map((e) => Map<String, dynamic>.from(e))),
          };
        }
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) {
          // Too slow: skip this picture. No fallback request.
          return {'success': false, 'skipped': true};
        }
        // other errors: fall through to the landmark model (as now)
      } finally {
        timer.cancel();
      }
    }

    // 2. The landmark model.
    try {
      final response = await _dio.post(
        '$baseUrl/expression',
        data: {'landmarks': vectors},
        options: _authHeader(token),
      );
      if (response.statusCode == 200 && response.data is Map) {
        return {
          'success': true,
          'results': List<Map<String, dynamic>>.from(
              (response.data['results'] as List)
                  .map((e) => Map<String, dynamic>.from(e))),
        };
      }
    } on DioException catch (e) {
      final data = e.response?.data;
      if (e.response?.statusCode == 503 && data is Map && data['model_ready'] == false) {
        return {
          'success': false,
          'model_ready': false,
          'message': data['error']?.toString(),
        };
      }
      return {'success': false, 'message': _errorMessage(e)};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// POST /api/recognition/classify  (old single-frame dummy)
  Future<Map<String, dynamic>> classify({
    required String token,
    required List<double> handLandmarks,
    List<double> faceLandmarks = const [],
  }) async {
    try {
      final response = await _dio.post(
        '$baseUrl/classify',
        data: {
          'hand_landmarks': handLandmarks,
          'face_landmarks': faceLandmarks,
        },
        options: _authHeader(token),
      );
      if (response.statusCode == 200) {
        return {
          'success': true,
          'word': response.data['word'],
          'confidence': (response.data['confidence'] as num?)?.toDouble() ?? 0.0,
          'expression': response.data['expression'] ?? 'Neutral',
        };
      }
    } on DioException catch (e) {
      return {'success': false, 'message': _errorMessage(e)};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// POST /api/recognition/generate
  Future<Map<String, dynamic>> generate({
    required String token,
    required List<String> wordSequence,
    String? expressionContext,
  }) async {
    try {
      final response = await _dio.post(
        '$baseUrl/generate',
        data: {
          'word_sequence': wordSequence,
          if (expressionContext != null) 'expression_context': expressionContext,
        },
        options: _authHeader(token),
      );
      if (response.statusCode == 200) {
        return {'success': true, 'urdu_sentence': response.data['urdu_sentence']};
      }
    } on DioException catch (e) {
      return {'success': false, 'message': _errorMessage(e)};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  String _errorMessage(DioException e) {
    if (e.response?.statusCode == 401) {
      return 'Session expired, please log in again';
    } else if (e.response?.data is Map && e.response?.data['error'] != null) {
      return e.response!.data['error'].toString();
    }
    return e.response == null ? offlineMessage : 'Cannot connect to server';
  }
}
