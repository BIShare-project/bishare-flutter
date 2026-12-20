import 'dart:io';

import 'package:bishare/core/io/scratch_dir.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('inside-'));
  tearDown(() => dir.delete(recursive: true));

  test('a file in the folder, also through a link to it', () {
    final cache = Directory('${dir.path}/cache')..createSync();
    final file = File('${cache.path}/a/b.jpg')..createSync(recursive: true);
    final link = Link('${dir.path}/link')..createSync(cache.path);
    expect(isInside(file.path, [cache]), isTrue);
    expect(isInside('${link.path}/a/b.jpg', [cache]), isTrue);
    expect(isInside(file.path, [Directory(link.path)]), isTrue);
  }, skip: Platform.isWindows ? 'links need rights there' : null);

  test('a neighbour whose name only starts the same is not inside', () {
    final cache = Directory('${dir.path}/cache')..createSync();
    final other = File('${dir.path}/cache-mine/b.jpg')
      ..createSync(recursive: true);
    expect(isInside(other.path, [cache]), isFalse);
    expect(isInside(other.path, const []), isFalse);
  });
}
