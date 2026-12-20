import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'room_e2e.dart';

/// The keys of one saved room, all derived from its room key: 32 random bytes
/// every member holds and nobody else does. Nothing between the members of a
/// saved room travels in the clear, and a device that cannot seal a message
/// gets no answer.
///
///   tag      b64u(HKDF(K, 32×0x00, "bishare-saved-room-tag-v1", 16))
///   message  nonce12 ‖ AES-256-GCM(HKDF(K, 32×0x00, "bishare-saved-room-msg-v1", 32),
///              nonce, utf8(JSON), aad = "req|tag" or "res|tag|request id")
///   file     HKDF(K, utf8(request id) ‖ salt, "bishare-saved-room-file-v1", 32)
class SavedRoomKeys {
  SavedRoomKeys._(this.roomKey, this.tag, this._messageKey);

  final Uint8List roomKey;

  /// Names the room on the network and in the database; it says nothing
  /// about the key.
  final String tag;
  final Uint8List _messageKey;

  static const _tagInfo = 'bishare-saved-room-tag-v1';
  static const _messageInfo = 'bishare-saved-room-msg-v1';
  static const _fileInfo = 'bishare-saved-room-file-v1';

  static Future<SavedRoomKeys> of(List<int> roomKey) async {
    if (roomKey.length != 32) {
      throw ArgumentError.value(roomKey.length, 'roomKey', 'must be 32 bytes');
    }
    final zeros = Uint8List(32);
    return SavedRoomKeys._(
      Uint8List.fromList(roomKey),
      RoomE2E.b64u(await RoomE2E.hkdf(roomKey, zeros, _tagInfo, 16)),
      await RoomE2E.hkdf(roomKey, zeros, _messageInfo, 32),
    );
  }

  Future<Uint8List> sealRequest(Map<String, Object?> body) =>
      _sealJson(body, 'req|$tag');

  /// The request in [sealed], or null when no member of this room sealed it.
  Future<Map<String, dynamic>?> openRequest(Uint8List sealed) =>
      _openJson(sealed, 'req|$tag');

  Future<Uint8List> sealReply(String requestId, Map<String, Object?> body) =>
      _sealJson(body, 'res|$tag|$requestId');

  /// The answer to the request [requestId], or null when it is not that.
  Future<Map<String, dynamic>?> openReply(String requestId, Uint8List sealed) =>
      _openJson(sealed, 'res|$tag|$requestId');

  /// The key of one download. [salt] is the sender's, so asking twice with
  /// one request id never encrypts two files under the same key.
  Future<Uint8List> fileKey(String requestId, List<int> salt) =>
      RoomE2E.hkdf(roomKey, [...utf8.encode(requestId), ...salt], _fileInfo, 32);

  Future<Uint8List> _sealJson(Map<String, Object?> body, String aad) =>
      RoomE2E.seal(_messageKey, utf8.encode(jsonEncode(body)), aad);

  Future<Map<String, dynamic>?> _openJson(Uint8List sealed, String aad) async {
    try {
      final plain = await RoomE2E.open(_messageKey, sealed, aad);
      final body = jsonDecode(utf8.decode(plain));
      return body is Map<String, dynamic> ? body : null;
    } on RoomKeyException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

/// The check people make when a device joins a saved room: both screens show
/// the same number. The newcomer commits to its key before it sees the
/// member's, so a device between the two cannot try keys until the numbers
/// match; it has one guess in a million.
abstract final class RoomPairing {
  static const _commitInfo = 'bishare-saved-room-commit-v1';
  static const _numberInfo = 'bishare-saved-room-number-v1';

  static Future<String> commit(List<int> publicKey, List<int> nonce) async {
    final hash = await Sha256().hash([
      ...utf8.encode(_commitInfo),
      ...publicKey,
      ...nonce,
    ]);
    return RoomE2E.b64u(hash.bytes);
  }

  static Future<bool> holds(
    String commitment,
    List<int> publicKey,
    List<int> nonce,
  ) async => commitment == await commit(publicKey, nonce);

  static Future<String> number({
    required String code,
    required List<int> joinerPub,
    required List<int> joinerNonce,
    required List<int> memberPub,
    required List<int> memberNonce,
  }) async {
    final bytes = await RoomE2E.hkdf(
      [...joinerPub, ...memberPub],
      [...joinerNonce, ...memberNonce, ...utf8.encode(code)],
      _numberInfo,
      8,
    );
    // 64 bits folded to six digits: the bias is far below one in a billion.
    var n = BigInt.zero;
    for (final b in bytes) {
      n = (n << 8) | BigInt.from(b);
    }
    return (n % BigInt.from(1000000)).toString().padLeft(6, '0');
  }
}
