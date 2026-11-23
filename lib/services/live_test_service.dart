import '../config/app_config.dart';
import 'api_client.dart';
import 'package:dio/dio.dart';

/// Live Accuracy Test (admin only): talks to /api/admin/live-test/*.
///
/// TEST ONLY - the clips saved here are never used for training.
/// Only MediaPipe landmarks are sent (no video, no picture).
class LiveTestService {
  final Dio _dio = ApiClient.create();

  static String get baseUrl => '${AppConfig.apiHost}/api/admin/live-test';

  Options _auth(String token) => Options(
        headers: {'Authorization': 'Bearer $token'},
        receiveTimeout: const Duration(seconds: 30),
        sendTimeout: const Duration(seconds: 30),
      );

  /// POST /clip - recognises one sign and saves it with the TRUE word.
  /// Returns {'success': true, 'data': {...guess, confidence, top3, correct...}}
  /// or {'success': false, 'message': ..., 'noHand': bool}.
  Future<Map<String, dynamic>> saveClip({
    required String token,
    required String trueWord,
    required List<List<double>> frames,
    required String camera,
    int? rawCount,
    int? durationMs,
    int? handFrames,
  }) async {
    try {
      final r = await _dio.post(
        '$baseUrl/clip',
        data: {
          'true_word': trueWord,
          'frames': frames,
          'camera': camera,
          if (rawCount != null) 'raw_count': rawCount,
          if (durationMs != null) 'duration_ms': durationMs,
          if (handFrames != null) 'hand_frames': handFrames,
        },
        options: _auth(token),
      );
      if ((r.statusCode == 201 || r.statusCode == 200) && r.data is Map) {
        return {'success': true, 'data': Map<String, dynamic>.from(r.data)};
      }
    } on DioException catch (e) {
      final noHand = e.response?.data is Map && e.response?.data['reason'] == 'no_hand';
      return {'success': false, 'message': _errorMessage(e), 'noHand': noHand};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// GET /summary - live accuracy for the current model.
  Future<Map<String, dynamic>> getSummary(String token) async {
    try {
      final r = await _dio.get('$baseUrl/summary', options: _auth(token));
      if (r.statusCode == 200 && r.data is Map) {
        return {'success': true, 'data': Map<String, dynamic>.from(r.data)};
      }
    } on DioException catch (e) {
      return {'success': false, 'message': _errorMessage(e)};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// DELETE /clip/<id> - removes one bad recording.
  Future<Map<String, dynamic>> deleteClip(String token, String id) async {
    try {
      final r = await _dio.delete('$baseUrl/clip/$id', options: _auth(token));
      if (r.statusCode == 200) return {'success': true};
    } on DioException catch (e) {
      return {'success': false, 'message': _errorMessage(e)};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  String _errorMessage(DioException e) {
    if (e.response?.statusCode == 401) return 'Session expired, please log in again';
    if (e.response?.statusCode == 403) return 'Admin access required';
    if (e.response?.data is Map && e.response?.data['error'] != null) {
      return e.response!.data['error'].toString();
    }
    return 'Cannot connect to server';
  }
}
