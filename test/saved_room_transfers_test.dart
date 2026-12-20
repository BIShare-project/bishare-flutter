import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bishare/core/constants/protocol.dart';
import 'package:bishare/core/server/receive_folders.dart';
import 'package:bishare/features/room/data/saved_room_crypto.dart';
import 'package:bishare/features/room/data/saved_room_transfers.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart' show Request;

import 'helpers/rust_test_lib.dart';
import 'helpers/saved_room_device.dart';

Uint8List _bytes(int length, [int seed = 7]) {
  final random = Random(seed);
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

Matcher throwsProblem(SavedRoomFileProblem reason) => throwsA(
  isA<SavedRoomFileException>().having((e) => e.reason, 'reason', reason),
);

void main() async {
  final rust = await initRustForTests();
  final skip = rust ? null : rustUnavailableReason;
  var now = DateTime(2026, 12, 20, 9);
  late RoomDevice phone;
  late RoomDevice laptop;

  setUp(() async {
    phone = await RoomDevice.start('phone', () => now);
    laptop = await RoomDevice.start('laptop', () => now);
    await phone.rooms.create('Home');
    await laptop.rooms.add(
      phone.keys.keys[phone.room.tag]!,
      name: 'Home',
      via: phone.at(phone.port),
    );
    await eventually(() => phone.room.active && laptop.room.active);
  });
  tearDown(() async {
    await phone.dispose();
    await laptop.dispose();
  });

  /// The laptop shares [bytes]; returns its id once the phone lists it.
  Future<String> shared(Uint8List bytes, {String name = 'clip.mp4'}) async {
    final f = File('${laptop.dir.path}/$name')..writeAsBytesSync(bytes);
    f.setLastModifiedSync(DateTime.utc(2024, 2, 3, 4, 5, 6));
    await laptop.rooms.share(laptop.room.tag, f.path, mime: 'video/mp4');
    await eventually(() => phone.fileNames.contains(name));
    return phone.room.files.firstWhere((x) => x.file.fileName == name).file.id;
  }

  Future<File> fetch(String id) =>
      phone.rooms.transfers.download(phone.room.tag, id);

  /// The laptop goes away for good once 2 MB of file [id] have arrived.
  Future<void> leavesHalfway(String id) async {
    laptop.holdAfter = 4 * 1024 * 1024;
    final failed = expectLater(
      fetch(id),
      throwsProblem(SavedRoomFileProblem.away),
    );
    await eventually(
      () => phone.partSizes.any((size) => size >= 2 * 1024 * 1024),
    );
    await laptop.sleep();
    await failed;
  }

  test(
    'a file arrives whole, with its name and date, and is in the Inbox',
    () async {
      final bytes = _bytes(3 * 1024 * 1024 + 1234);
      final file = await fetch(await shared(bytes));
      expect(file.readAsBytesSync(), bytes);
      expect(file.uri.pathSegments.last, 'clip.mp4');
      expect(
        file.lastModifiedSync().toUtc(),
        DateTime.utc(2024, 2, 3, 4, 5, 6),
      );
      final entry = phone.received.single;
      expect(entry.savedPath, file.path);
      expect(entry.senderAlias, 'laptop');
      expect(entry.size, bytes.length);
      expect(entry.encrypted, isTrue);
      expect(phone.savedNames, [
        'clip.mp4',
      ], reason: 'nothing else left behind');
    },
    skip: skip,
  );

  test('empty and exactly one block long', () async {
    for (final size in [0, 1024 * 1024]) {
      final file = await fetch(await shared(_bytes(size), name: '$size.mp4'));
      expect(file.lengthSync(), size);
    }
  }, skip: skip);

  test('a name already taken gets another, nothing is overwritten', () async {
    final id = await shared(_bytes(10));
    final first = await fetch(id);
    final second = await fetch(id);
    expect(second.path, isNot(first.path));
    expect(first.existsSync() && second.existsSync(), isTrue);
  }, skip: skip);

  test('progress grows to the full size, then the transfer is gone', () async {
    final id = await shared(_bytes(5 * 1024 * 1024));
    final seen = <int>[];
    final transfers = phone.rooms.transfers.active;
    void note() {
      for (final t in transfers.value) {
        expect(t.total, 5 * 1024 * 1024);
        expect(t.fileId, id);
        expect(t.sending, isFalse);
        seen.add(t.done);
      }
    }

    transfers.addListener(note);
    await fetch(id);
    transfers.removeListener(note);
    expect(seen, isNotEmpty);
    expect(seen, [...seen]..sort());
    expect(transfers.value, isEmpty);
  }, skip: skip);

  test('the device that sends knows it is sending', () async {
    final id = await shared(_bytes(5 * 1024 * 1024));
    var sending = false;
    final transfers = laptop.rooms.transfers.active;
    void note() => sending |= transfers.value.any((t) => t.sending);
    transfers.addListener(note);
    await fetch(id);
    expect(sending, isTrue);
    await eventually(() => transfers.value.isEmpty);
    transfers.removeListener(note);
  }, skip: skip);

  test('a cut connection continues where it stopped', () async {
    final bytes = _bytes(6 * 1024 * 1024);
    final id = await shared(bytes);
    laptop.cutAfter = 4 * 1024 * 1024;
    final file = await fetch(id);
    expect(file.readAsBytesSync(), bytes);
    expect(laptop.served, hasLength(2));
    expect(laptop.served.last, lessThan(4 * 1024 * 1024));
  }, skip: skip);

  test('what arrived is kept when the other device leaves', () async {
    final bytes = _bytes(6 * 1024 * 1024);
    final id = await shared(bytes);
    await leavesHalfway(id);

    await laptop.wake();
    laptop.served.clear();
    final file = await fetch(id);
    expect(file.readAsBytesSync(), bytes);
    expect(laptop.served.single, lessThan(4 * 1024 * 1024 + 1024));
  }, skip: skip);

  test('a file changed meanwhile is not glued to the old part', () async {
    final id = await shared(_bytes(6 * 1024 * 1024));
    await leavesHalfway(id);

    final changed = _bytes(5 * 1024 * 1024, 99);
    File('${laptop.dir.path}/clip.mp4').writeAsBytesSync(changed);
    await laptop.wake();
    expect((await fetch(id)).readAsBytesSync(), changed);
  }, skip: skip);

  test('a file its owner deleted says so', () async {
    final id = await shared(_bytes(10));
    File('${laptop.dir.path}/clip.mp4').deleteSync();
    await expectLater(fetch(id), throwsProblem(SavedRoomFileProblem.gone));
    expect(phone.savedNames, isEmpty);
    expect(phone.received, isEmpty);
  }, skip: skip);

  test('a file its owner may no longer read counts as gone', () async {
    final id = await shared(_bytes(10));
    final path = '${laptop.dir.path}/clip.mp4';
    Process.runSync('chmod', ['000', path]);
    await expectLater(fetch(id), throwsProblem(SavedRoomFileProblem.gone));
  }, skip: skip ?? (Platform.isWindows ? 'no chmod' : null));

  test('changed bytes are never saved', () async {
    final id = await shared(_bytes(3 * 1024 * 1024));
    laptop.tamper = (b) => b.length > 1000 ? ([...b]..[900] ^= 1) : b;
    await expectLater(fetch(id), throwsA(isA<SavedRoomFileException>()));
    expect(phone.savedNames.where((n) => !n.startsWith('.')), isEmpty);
    expect(phone.received, isEmpty);
  }, skip: skip);

  test('a download can be stopped, and leaves nothing', () async {
    final id = await shared(_bytes(20 * 1024 * 1024));
    final failing = fetch(id);
    final stopped = expectLater(
      failing,
      throwsProblem(SavedRoomFileProblem.stopped),
    );
    await eventually(() => phone.rooms.transfers.active.value.isNotEmpty);
    phone.rooms.transfers.stop(id);
    await stopped;
    expect(phone.savedNames, isEmpty);
    expect(phone.rooms.transfers.active.value, isEmpty);
  }, skip: skip);

  test('a preview goes to a temporary place and not to the Inbox', () async {
    final bytes = _bytes(1000);
    final id = await shared(bytes);
    final file = await phone.rooms.transfers.download(
      phone.room.tag,
      id,
      into: phone.temp,
    );
    expect(file.readAsBytesSync(), bytes);
    expect(file.path, startsWith(phone.temp.path));
    expect(phone.received, isEmpty);
    expect(phone.savedNames, isEmpty);
  }, skip: skip);

  test('a preview stays out of the folder chosen for its type', () async {
    final chosen = Directory('${phone.dir.path}/my videos');
    ReceiveFolders.custom = {'Videos': chosen.path};
    addTearDown(() => ReceiveFolders.custom = const {});
    final id = await shared(_bytes(1000));
    final file = await phone.rooms.transfers.download(
      phone.room.tag,
      id,
      into: phone.temp,
    );
    expect(file.path, startsWith(phone.temp.path));
    expect(chosen.existsSync(), isFalse);
  }, skip: skip);

  test('a name that points out of the folder stays inside it', () async {
    final bytes = _bytes(1000);
    final id = await shared(bytes);
    await laptop.db.savedRoomDao.putFile(
      (await laptop.db.savedRoomDao.load()).single.files.single
          .copyWith(name: '../../up.mp4')
          .toCompanion(false),
    );
    await laptop.sleep();
    now = now.add(const Duration(seconds: 1));
    await laptop.wake();
    // Another file makes the list of the laptop newer.
    await shared(_bytes(5), name: 'other.mp4');
    expect(phone.fileNames, contains('../../up.mp4'));
    final file = await fetch(id);
    expect(file.readAsBytesSync(), bytes);
    expect(file.path, startsWith(phone.saved.path));
    expect(file.path, isNot(contains('..')));
    final look = await phone.rooms.transfers.download(
      phone.room.tag,
      id,
      into: phone.temp,
    );
    expect(
      look.resolveSymbolicLinksSync(),
      startsWith(phone.temp.resolveSymbolicLinksSync()),
    );
  }, skip: skip);

  group('the start of a file that never finished goes', () {
    setUp(() async {
      await leavesHalfway(await shared(_bytes(6 * 1024 * 1024)));
      expect(phone.partSizes, hasLength(1));
    });

    test('with the room', () async {
      await phone.rooms.delete(phone.room.tag);
      expect(phone.partSizes, isEmpty);
    }, skip: skip);

    test('when its owner takes it out of the room', () async {
      now = now.add(const Duration(seconds: 1));
      await laptop.wake();
      await laptop.rooms.unshare(
        laptop.room.tag,
        laptop.room.files.single.file.id,
      );
      await eventually(() => phone.fileNames.isEmpty);
      await eventually(() => phone.partSizes.isEmpty);
    }, skip: skip);

    test('after a week, when the app starts', () async {
      final part = phone.saved.listSync().whereType<File>().single;
      await phone.sleep();
      await phone.wake();
      expect(part.existsSync(), isTrue, reason: 'still new');
      part.setLastModifiedSync(now.subtract(const Duration(days: 8)));
      await phone.sleep();
      await phone.wake();
      expect(part.existsSync(), isFalse);
    }, skip: skip);
  });

  test('a shared copy is found after the app folder moved', () async {
    final copy = laptop.makeFile('photo.heic', temporary: true);
    await laptop.rooms.share(laptop.room.tag, copy.path, mime: 'image/heic');
    expect(copy.existsSync(), isFalse, reason: 'kept by the room now');
    await eventually(() => phone.fileNames.contains('photo.heic'));

    await laptop.sleep();
    laptop.copies = laptop.copies.renameSync('${laptop.dir.path}/updated');
    now = now.add(const Duration(seconds: 1));
    await laptop.wake();
    final file = await fetch(phone.room.files.single.file.id);
    expect(file.readAsStringSync(), 'hello');
  }, skip: skip);

  test('a chosen file is opened again after the app was closed', () async {
    await laptop.sleep();
    laptop.sandboxed = true;
    now = now.add(const Duration(seconds: 1));
    await laptop.wake();
    final file = laptop.makeFile('report.pdf');
    await laptop.rooms.share(
      laptop.room.tag,
      file.path,
      mime: 'application/pdf',
    );
    await eventually(() => phone.fileNames.contains('report.pdf'));
    final id = phone.room.files.single.file.id;
    await fetch(id);
    expect(laptop.reopened, isEmpty, reason: 'still open since it was chosen');

    await laptop.sleep();
    file.renameSync('${file.path}.moved');
    now = now.add(const Duration(seconds: 1));
    await laptop.wake();
    expect((await fetch(id)).readAsStringSync(), 'hello');
    await fetch(id);
    expect(laptop.reopened, hasLength(1), reason: 'once is enough');
  }, skip: skip);

  test('deleting the room stops what is on its way', () async {
    final id = await shared(_bytes(20 * 1024 * 1024));
    final stopped = expectLater(
      fetch(id),
      throwsProblem(SavedRoomFileProblem.stopped),
    );
    await eventually(() => phone.rooms.transfers.active.value.isNotEmpty);
    await phone.rooms.delete(phone.room.tag);
    await stopped;
    expect(phone.savedNames, isEmpty);
  }, skip: skip);

  test('a device without the key gets no file', () async {
    final id = await shared(_bytes(10));
    final stranger = await SavedRoomKeys.of(Uint8List(32));
    final sealed = await stranger.sealRequest({
      'v': 1,
      'rid': 'x',
      'n': 1 << 50,
      'from': 'phone',
      'to': 'laptop',
      'id': id,
      'offset': 0,
    });
    final res = await Dio(BaseOptions(validateStatus: (_) => true))
        .post<String>(
          'http://127.0.0.1:${laptop.port}${BIShareApi.savedRoomFile}',
          data: Stream.value(sealed),
          options: Options(
            headers: {BIShareApi.savedRoomHeader: laptop.room.tag},
            responseType: ResponseType.plain,
          ),
        );
    expect(res.statusCode, 403);
    expect(laptop.served, isEmpty);
  }, skip: skip);

  test('asked while the app closes: not now, rather than gone', () async {
    // "Gone" would make the other device throw away what it has of the file.
    final id = await shared(_bytes(10));
    final keys = await SavedRoomKeys.of(laptop.keys.keys[laptop.room.tag]!);
    final sealed = await keys.sealRequest({
      'v': 1,
      'rid': 'x',
      'n': 1 << 50,
      'from': 'phone',
      'to': 'laptop',
      'id': id,
      'offset': 0,
    });
    final body = StreamController<List<int>>();
    final answer = laptop.rooms.handle(
      Request(
        'POST',
        Uri.parse('http://127.0.0.1${BIShareApi.savedRoomFile}'),
        headers: {BIShareApi.savedRoomHeader: laptop.room.tag},
        body: body.stream,
      ),
    );
    await laptop.sleep();
    body.add(sealed);
    await body.close();
    expect((await answer).statusCode, 503);
  }, skip: skip);
}
