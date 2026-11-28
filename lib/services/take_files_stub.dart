/// Browser build: recorded takes are not files, nothing to delete.
Future<bool> deleteTakeFile(String path) async => false;

Future<int> sweepTakeLeftovers(String folder, {Set<String> keep = const {}}) async => 0;

String? takeFolder(String path) => null;
