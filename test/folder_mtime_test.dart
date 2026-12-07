import 'dart:io';

import 'package:bishare/core/io/preserve_mtime.dart';
import 'package:flutter_test/flutter_test.dart';

/// A folder downloaded from the Drive (or uploaded to it) keeps its own
/// "Date modified", as files do.
void main() {
  test('a folder takes the date it is given, and keeps it', () async {
    final tmp = await Directory.systemTemp.createTemp('folder-mtime');
    addTearDown(() => tmp.delete(recursive: true));
    final d = await Directory('${tmp.path}/Trip 2024: Bali?').create();
    final when = DateTime(2024, 3, 9, 14, 21, 37);

    await applyDirectoryMtime(d, when.millisecondsSinceEpoch);

    expect(d.statSync().modified, when);
    expect(mtimeOfDirectory(d), when.millisecondsSinceEpoch);
    // Unknown dates leave it alone.
    await applyDirectoryMtime(d, 0);
    expect(d.statSync().modified, when);
  }, skip: Platform.isMacOS || Platform.isLinux || Platform.isWindows ? false : 'computers only');
}
