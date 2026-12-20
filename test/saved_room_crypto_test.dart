import 'dart:typed_data';

import 'package:bishare/features/room/data/room_e2e.dart';
import 'package:bishare/features/room/data/saved_room_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// What protects a saved room: only a device that holds the room key can ask,
/// answer or read; and the number two people compare when a device joins.
void main() {
  final keyA = Uint8List.fromList(List.generate(32, (i) => i));
  final keyB = Uint8List.fromList(List.generate(32, (i) => i + 1));

  group('room keys', () {
    test('the same key gives the same tag, another key another tag', () async {
      final a = await SavedRoomKeys.of(keyA);
      final again = await SavedRoomKeys.of(keyA);
      final b = await SavedRoomKeys.of(keyB);
      expect(a.tag, again.tag);
      expect(a.tag, isNot(b.tag));
      expect(RoomE2E.fromB64u(a.tag), hasLength(16));
    });

    test('the tag does not give the key id of a cloud room away', () async {
      final a = await SavedRoomKeys.of(keyA);
      expect(a.tag, isNot(await RoomE2E.keyId(keyA)));
    });

    test('refuses a key of the wrong length', () {
      expect(SavedRoomKeys.of(Uint8List(16)), throwsArgumentError);
    });
  });

  group('messages', () {
    test('a member reads what another member sealed', () async {
      final sender = await SavedRoomKeys.of(keyA);
      final receiver = await SavedRoomKeys.of(keyA);
      final sealed = await sender.sealRequest({'op': 'sync', 'rid': 'r1'});
      expect(await receiver.openRequest(sealed), {'op': 'sync', 'rid': 'r1'});
    });

    test('a device without the key reads nothing', () async {
      final sender = await SavedRoomKeys.of(keyA);
      final stranger = await SavedRoomKeys.of(keyB);
      final sealed = await sender.sealRequest({'op': 'sync', 'rid': 'r1'});
      expect(await stranger.openRequest(sealed), isNull);
    });

    test('a changed byte, a cut message and junk are refused', () async {
      final keys = await SavedRoomKeys.of(keyA);
      final sealed = await keys.sealRequest({'op': 'sync', 'rid': 'r1'});
      final changed = Uint8List.fromList(sealed)..[20] ^= 1;
      expect(await keys.openRequest(changed), isNull);
      expect(await keys.openRequest(sealed.sublist(0, 10)), isNull);
      expect(await keys.openRequest(Uint8List(0)), isNull);
      expect(await keys.openRequest(Uint8List(200)), isNull);
    });

    test('an answer opens only for the request it answers', () async {
      final keys = await SavedRoomKeys.of(keyA);
      final reply = await keys.sealReply('r1', {'ok': true});
      expect(await keys.openReply('r1', reply), {'ok': true});
      expect(await keys.openReply('r2', reply), isNull);
    });

    test('a request is never taken for an answer', () async {
      final keys = await SavedRoomKeys.of(keyA);
      final request = await keys.sealRequest({'rid': 'r1'});
      expect(await keys.openReply('r1', request), isNull);
      expect(await keys.openRequest(await keys.sealReply('r1', {})), isNull);
    });
  });

  test('every download has its own key', () async {
    final keys = await SavedRoomKeys.of(keyA);
    final salt1 = Uint8List(16);
    final salt2 = Uint8List(16)..[0] = 1;
    final k = await keys.fileKey('r1', salt1);
    expect(k, hasLength(32));
    expect(await keys.fileKey('r1', salt1), k);
    expect(await keys.fileKey('r2', salt1), isNot(k));
    expect(await keys.fileKey('r1', salt2), isNot(k));
  });

  group('joining', () {
    final joinerPub = Uint8List.fromList(List.filled(32, 7));
    final memberPub = Uint8List.fromList(List.filled(32, 9));
    final joinerNonce = Uint8List.fromList(List.filled(16, 1));
    final memberNonce = Uint8List.fromList(List.filled(16, 2));

    Future<String> number({
      String code = 'ABCD',
      Uint8List? jPub,
      Uint8List? jNonce,
      Uint8List? mPub,
      Uint8List? mNonce,
    }) => RoomPairing.number(
      code: code,
      joinerPub: jPub ?? joinerPub,
      joinerNonce: jNonce ?? joinerNonce,
      memberPub: mPub ?? memberPub,
      memberNonce: mNonce ?? memberNonce,
    );

    test('both sides get the same six digits', () async {
      final n = await number();
      expect(n, matches(RegExp(r'^\d{6}$')));
      expect(await number(), n);
    });

    test('the number depends on everything either side said', () async {
      final other = Uint8List.fromList(List.filled(32, 8));
      final otherNonce = Uint8List.fromList(List.filled(16, 3));
      final all = {
        await number(),
        await number(code: 'ABCE'),
        await number(jPub: other),
        await number(mPub: other),
        await number(jNonce: otherNonce),
        await number(mNonce: otherNonce),
      };
      expect(all, hasLength(6));
    });

    test('a commitment holds only for the key and nonce it was made of', () async {
      final c = await RoomPairing.commit(joinerPub, joinerNonce);
      expect(await RoomPairing.holds(c, joinerPub, joinerNonce), isTrue);
      expect(await RoomPairing.holds(c, memberPub, joinerNonce), isFalse);
      expect(await RoomPairing.holds(c, joinerPub, memberNonce), isFalse);
      expect(await RoomPairing.holds('', joinerPub, joinerNonce), isFalse);
    });
  });
}
