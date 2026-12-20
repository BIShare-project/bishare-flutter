import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart' as dio;
import 'package:flutter/foundation.dart';
import 'package:shelf/shelf.dart';

import '../../../core/constants/cloud.dart' show ShareCodes;
import '../../../core/constants/protocol.dart';
import '../../../core/identity/device_identity.dart';
import '../../discovery/domain/discovered_device.dart';
import '../domain/saved_room.dart';
import 'room_e2e.dart';
import 'saved_room_crypto.dart';

/// A device that asks to be let into a room of ours. [number] is on its
/// screen too; someone looks at both and calls [allow] or [deny].
class JoinRequest {
  JoinRequest._({
    required this.id,
    required this.fingerprint,
    required this.alias,
    required this.deviceType,
    required this.number,
    required Future<void> Function() onAllow,
    required void Function() onDeny,
  }) : allow = onAllow,
       deny = onDeny;

  final String id;
  final String fingerprint;
  final String alias;
  final String deviceType;
  final String number;
  final Future<void> Function() allow;
  final void Function() deny;
}

/// Our own request to join a room, waiting for someone at [alias].
class PendingJoin {
  PendingJoin._({
    required this.alias,
    required this.number,
    required this.done,
    required void Function() onCancel,
  }) : cancel = onCancel;

  final String alias;
  final String number;

  /// The room, or null when refused, given up or out of time.
  final Future<SavedRoomView?> done;
  final void Function() cancel;
}

/// Letting a device into a saved room.
///
/// A member opens its "Add devices" sheet, which shows a short code that
/// works while the sheet is open. The code only finds the room. What lets the
/// newcomer in is a person who sees the same six digits on both screens:
///
///   1. hello   newcomer: code, its name, a commitment to its key
///              member:   its own key and nonce
///   2. reveal  newcomer: the key and nonce it committed to
///              both show RoomPairing.number
///   3. wait    newcomer asks until the person at the member decides; the
///              room key comes sealed to the newcomer's key (RoomE2E.grant)
class SavedRoomPairing {
  SavedRoomPairing({
    required DeviceIdentity identity,
    required Iterable<DiscoveredDevice> Function() nearby,
    required SavedRoomKeys? Function(String tag) keysOf,
    required String Function(String tag) nameOf,
    required Future<SavedRoomView> Function(
      Uint8List key,
      String name,
      DiscoveredDevice via,
    )
    join,
  }) : _identity = identity,
       _nearby = nearby,
       _keysOf = keysOf,
       _nameOf = nameOf,
       _join = join;

  final DeviceIdentity _identity;
  final Iterable<DiscoveredDevice> Function() _nearby;
  final SavedRoomKeys? Function(String tag) _keysOf;
  final String Function(String tag) _nameOf;
  final Future<SavedRoomView> Function(
    Uint8List key,
    String name,
    DiscoveredDevice via,
  )
  _join;

  final dio.Dio _dio = dio.Dio(
    dio.BaseOptions(
      connectTimeout: const Duration(seconds: 3),
      receiveTimeout: const Duration(seconds: 30),
      validateStatus: (_) => true,
    ),
  );

  /// How long one `wait` is held open, and how long a newcomer that stopped
  /// asking stays on the list.
  static const _hold = Duration(seconds: 15);
  static const _patience = Duration(seconds: 35);
  static const _maxRequests = 8;

  /// Who is waiting to be let in.
  final ValueNotifier<List<JoinRequest>> requests = ValueNotifier(const []);

  String? _tag;
  String _code = '';
  final Map<String, _Newcomer> _newcomers = {};

  void dispose() {
    close();
    _dio.close(force: true);
  }

  // ---- The member ----

  /// Lets devices ask to join [tag] with the code this returns, until
  /// [close].
  String open(String tag, {@visibleForTesting String? code}) {
    close();
    _tag = tag;
    return _code = code ?? _newCode();
  }

  void close() {
    _tag = null;
    _code = '';
    for (final n in _newcomers.values.toList()) {
      _settle(n, null);
    }
  }

  static String _newCode() {
    final random = Random.secure();
    const chars = ShareCodes.roomCharset;
    return String.fromCharCodes([
      for (var i = 0; i < ShareCodes.roomLength; i++)
        chars.codeUnitAt(random.nextInt(chars.length)),
    ]);
  }

  /// Answers [BIShareApi.savedRoomJoin].
  Future<Response> handle(Request request) async {
    if ((request.contentLength ?? 0) > 8192) return Response(413);
    final Object? said;
    try {
      said = jsonDecode(await request.readAsString());
    } on FormatException {
      return Response(400);
    }
    if (said is! Map) return Response(400);
    final id = said['id'];
    final newcomer = id is String ? _newcomers[id] : null;
    switch (said['step']) {
      case 'hello':
        return _hello(said);
      case 'reveal' when newcomer != null:
        return _reveal(newcomer, said);
      case 'wait' when newcomer != null && newcomer.request != null:
        return _wait(newcomer);
      case 'cancel' when newcomer != null:
        _settle(newcomer, null);
        return Response.ok(null);
    }
    return Response.forbidden(null);
  }

