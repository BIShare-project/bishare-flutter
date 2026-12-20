import 'dart:io';
import 'dart:typed_data';

import 'package:bishare/core/constants/protocol.dart';
import 'package:bishare/features/room/data/saved_room_crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/saved_room_device.dart';

void main() {
  var now = DateTime(2026, 12, 20, 9);
  final started = <RoomDevice>[];
  final http = Dio(
    BaseOptions(responseType: ResponseType.bytes, validateStatus: (_) => true),
  );

  setUp(() => now = DateTime(2026, 12, 20, 9));
  tearDown(() async {
    for (final d in started) {
      await d.dispose();
    }
    started.clear();
  });

  Future<RoomDevice> device(String name) async {
    final d = await RoomDevice.start(name, () => now);
    started.add(d);
    return d;
  }

  /// [other] gets the key of [from]'s room, as joining does.
  Future<void> give(RoomDevice from, RoomDevice other) => other.rooms.add(
    from.keys.keys[from.room.tag]!,
    name: from.room.name,
    via: from.at(from.port),
  );

  Future<(RoomDevice, RoomDevice)> pair() async {
    final phone = await device('phone');
    final laptop = await device('laptop');
    await phone.rooms.create('Home');
    await give(phone, laptop);
    phone.sees(laptop);
    laptop.sees(phone);
    await eventually(
      () =>
          phone.present.contains('laptop') && laptop.present.contains('phone'),
      reason: 'both devices see each other in the room',
    );
    return (phone, laptop);
  }

  group('a room stays', () {
    test('after the app is closed and opened again', () async {
      final phone = await device('phone');
      await phone.rooms.create('Home');
      final tag = phone.room.tag;
      await phone.sleep();
      await phone.wake();
      expect(phone.room.name, 'Home');
      expect(phone.room.tag, tag);
      expect(phone.room.active, isFalse);
    });

    test(
      'when the other device goes quiet, and is active again after',
      () async {
        final (phone, laptop) = await pair();
        await laptop.sleep();
        now = now.add(const Duration(hours: 9));
        await phone.rooms.tick();
        expect(phone.room.active, isFalse);
        expect(phone.room.members.single.fingerprint, 'laptop');

        await laptop.wake();
        await laptop.rooms.tick();
        await eventually(() => phone.room.active && laptop.room.active);
      },
    );

    test('and waits once the other device has left the network', () async {
      final (phone, laptop) = await pair();
      await laptop.sleep();
      phone.losesSightOf(laptop);
      await eventually(() => !phone.room.active);
      await laptop.wake();
      phone.sees(laptop);
      await eventually(() => phone.room.active);
    });

    test('and active while discovery starts again', () async {
      final (phone, laptop) = await pair();
      final shown = <bool>[];
      final sub = phone.rooms.changes.listen((r) => shown.add(r.single.active));
      phone.losesSightOf(laptop);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      phone.sees(laptop);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await sub.cancel();
      expect(shown, isNot(contains(false)));
      expect(phone.room.active, isTrue);
    });

    test('when the other device has a new address', () async {
      final (phone, laptop) = await pair();
      await laptop.sleep();
      laptop.port = 0; // the next start takes another port
      await laptop.wake();
      phone.losesSightOf(laptop);
      phone.sees(laptop);
      await eventually(() => phone.room.active);
    });
  });

  group('what one device changes reaches the others', () {
    test(
      'a shared file appears, and goes when its owner takes it back',
      () async {
        final (phone, laptop) = await pair();
        final file = phone.makeFile('trip.jpg');
        await phone.rooms.share(phone.room.tag, file.path, mime: 'image/jpeg');
        await eventually(() => laptop.fileNames.contains('trip.jpg'));
        final seen = laptop.room.files.single;
        expect(seen.mine, isFalse);
        expect(seen.available, isTrue);
        expect(seen.file.size, 5);
        expect(seen.file.ownerAlias, 'phone');
        expect(phone.room.files.single.mine, isTrue);

        await phone.rooms.unshare(phone.room.tag, seen.file.id);
        await eventually(() => laptop.fileNames.isEmpty);
        expect(
          file.existsSync(),
          isTrue,
          reason: 'the original is never touched',
        );
      },
    );

    test(
      'files of a device that is away stay listed, but not available',
      () async {
        final (phone, laptop) = await pair();
        await laptop.rooms.share(
          laptop.room.tag,
          laptop.makeFile('plan.pdf').path,
          mime: 'application/pdf',
        );
        await eventually(() => phone.fileNames.contains('plan.pdf'));
        await laptop.sleep();
        now = now.add(const Duration(hours: 1));
        await phone.rooms.tick();
        expect(phone.room.files.single.available, isFalse);

        // Still there after a restart with nobody around.
        await phone.sleep();
        await phone.wake();
        expect(phone.fileNames, ['plan.pdf']);
      },
    );

    test(
      'a file shared while the other was away arrives when it is back',
      () async {
        final (phone, laptop) = await pair();
        await laptop.sleep();
        await phone.rooms.share(
          phone.room.tag,
          phone.makeFile('late.txt').path,
          mime: 'text/plain',
        );
        await laptop.wake();
        await laptop.rooms.tick();
        await eventually(() => laptop.fileNames.contains('late.txt'));
      },
    );

    test('the latest name wins, also one given while apart', () async {
      final (phone, laptop) = await pair();
      await phone.rooms.rename(phone.room.tag, 'House');
      await eventually(() => laptop.room.name == 'House');

      await laptop.sleep();
      now = now.add(const Duration(minutes: 1));
      await phone.rooms.rename(phone.room.tag, 'Older');
      await phone.sleep();
      await laptop.wake();
      now = now.add(const Duration(minutes: 1));
      await laptop.rooms.rename(laptop.room.tag, 'Newer');
      await phone.wake();
      expect(phone.room.name, 'Older');
      await eventually(
        () => phone.room.name == 'Newer' && laptop.room.name == 'Newer',
      );
    });

    test('a third device is known through either of the others', () async {
      final (phone, laptop) = await pair();
      final tablet = await device('tablet');
      await give(phone, tablet);
      await eventually(() => phone.present.contains('tablet'));
      await eventually(
        () => laptop.room.members.any((m) => m.fingerprint == 'tablet'),
      );
      await eventually(
        () => tablet.room.members.any((m) => m.fingerprint == 'laptop'),
      );
    });
  });

  group('auto-delete', () {
    test('the room goes everywhere when its time is up', () async {
      final (phone, laptop) = await pair();
      await phone.rooms.setExpiry(
        phone.room.tag,
        now.add(const Duration(hours: 1)),
      );
      await eventually(() => laptop.room.expiresAt != null);

      now = now.add(const Duration(minutes: 59));
      await phone.rooms.tick();
      expect(phone.rooms.rooms, hasLength(1));

      now = now.add(const Duration(minutes: 2));
      await phone.rooms.tick();
      await laptop.rooms.tick();
      expect(phone.rooms.rooms, isEmpty);
      expect(laptop.rooms.rooms, isEmpty);
      expect(phone.keys.keys, isEmpty);
    });

    test('also when the app was closed at that time', () async {
      final phone = await device('phone');
      await phone.rooms.create(
        'Meeting',
        expiresAt: now.add(const Duration(hours: 1)),
      );
      await phone.sleep();
      now = now.add(const Duration(hours: 2));
      await phone.wake();
      expect(phone.rooms.rooms, isEmpty);
    });

    test('can be taken back', () async {
      final (phone, laptop) = await pair();
      await phone.rooms.setExpiry(
        phone.room.tag,
        now.add(const Duration(hours: 1)),
      );
      await eventually(() => laptop.room.expiresAt != null);
      now = now.add(const Duration(minutes: 5));
      await laptop.rooms.setExpiry(laptop.room.tag, null);
      await eventually(() => phone.room.expiresAt == null);
      now = now.add(const Duration(days: 30));
      await phone.rooms.tick();
      expect(phone.rooms.rooms, hasLength(1));
    });
  });

  group('deleting a room', () {
    test(
      'removes it here only; the others keep it without this device',
      () async {
        final (phone, laptop) = await pair();
        await phone.rooms.share(
          phone.room.tag,
          phone.makeFile('a.txt').path,
          mime: 'text/plain',
        );
        await eventually(() => laptop.fileNames.isNotEmpty);
        await phone.rooms.delete(phone.room.tag);
        expect(phone.rooms.rooms, isEmpty);
        expect(phone.keys.keys, isEmpty);
        await eventually(() => laptop.room.members.isEmpty);
        expect(laptop.fileNames, isEmpty);
        expect(laptop.rooms.rooms, hasLength(1));
      },
    );

    test('is not what a device that is still starting says', () async {
      final (phone, laptop) = await pair();
      await laptop.rooms.share(
        laptop.room.tag,
        laptop.makeFile('plan.pdf').path,
        mime: 'application/pdf',
      );
      await eventually(() => phone.fileNames.isNotEmpty);
      await laptop.sleep();
      await laptop.answerBeforeStart();
      now = now.add(const Duration(minutes: 1));
      await phone.rooms.tick();
      expect(phone.room.members.single.fingerprint, 'laptop');
      expect(phone.fileNames, ['plan.pdf']);
    });

    test('is not what a device that cannot read its key yet says', () async {
      final (phone, laptop) = await pair();
      await laptop.sleep();
      final key = laptop.keys.keys.remove(phone.room.tag)!;
      await laptop.wake();
      now = now.add(const Duration(minutes: 1));
      await phone.rooms.tick();
      expect(phone.room.members.single.fingerprint, 'laptop');

      // Unlocked: the room is back without starting the app again.
      laptop.keys.keys[phone.room.tag] = key;
      await laptop.rooms.tick();
      await eventually(() => laptop.rooms.rooms.length == 1);
      await eventually(() => phone.room.active);
    });

    test('is noticed later by a device that was away', () async {
      final (phone, laptop) = await pair();
      await laptop.sleep();
      await phone.rooms.delete(phone.room.tag);
      await laptop.wake();
      await laptop.rooms.tick();
      await eventually(() => laptop.room.members.isEmpty);
    });

    test("keeps originals and deletes only the room's own copies", () async {
      final phone = await device('phone');
      await phone.rooms.create('Home');
      final original = phone.makeFile('original.txt');
      final picked = phone.makeFile('picked.txt', temporary: true);
      await phone.rooms.share(
        phone.room.tag,
        original.path,
        mime: 'text/plain',
      );
      await phone.rooms.share(phone.room.tag, picked.path, mime: 'text/plain');
      final copies = Directory(
        '${phone.dir.path}/rooms',
      ).listSync(recursive: true).whereType<File>().toList();
      expect(copies.single.readAsStringSync(), 'hello');
      expect(picked.existsSync(), isFalse, reason: 'moved, not copied twice');
      expect(phone.fileNames, containsAll(['original.txt', 'picked.txt']));

      await phone.rooms.delete(phone.room.tag);
      expect(copies.single.existsSync(), isFalse);
      expect(original.existsSync(), isTrue);
    });
  });

  group('only members', () {
    Future<Response<List<int>>> post(
      RoomDevice to,
      String tag,
      List<int> body,
    ) => http.post<List<int>>(
      'http://127.0.0.1:${to.port}${BIShareApi.savedRoomMessage}',
      data: Stream.value(Uint8List.fromList(body)),
      options: Options(headers: {BIShareApi.savedRoomHeader: tag}),
    );

    test('a device without the key learns nothing', () async {
      final (phone, _) = await pair();
      final stranger = await SavedRoomKeys.of(Uint8List(32));
      final sealed = await stranger.sealRequest({
        'v': 1,
        'op': 'sync',
        'rid': 'x',
        'from': 'laptop',
        'to': 'phone',
      });
      final res = await post(phone, phone.room.tag, sealed);
      expect(res.statusCode, 403);
      expect(String.fromCharCodes(res.data!), isNot(contains('Home')));
      expect((await post(phone, phone.room.tag, [1, 2, 3])).statusCode, 403);
    });

    test('a message for another member is refused', () async {
      final (phone, _) = await pair();
      final keys = await SavedRoomKeys.of(phone.keys.keys[phone.room.tag]!);
      final sealed = await keys.sealRequest({
        'v': 1,
        'op': 'sync',
        'rid': 'x',
        'n': 1 << 50,
        'from': 'laptop',
        'to': 'tablet',
      });
      expect((await post(phone, keys.tag, sealed)).statusCode, 403);
    });

    test('a recorded message sent again changes nothing', () async {
      final (phone, laptop) = await pair();
      final keys = await SavedRoomKeys.of(phone.keys.keys[phone.room.tag]!);
      Future<int?> say(int n, String name) async => (await post(
        phone,
        keys.tag,
        await keys.sealRequest({
          'v': 1,
          'op': 'sync',
          'rid': 'r$n',
          'n': n,
          'from': 'laptop',
          'to': 'phone',
          'port': laptop.port,
          'alias': name,
          'type': 'mobile',
          'at': 1,
        }),
      )).statusCode;
      const later = 1 << 50;
      expect(await say(later, 'New name'), 200);
      expect(await say(later, 'New name'), 409);
      expect(await say(later - 1, 'Old name'), 409);
      expect(phone.room.members.single.alias, 'New name');
    });

    test('a file id that is no id is left out', () async {
      // The id becomes part of a file name here.
      final (phone, laptop) = await pair();
      final keys = await SavedRoomKeys.of(phone.keys.keys[phone.room.tag]!);
      final sealed = await keys.sealRequest({
        'v': 1,
        'op': 'sync',
        'rid': 'r',
        'n': 1 << 50,
        'from': 'laptop',
        'to': 'phone',
        'port': laptop.port,
        'rev': 1 << 50,
        'files': [
          {
            'id': '../../../x',
            'name': 'a.txt',
            'type': 't',
            'size': 1,
            'at': 1,
          },
          {'id': '', 'name': 'b.txt', 'type': 't', 'size': 1, 'at': 1},
          {'id': 'a' * 65, 'name': 'c.txt', 'type': 't', 'size': 1, 'at': 1},
          {'id': 'Good_id-1', 'name': 'd.txt', 'type': 't', 'size': 1, 'at': 1},
        ],
      });
      expect((await post(phone, keys.tag, sealed)).statusCode, 200);
      expect(phone.fileNames, ['d.txt']);
    });

    test(
      'another device at the old address does not end a membership',
      () async {
        final (phone, laptop) = await pair();
        final tv = await device('tv');
        await laptop.sleep();
        phone.sees(laptop, port: tv.port); // the router gave the address away
        await phone.rooms.tick();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(phone.room.members.single.fingerprint, 'laptop');
      },
    );
  });
}
