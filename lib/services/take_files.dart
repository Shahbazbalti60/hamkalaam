/// Deleting recorded take videos on the phone (the app never keeps them).
/// Browser build: nothing to delete.
library;

export 'take_files_stub.dart' if (dart.library.io) 'take_files_io.dart';