  Future<Response> _hello(Map<dynamic, dynamic> said) async {
    final tag = _tag;
    final commitment = said['commit'];
    final fingerprint = said['fp'];
    if (tag == null ||
        said['code'] != _code ||
        commitment is! String ||
        fingerprint is! String) {
      return Response.notFound(null);
    }
    if (_newcomers.length >= _maxRequests) return Response(429);
    final newcomer = _Newcomer(
      id: RoomE2E.b64u(RoomE2E.random(16)),
      tag: tag,
      code: _code,
      commitment: commitment,
      fingerprint: fingerprint,
      alias: _text(said['alias'], fingerprint),
      deviceType: _text(said['type'], 'mobile'),
      pair: await RoomE2E.newKeyPair(),
      nonce: RoomE2E.random(16),
    );
    _newcomers[newcomer.id] = newcomer;
    _expectAgain(newcomer);
    return _json({
      'id': newcomer.id,
      'pub': newcomer.pair.publicKeyB64,
      'nonce': RoomE2E.b64u(newcomer.nonce),
      'fp': _identity.fingerprint,
      'alias': _identity.alias,
      'type': _identity.deviceType,
    });
  }

  Future<Response> _reveal(_Newcomer n, Map<dynamic, dynamic> said) async {
    final pub = _bytes(said['pub'], 32);
    final nonce = _bytes(said['nonce'], 16);
    if (n.request != null ||
        pub == null ||
        nonce == null ||
        !await RoomPairing.holds(n.commitment, pub, nonce)) {
      _settle(n, null);
      return Response.forbidden(null);
    }
    final number = await RoomPairing.number(
      code: n.code,
      joinerPub: pub,
      joinerNonce: nonce,
      memberPub: n.pair.publicKey,
      memberNonce: n.nonce,
    );
    if (!_newcomers.containsKey(n.id)) return Response.forbidden(null);
    n.request = JoinRequest._(
      id: n.id,
      fingerprint: n.fingerprint,
      alias: n.alias,
      deviceType: n.deviceType,
      number: number,
      onAllow: () => _allow(n, pub),
      onDeny: () => _settle(n, null),
    );
    _expectAgain(n);
    _show();
    return _json(const {});
  }

  Future<void> _allow(_Newcomer n, Uint8List joinerPub) async {
    final keys = _keysOf(n.tag);
    if (keys == null) return _settle(n, null); // the room was deleted
    _settle(n, {
      'name': _nameOf(n.tag),
      'kid': await RoomE2E.keyId(keys.roomKey),
      'box': await RoomE2E.grant(
        keys.roomKey,
        n.id,
        n.pair,
        RoomE2E.b64u(joinerPub),
      ),
    });
  }

  Future<Response> _wait(_Newcomer n) async {
    _expectAgain(n);
    final answer = await n.answer.future.timeout(_hold, onTimeout: () => _later);
    if (identical(answer, _later)) return _json(const {'state': 'waiting'});
    if (answer == null) return Response.forbidden(null);
    return _json({'state': 'allowed', ...answer});
  }

  static const _later = <String, Object?>{};

  void _expectAgain(_Newcomer n) {
    n.patience?.cancel();
    n.patience = Timer(_patience, () => _settle(n, null));
  }

  /// Decided: [grant], or refused when null. The newcomer stays known a
  /// little longer, for the `wait` that fetches the answer.
  void _settle(_Newcomer n, Map<String, Object?>? grant) {
    if (n.answer.isCompleted) return;
    n.answer.complete(grant);
    n.patience?.cancel();
    n.patience = Timer(_hold, () => _newcomers.remove(n.id));
    if (n.request == null) _newcomers.remove(n.id);
    _show();
  }

  void _show() => requests.value = [
    for (final n in _newcomers.values)
      if (!n.answer.isCompleted) ?n.request,
  ];

  // ---- The newcomer ----

  /// Looks for a device nearby that shows [code], for up to [timeout], and
  /// asks it to let us in. Null when there is none.
  Future<PendingJoin?> ask(
    String code, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final wanted = code.trim().toUpperCase();
    final end = DateTime.now().add(timeout);
    final asked = <String>{};
    final found = Completer<PendingJoin?>();
    var open = 0;
    while (!found.isCompleted && DateTime.now().isBefore(end)) {
      for (final d in _nearby()) {
        if (!asked.add('${d.host}:${d.port}')) continue;
        open++;
        unawaited(
          _askOne(d, wanted).then((join) {
            open--;
            if (join == null) return;
            found.isCompleted ? join.cancel() : found.complete(join);
          }),
        );
      }
      await Future.any([
        found.future,
        Future<void>.delayed(const Duration(milliseconds: 100)),
      ]);
    }
    // An answer already on its way still counts.
    for (var i = 0; i < 30 && open > 0 && !found.isCompleted; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!found.isCompleted) found.complete(null);
    return found.future;
  }

