import 'dart:convert';

import 'package:bishare/core/constants/protocol.dart';
import 'package:bishare/features/room/data/room_e2e.dart';
import 'package:bishare/features/room/data/saved_room_crypto.dart';
import 'package:bishare/features/room/data/saved_room_pairing.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/saved_room_device.dart';

void main() {
  var now = DateTime(2026, 12, 20, 9);
  final started = <RoomDevice>[];
  const soon = Duration(milliseconds: 300);

  tearDown(() async {
    for (final d in started) {
      await d.dispose();
    }
    started.clear();
    now = DateTime(2026, 12, 20, 9);
  });

  Future<RoomDevice> device(String name) async {
    final d = await RoomDevice.start(name, () => now);
    started.add(d);
    return d;
  }

  Future<(RoomDevice, RoomDevice)> twoDevices() async {
    final phone = await device('phone');
    final laptop = await device('laptop');
    await phone.rooms.create('Home');
    laptop.sees(phone);
    return (phone, laptop);
  }

  Future<JoinRequest> requestAt(RoomDevice d) async {
    await eventually(() => d.rooms.pairing.requests.value.isNotEmpty);
    return d.rooms.pairing.requests.value.single;
  }

  test('a device joins once a member allows it', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    expect(code, matches(RegExp(r'^[A-Z2-9]{4}$')));

    final join = (await laptop.rooms.pairing.ask(code, timeout: soon))!;
    final request = await requestAt(phone);
    expect(request.alias, 'laptop');
    expect(join.alias, 'phone');
    expect(join.number, request.number);
    expect(join.number, matches(RegExp(r'^\d{6}$')));
    expect(laptop.rooms.rooms, isEmpty, reason: 'not before it is allowed');

    await request.allow();
    final room = await join.done;
    expect(room?.name, 'Home');
    expect(laptop.keys.keys, phone.keys.keys);
    await eventually(
      () => laptop.present.contains('phone') && phone.present.contains('laptop'),
    );
    expect(phone.rooms.pairing.requests.value, isEmpty);
  });

  test('a small-letter code with spaces is the same code', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    final join = await laptop.rooms.pairing.ask(
      ' ${code.toLowerCase()} ',
      timeout: soon,
    );
    expect(join, isNotNull);
    join!.cancel();
  });

  test('a device that is refused gets nothing', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    final join = (await laptop.rooms.pairing.ask(code, timeout: soon))!;
    (await requestAt(phone)).deny();
    expect(await join.done, isNull);
    expect(laptop.rooms.rooms, isEmpty);
    expect(phone.rooms.pairing.requests.value, isEmpty);
  });

  test('a wrong code finds nothing and bothers nobody', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    final wrong = code == 'AAAA' ? 'BBBB' : 'AAAA';
    expect(await laptop.rooms.pairing.ask(wrong, timeout: soon), isNull);
    expect(phone.rooms.pairing.requests.value, isEmpty);
  });

  test('the code is worth nothing once the sheet is closed', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    phone.rooms.pairing.close();
    expect(await laptop.rooms.pairing.ask(code, timeout: soon), isNull);
  });

  test('closing the sheet refuses who is still waiting', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    final join = (await laptop.rooms.pairing.ask(code, timeout: soon))!;
    await requestAt(phone);
    phone.rooms.pairing.close();
    expect(await join.done, isNull);
  });

  test('a device that gives up disappears from the list', () async {
    final (phone, laptop) = await twoDevices();
    final code = phone.rooms.pairing.open(phone.room.tag);
    final join = (await laptop.rooms.pairing.ask(code, timeout: soon))!;
    await requestAt(phone);
    join.cancel();
    expect(await join.done, isNull);
    await eventually(() => phone.rooms.pairing.requests.value.isEmpty);
  });

  test('the other device may show up a moment later', () async {
    final phone = await device('phone');
    final laptop = await device('laptop');
    await phone.rooms.create('Home');
    final code = phone.rooms.pairing.open(phone.room.tag);
    final asking = laptop.rooms.pairing.ask(
      code,
      timeout: const Duration(seconds: 3),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    laptop.sees(phone);
    final join = await asking;
    expect(join, isNotNull);
    join!.cancel();
  });

  group('a device in the middle', () {
    final http = Dio(BaseOptions(validateStatus: (_) => true));
    Future<Response<dynamic>> say(RoomDevice to, Map<String, Object?> body) =>
        http.post<dynamic>(
          'http://127.0.0.1:${to.port}${BIShareApi.savedRoomJoin}',
          data: jsonEncode(body),
        );

    test('cannot put in another key than the one it committed to', () async {
      final (phone, _) = await twoDevices();
      final code = phone.rooms.pairing.open(phone.room.tag);
      final mine = await RoomE2E.newKeyPair();
      final other = await RoomE2E.newKeyPair();
      final nonce = RoomE2E.random(16);
      final hello = await say(phone, {
        'step': 'hello',
        'code': code,
        'fp': 'mallory',
        'alias': 'laptop',
        'type': 'desktop',
        'commit': await RoomPairing.commit(mine.publicKey, nonce),
      });
      expect(hello.statusCode, 200);
      final reveal = await say(phone, {
        'step': 'reveal',
        'id': (hello.data as Map)['id'],
        'pub': other.publicKeyB64,
        'nonce': RoomE2E.b64u(nonce),
      });
      expect(reveal.statusCode, 403);
      expect(phone.rooms.pairing.requests.value, isEmpty);
    });

    test('shows the two people different numbers', () async {
      final (phone, laptop) = await twoDevices();
      final mallory = await device('mallory');
      await mallory.rooms.create('Trap');
      // Mallory offers the laptop the same code, and asks the phone itself.
      final code = phone.rooms.pairing.open(phone.room.tag);
      mallory.rooms.pairing.open(mallory.room.tag, code: code);
      mallory.sees(phone);
      laptop
        ..losesSightOf(phone)
        ..sees(mallory);
      final fromMallory = (await mallory.rooms.pairing.ask(code, timeout: soon))!;
      final fromLaptop = (await laptop.rooms.pairing.ask(code, timeout: soon))!;
      final atPhone = await requestAt(phone);
      expect(atPhone.number, fromMallory.number);
      expect(fromLaptop.number, isNot(atPhone.number));
      fromMallory.cancel();
      fromLaptop.cancel();
    });

    test('never sees the key before someone allows it', () async {
      final (phone, _) = await twoDevices();
      final code = phone.rooms.pairing.open(phone.room.tag);
      final mine = await RoomE2E.newKeyPair();
      final nonce = RoomE2E.random(16);
      final hello = await say(phone, {
        'step': 'hello',
        'code': code,
        'fp': 'mallory',
        'alias': 'x',
        'type': 'desktop',
        'commit': await RoomPairing.commit(mine.publicKey, nonce),
      });
      final id = (hello.data as Map)['id'];
      expect('${hello.data}', isNot(contains('Home')));
      // Skipping the reveal does not help either.
      final wait = await say(phone, {'step': 'wait', 'id': id});
      expect(wait.statusCode, 403);
    });
  });
}
