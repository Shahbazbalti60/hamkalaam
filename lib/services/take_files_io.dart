import 'dart:io';

/// Phone: deletes one recorded take video. Returns true if it was deleted.
Future<bool> deleteTakeFile(String path) async {
  try {
    final f = File(path);
    if (await f.exists()) {
      await f.delete();
      return true;
    }
  } catch (_) {}
  return false;
}

/// Deletes leftover take videos of the camera plugin in [folder]
/// (it names them `REC…….mp4` in the app's cache folder), for example
/// from a take that was interrupted when the app closed. Files in [keep] stay.
/// Returns how many files were deleted.
Future<int> sweepTakeLeftovers(String folder, {Set<String> keep = const {}}) async {
  int n = 0;
  try {
    final dir = Directory(folder);
    if (!await dir.exists()) return 0;
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.isEmpty ? '' : e.uri.pathSegments.last;
      if (!name.startsWith('REC') || !name.toLowerCase().endsWith('.mp4')) continue;
      if (keep.contains(e.path)) continue;
      try {
        await e.delete();
        n++;
      } catch (_) {}
    }
  } catch (_) {}
  return n;
}

/// The folder of a take file.
String? takeFolder(String path) => File(path).parent.path;