  Future<PendingJoin?> _askOne(DiscoveredDevice d, String code) async {
    final pair = await RoomE2E.newKeyPair();
    final nonce = RoomE2E.random(16);
    final hello = await _say(d, {
      'step': 'hello',
      'code': code,
      'fp': _identity.fingerprint,
      'alias': _identity.alias,
      'type': _identity.deviceType,
      'commit': await RoomPairing.commit(pair.publicKey, nonce),
    });
    final id = hello?['id'];
    final memberPub = _bytes(hello?['pub'], 32);
    final memberNonce = _bytes(hello?['nonce'], 16);
    if (id is! String || memberPub == null || memberNonce == null) return null;
    final revealed = await _say(d, {
      'step': 'reveal',
      'id': id,
      'pub': pair.publicKeyB64,
      'nonce': RoomE2E.b64u(nonce),
    });
    if (revealed == null) return null;
    final done = Completer<SavedRoomView?>();
    void giveUp() {
      if (!done.isCompleted) done.complete(null);
    }

    unawaited(
      _await(d, id, pair, memberPub, () => done.isCompleted).then(
        (room) => done.isCompleted ? null : done.complete(room),
        onError: (Object e) {
          debugPrint('[SavedRoom] joining failed: $e');
          giveUp();
        },
      ),
    );
    return PendingJoin._(
      alias: _text(hello?['alias'], d.alias),
      number: await RoomPairing.number(
        code: code,
        joinerPub: pair.publicKey,
        joinerNonce: nonce,
        memberPub: memberPub,
        memberNonce: memberNonce,
      ),
      done: done.future,
      onCancel: () {
        giveUp();
        unawaited(_say(d, {'step': 'cancel', 'id': id}));
      },
    );
  }

  Future<SavedRoomView?> _await(
    DiscoveredDevice d,
    String id,
    RoomKeyPair pair,
    Uint8List memberPub,
    bool Function() cancelled,
  ) async {
    var silent = 0;
    while (!cancelled()) {
      final said = await _say(
        d,
        {'step': 'wait', 'id': id},
        refused: const {'state': 'refused'},
      );
      if (cancelled()) return null;
      switch (said?['state']) {
        case 'waiting':
          silent = 0;
        case 'allowed':
          final key = await RoomE2E.acceptGrant(
            id,
            pair,
            RoomE2E.b64u(memberPub),
            _text(said?['box'], ''),
            _text(said?['kid'], ''),
          );
          return _join(key, _text(said?['name'], d.alias), d);
        case 'refused':
          return null;
        default: // no answer: the network may be back in a moment
          if (++silent > 5) return null;
          await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    return null;
  }

  Future<Map<String, dynamic>?> _say(
    DiscoveredDevice d,
    Map<String, Object?> body, {
    Map<String, dynamic>? refused,
  }) async {
    try {
      final res = await _dio.post<dynamic>(
        'http://${d.host}:${d.port}${BIShareApi.savedRoomJoin}',
        data: jsonEncode(body),
        options: dio.Options(contentType: 'application/json'),
      );
      final data = res.data;
      if (res.statusCode == BIShareStatus.forbidden) return refused;
      return res.statusCode == BIShareStatus.ok && data is Map<String, dynamic>
          ? data
          : null;
    } on dio.DioException {
      return null;
    }
  }

  static Response _json(Map<String, Object?> body) => Response.ok(
    jsonEncode(body),
    headers: {'content-type': 'application/json'},
  );

  static String _text(Object? v, String otherwise) =>
      v is String && v.isNotEmpty ? v : otherwise;

  static Uint8List? _bytes(Object? v, int length) {
    if (v is! String) return null;
    try {
      final bytes = RoomE2E.fromB64u(v);
      return bytes.length == length ? bytes : null;
    } on FormatException {
      return null;
    }
  }
}

class _Newcomer {
  _Newcomer({
    required this.id,
    required this.tag,
    required this.code,
    required this.commitment,
    required this.fingerprint,
    required this.alias,
    required this.deviceType,
    required this.pair,
    required this.nonce,
  });

  final String id;
  final String tag;
  final String code;
  final String commitment;
  final String fingerprint;
  final String alias;
  final String deviceType;
  final RoomKeyPair pair;
  final Uint8List nonce;

  /// Set once it has shown the key it committed to.
  JoinRequest? request;

  /// What was decided: the grant, or null when refused.
  final Completer<Map<String, Object?>?> answer = Completer();
  Timer? patience;
}
