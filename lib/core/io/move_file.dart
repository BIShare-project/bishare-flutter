import 'dart:io';

import 'preserve_mtime.dart';

/// Moves [file] to the path [to], also onto another volume (a folder of the
/// user's own on a second disk or an SD card), where a rename is not possible.
/// Keeps its date.
Future<File> moveFile(File file, String to) async {
  try {
    return await file.rename(to);
  } on FileSystemException {
    final modified = mtimeOf(file);
    final copy = await file.copy(to);
    await applyReceivedMtime(copy, modified);
    await file.delete();
    return copy;
  }
}
