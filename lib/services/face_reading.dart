/// The latest face seen by the camera: 68 landmarks as 136 numbers
/// (x1, y1, x2, y2, ... in camera pixels), plus a small 64 x 64 grey picture
/// of the face (base64 text) for the server's expression CNN (SRDS FR-20).
class FaceReading {
  final bool detected;
  final List<double> points; // 136 numbers when detected, otherwise empty
  final String? crop; // base64 of 64 x 64 grey bytes, or null

  const FaceReading({required this.detected, required this.points, this.crop});

  static const none = FaceReading(detected: false, points: []);
}
