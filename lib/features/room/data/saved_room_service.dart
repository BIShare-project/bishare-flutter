import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart' as dio;
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show debugPrint, listEquals;
import 'package:shelf/shelf.dart';

import '../../../core/constants/protocol.dart';
import '../../../core/identity/device_identity.dart';
import '../../../core/io/file_access.dart';
import '../../../core/io/move_file.dart';
import '../../../core/server/remote_address.dart';
import '../../../core/server/transfer_types.dart';
import '../../../core/storage/app_database.dart';
import '../../../core/storage/saved_room_tables.dart';
import '../../discovery/domain/discovered_device.dart';
import '../domain/room_models.dart';
import '../domain/saved_room.dart';
import 'room_activity.dart';
import 'room_e2e.dart';
import 'saved_room_crypto.dart';
import 'saved_room_transfers.dart';
import 'saved_room_keys.dart';
import 'saved_room_pairing.dart';

/// The rooms the user keeps (Home, Office) and what keeps them in step.
///
/// A saved room has no host. Every member holds the room key, serves its own
/// files, and talks to every other member it can reach: when discovery sees
/// one, on every change made here, and every [_every] after that. Being out of
/// reach changes nothing about the room; only deleting it here, or the time
/// set for it, ends it.
///
/// Each device alone decides its own list of files. Of the name and the
/// auto-delete time the latest change wins.
class SavedRoomService {
  SavedRoomService({
    required DeviceIdentity identity,
    required SavedRoomDao dao,
    required SavedRoomKeyStore keys,
    required Stream<List<DiscoveredDevice>> devices,
    required Directory copies,
    required bool Function(String path) isTemporary,
    required Directory Function() saveDirectory,
    required Future<void> Function(ReceivedFile file) onReceived,
    bool Function()? addSender,
    FileAccess access = const FileAccess(),
    RoomActivity? activity,
    Duration retryAfter = const Duration(seconds: 1),
    int port = BISharePort.main,
    Duration every = const Duration(seconds: 15),
    DateTime Function() now = DateTime.now,
  }) : _identity = identity,
       _dao = dao,
       _keys = keys,
       _devices = devices,
       _copies = copies,
       _isTemporary = isTemporary,
       _port = port,
       _every = every,
       _now = now,
       _access = access {
    transfers = SavedRoomTransfers(
      identity: identity,
      keysOf: (tag) => _rooms[tag]?.keys,
      fileOf: (tag, id) => _rooms[tag]?.files[id],
      pathOf: _pathOf,
      addressOf: _addressOf,
      saveDirectory: saveDirectory,
      onReceived: onReceived,
      addSender: addSender ?? () => false,
      nextNumber: _next,
      retryAfter: retryAfter,
      activity: activity ?? RoomActivity(),
      now: now,
    );
  }

  final DeviceIdentity _identity;
  final SavedRoomDao _dao;
  final SavedRoomKeyStore _keys;
  final Stream<List<DiscoveredDevice>> _devices;

  /// Where a picker's temporary copy is moved, so the system does not delete
  /// a file that is still shared.
  final Directory _copies;
  final bool Function(String path) _isTemporary;

  /// Our own server's port, told to the other members.
  final int _port;
  final Duration _every;
  final FileAccess _access;

  /// Files readable since this start, by id, and where they are.
  final Map<String, String> _opened = {};
  final DateTime Function() _now;

  /// A member that has not been heard for this long is away.
  Duration get _presentFor => const Duration(seconds: 45);

  final dio.Dio _dio = dio.Dio(
    dio.BaseOptions(
      connectTimeout: const Duration(seconds: 3),
      receiveTimeout: const Duration(seconds: 20),
      responseType: dio.ResponseType.bytes,
      validateStatus: (_) => true,
    ),
  );

  /// A sealed message larger than this is not read.
  static const _maxMessage = 32 * 1024 * 1024;

  final _changes = StreamController<List<SavedRoomView>>.broadcast();
  final Map<String, _Room> _rooms = {};
  final Set<String> _locked = {};
  final Map<String, DiscoveredDevice> _inSight = {};
  StreamSubscription<List<DiscoveredDevice>>? _sub;
  Timer? _timer;
  Timer? _expiry;
  List<SavedRoomView> _shown = const [];
  int _counter = 0;

  /// The kept rooms have been read. Before that "no such room" would be a
  /// lie, and the others would take this device out of the room.
  bool _ready = false;

  /// Letting other devices in, and asking to be let in.
  late final SavedRoomPairing pairing = SavedRoomPairing(
    identity: _identity,
    nearby: () => _inSight.values,
    keysOf: (tag) => _rooms[tag]?.keys,
    nameOf: (tag) => _rooms[tag]?.row.name ?? '',
    join: (key, name, via) => add(key, name: name, via: via),
  );

  /// Fetching what others share, and sending what we share.
  late final SavedRoomTransfers transfers;

  List<SavedRoomView> get rooms => _shown;
  Stream<List<SavedRoomView>> get changes => _changes.stream;

  // ---- Lifecycle ----

  Future<void> start() async {
    transfers.sweep();
    await _load();
    _ready = true;
    await _dropExpired();
    _show();
    _sub = _devices.listen(_onDevices);
    _timer = Timer.periodic(_every, (_) => unawaited(tick()));
    unawaited(_greetAll());
  }

  /// Reads the kept rooms. One whose key cannot be read (the keychain of a
  /// phone that was not unlocked yet) waits in [_locked] for the next round.
  Future<void> _load() async {
    _locked.clear();
    for (final record in await _dao.load()) {
      final tag = record.room.tag;
      if (_rooms.containsKey(tag)) continue;
      final key = await _keys.read(tag);
      if (key == null) {
        _locked.add(tag);
        continue;
      }
      _rooms[tag] = _Room(record.room, await SavedRoomKeys.of(key))
        ..members.addAll({
          for (final m in record.members) m.fingerprint: _Member(m),
        })
        ..files.addAll({for (final f in record.files) f.id: _relocated(f)});
    }
  }

  /// [f] where it is now: iOS moves the app's folder with every update.
  SavedRoomFile _relocated(SavedRoomFile f) =>
      f.ownCopy ? f.copyWith(path: Value(_copyPath(f.room, f.id, f.name))) : f;

  String _copyPath(String tag, String id, String name) =>
      [_copies.path, tag, id, name].join(Platform.pathSeparator);

  Future<void> stop() async {
    _ready = false;
    pairing.dispose();
    transfers.dispose();
    _timer?.cancel();
    _expiry?.cancel();
    await _sub?.cancel();
    _dio.close(force: true);
    _rooms.clear();
    _inSight.clear();
  }

  /// The regular round: rooms whose time is up go, members not heard for a
  /// while are asked again, and those who stay silent count as away.
  Future<void> tick() async {
    if (_locked.isNotEmpty) await _load();
    await _dropExpired();
    await _greetAll();
    _show();
  }

  Future<void> _greetAll() => Future.wait([
    for (final room in _rooms.values.toList())
      for (final m in room.members.values.toList())
        if (!_heardLately(m)) _exchange(room, m),
  ]);

  /// It told us everything moments ago, so there is nothing to ask.
  bool _heardLately(_Member m) {
    final seen = m.seen;
    return seen != null && _now().difference(seen) < _every * 0.5;
  }

  // ---- What the user does ----

  Future<SavedRoomView> create(String name, {DateTime? expiresAt}) =>
      add(RoomE2E.newRoomKey(), name: name, expiresAt: expiresAt);

  /// Keeps the room of [key] on this device: a new one, or one just joined
  /// through [via], who tells us the rest.
  Future<SavedRoomView> add(
    Uint8List key, {
    required String name,
    DateTime? expiresAt,
    DiscoveredDevice? via,
  }) async {
    final keys = await SavedRoomKeys.of(key);
    final at = _now().millisecondsSinceEpoch;
    if (!_rooms.containsKey(keys.tag)) {
      await _dao.deleteRoom(keys.tag); // what an earlier stay left behind
      await _keys.write(keys.tag, keys.roomKey);
      final row = SavedRoom(
        tag: keys.tag,
        name: name,
        // Joining is not naming: what the others call it wins.
        nameAt: via == null ? at : 0,
        createdAt: at,
        expiresAt: expiresAt?.millisecondsSinceEpoch,
        expiresSetAt: expiresAt == null ? 0 : at,
        filesRev: 0,
      );
      await _dao.putRoom(row.toCompanion(false));
      final room = _rooms[keys.tag] = _Room(row, keys);
      if (via != null) {
        final m = _Member(
          SavedRoomMember(
            room: keys.tag,
            fingerprint: via.fingerprint,
            alias: via.alias,
            deviceType: via.deviceType,
            host: via.host,
            port: via.port,
            filesRev: 0,
            gone: false,
            changedAt: 0,
          ),
        );
        await _dao.putMember(m.row.toCompanion(false));
        room.members[via.fingerprint] = m;
      }
      _scheduleExpiry();
      _show();
      unawaited(_greetAll());
    }
    return _shown.firstWhere((r) => r.tag == keys.tag);
  }

  Future<void> rename(String tag, String name) => _change(
    tag,
    (row, at) => row.copyWith(name: name, nameAt: max(at, row.nameAt + 1)),
  );

  Future<void> setExpiry(String tag, DateTime? expiresAt) => _change(
    tag,
    (row, at) => row.copyWith(
      expiresAt: Value(expiresAt?.millisecondsSinceEpoch),
      expiresSetAt: max(at, row.expiresSetAt + 1),
    ),
  );

  Future<void> _change(
    String tag,
    SavedRoom Function(SavedRoom row, int at) change,
  ) async {
    final room = _rooms[tag];
    if (room == null) return;
    await _putRoom(room, change(room.row, _now().millisecondsSinceEpoch));
    _scheduleExpiry();
    _show();
    _spread(room);
  }

  /// Removes the room from this device: its key, what it lists, and the
  /// copies BIShare made for it. Originals and received files stay. The
  /// others keep the room, without this device.
  Future<void> delete(String tag) async {
    final room = _rooms[tag];
    if (room == null) return;
    final goodbyes = Future.wait([
      for (final m in room.members.values)
        if (_isPresent(m))
          _ask(room, m, {'op': 'leave', 'at': _now().millisecondsSinceEpoch}),
    ]);
    await _forget(room);
    _show();
    // Whoever misses this learns it at its next question (404).
    unawaited(goodbyes);
  }

  Future<void> _forget(_Room room) async {
    final tag = room.row.tag;
    _rooms.remove(tag);
    transfers.drop(room.files.keys);
    await _dao.deleteRoom(tag);
    await _keys.delete(tag);
    final copies = Directory('${_copies.path}${Platform.pathSeparator}$tag');
    try {
      if (copies.existsSync()) await copies.delete(recursive: true);
    } on FileSystemException catch (e) {
      debugPrint('[SavedRoom] copies not deleted: $e');
    }
    _scheduleExpiry();
  }

  Future<void> _dropExpired() async {
    final now = _now().millisecondsSinceEpoch;
    final over = _rooms.values.where((r) => r.isOver(now)).toList();
    for (final room in over) {
      await _forget(room);
    }
    if (over.isNotEmpty) _show();
    _scheduleExpiry();
  }

  void _scheduleExpiry() {
    _expiry?.cancel();
    final times = [for (final r in _rooms.values) ?r.row.expiresAt];
    if (times.isEmpty) return;
    final wait = times.reduce(min) - _now().millisecondsSinceEpoch;
    // A timer holds at most about 24 days on some platforms; tick() looks too.
    _expiry = Timer(
      Duration(milliseconds: wait.clamp(0, 86400000)),
      () => unawaited(_dropExpired()),
    );
  }

  // ---- Shared files ----

  /// Shares the file at [path]. It stays where it is; only a picker's
  /// temporary copy is moved to a place the system leaves alone.
  Future<void> share(
    String tag,
    String path, {
    required String mime,
    String? thumbnail,
  }) async {
    final room = _rooms[tag];
    if (room == null) return;
    var file = File(path);
    final name = file.uri.pathSegments.last;
    final id = RoomE2E.b64u(RoomE2E.random(12));
    final own = _isTemporary(path);
    if (own) {
      final to = File(_copyPath(tag, id, name));
      await to.parent.create(recursive: true);
      file = await moveFile(file, to.path);
    }
    _opened[id] = file.path;
    final row = SavedRoomFile(
      room: tag,
      id: id,
      owner: _identity.fingerprint,
      name: name,
      type: mime,
      size: await file.length(),
      sharedAt: _now().millisecondsSinceEpoch,
      thumbnail: thumbnail,
      path: file.path,
      ownCopy: own,
      bookmark: own ? null : await _access.remember(file.path),
    );
    await _dao.putFile(row.toCompanion(false));
    room.files[id] = row;
    await _ownFilesChanged(room);
  }

  /// Where our own file [id] can be read now; null when it is not ours.
  Future<String?> ownPath(String tag, String id) async {
    final f = _rooms[tag]?.files[id];
    return f == null || f.owner != _identity.fingerprint ? null : _pathOf(f);
  }

  /// Our own file [f], where it can be read now.
  Future<String?> _pathOf(SavedRoomFile f) async {
    final bookmark = f.bookmark;
    if (bookmark == null) return f.path;
    return _opened[f.id] ??= await _access.reopen(bookmark) ?? f.path ?? '';
  }

  /// Takes one of our own files out of the room.
  Future<void> unshare(String tag, String id) async {
    final room = _rooms[tag];
    final file = room?.files[id];
    if (room == null || file == null || file.owner != _identity.fingerprint) {
      return;
    }
    room.files.remove(id);
    await _dao.deleteFile(tag, id);
    final path = file.path;
    if (file.ownCopy && path != null) {
      try {
        await File(path).parent.delete(recursive: true);
      } on FileSystemException catch (e) {
        debugPrint('[SavedRoom] copy not deleted: $e');
      }
    }
    await _ownFilesChanged(room);
  }

  Future<void> _ownFilesChanged(_Room room) async {
    // A time, so that it still grows after an older backup was restored.
    final rev = max(room.row.filesRev + 1, _now().millisecondsSinceEpoch);
    await _putRoom(room, room.row.copyWith(filesRev: rev));
    _show();
    _spread(room);
  }

  // ---- Who is here ----

  void _onDevices(List<DiscoveredDevice> devices) {
    final now = {for (final d in devices) d.fingerprint: d};
    final lost = _inSight.keys.where((fp) => !now.containsKey(fp)).toList();
    final news = [
      for (final d in devices)
        if (_inSight[d.fingerprint] case final old
            when old == null || old.host != d.host || old.port != d.port)
          d,
    ];
    _inSight
      ..clear()
      ..addAll(now);
    for (final room in _rooms.values) {
      for (final d in news) {
        final m = room.members[d.fingerprint];
        if (m == null) continue;
        m
          ..host = d.host
          ..port = d.port;
        unawaited(_exchange(room, m));
      }
      for (final fp in lost) {
        final m = room.members[fp];
        if (m != null) unawaited(_stillThere(room, m));
      }
    }
  }

  /// Discovery no longer lists [m]. That also happens for a moment whenever
  /// discovery starts again, so the device itself has the last word.
  Future<void> _stillThere(_Room room, _Member m) async {
    if (await _exchange(room, m)) return;
    m.seen = null;
    _show();
  }

  bool _isPresent(_Member m) {
    final seen = m.seen;
    return seen != null && !m.row.gone && _now().difference(seen) < _presentFor;
  }

  void _spread(_Room room) {
    for (final m in room.members.values.toList()) {
      unawaited(_exchange(room, m));
    }
  }

  // ---- Talking to one member ----

  /// Tells [m] where this room stands and learns the same from it. One at a
  /// time per member; a change made meanwhile is sent right after. False when
  /// it did not answer.
  Future<bool> _exchange(_Room room, _Member m) async {
    if (m.row.gone || m.host == null) return false;
    if (m.busy) {
      m.again = true;
      return true;
    }
    m.busy = true;
    try {
      for (var round = 0; round < 4; round++) {
        m.again = false;
        final rev = room.row.filesRev;
        final body = {
          'op': 'sync',
          ..._about(room),
          'have': m.row.filesRev,
          if (m.holds != rev) 'files': _ownFiles(room),
        };
        final reply = await _ask(room, m, body);
        if (reply == null) return false;
        await _learn(room, m.row.fingerprint, reply, m.host, m.port);
        m.holds = _int(reply['have']);
        // Once more for a change made meanwhile, or when it turns out to
        // lack our files.
        if (!m.again && (m.holds == rev || body['files'] != null)) break;
      }
      return true;
    } finally {
      m.busy = false;
    }
  }

  /// Sends [body] to [m]; its answer, or null when there is none.
  Future<Map<String, dynamic>?> _ask(
    _Room room,
    _Member m,
    Map<String, Object?> body,
  ) async {
    final rid = RoomE2E.b64u(RoomE2E.random(16));
    try {
      final sealed = await room.keys.sealRequest({
        'v': 1,
        ...body,
        'rid': rid,
        'n': _next(),
        'from': _identity.fingerprint,
        'to': m.row.fingerprint,
      });
      final res = await _dio.post<List<int>>(
        'http://${m.host}:${m.port}${BIShareApi.savedRoomMessage}',
        data: Stream.value(sealed),
        options: dio.Options(
          headers: {
            BIShareApi.savedRoomHeader: room.row.tag,
            dio.Headers.contentLengthHeader: sealed.length,
          },
          contentType: 'application/octet-stream',
        ),
      );
      final data = Uint8List.fromList(res.data ?? const []);
      if (res.statusCode == BIShareStatus.notFound) {
        await _noSuchRoomAt(room, m, data);
        return null;
      }
      if (res.statusCode != BIShareStatus.ok) return null;
      return await room.keys.openReply(rid, data);
    } on dio.DioException {
      return null; // out of reach; the next round tries again
    } on StateError {
      return null; // the service stopped meanwhile
    }
  }

  /// The device at [m]'s address does not have this room. Only if that is
  /// [m] itself has it deleted the room: an address can be given to another
  /// device.
  Future<void> _noSuchRoomAt(_Room room, _Member m, Uint8List data) async {
    Object? who;
    try {
      who = (jsonDecode(utf8.decode(data)) as Map)['fingerprint'];
    } on Object {
      return;
    }
    if (who != m.row.fingerprint) return;
    await _markGone(room, m.row.fingerprint, _now().millisecondsSinceEpoch);
    _show();
  }

  ({String host, int port, String alias})? _addressOf(String tag, String fp) {
    final m = _rooms[tag]?.members[fp];
    final host = m?.host;
    final port = m?.port;
    return m == null || host == null || port == null
        ? null
        : (host: host, port: port, alias: m.row.alias);
  }

  int _next() => _counter = max(_counter + 1, _now().millisecondsSinceEpoch);

  /// Everything about the room but the files.
  Map<String, Object?> _about(_Room room) => {
    'port': _port,
    'alias': _identity.alias,
    'type': _identity.deviceType,
    'at': room.row.createdAt,
    'name': room.row.name,
    'nameAt': room.row.nameAt,
    'exp': room.row.expiresAt,
    'expAt': room.row.expiresSetAt,
    'rev': room.row.filesRev,
    'members': [
      for (final m in room.members.values)
        {
          'fp': m.row.fingerprint,
          'alias': m.row.alias,
          'type': m.row.deviceType,
          'gone': m.row.gone,
          'at': m.row.changedAt,
          'host': ?m.host,
          'port': ?m.port,
        },
    ],
  };

  List<Map<String, Object?>> _ownFiles(_Room room) => [
    for (final f in room.files.values)
      if (f.owner == _identity.fingerprint)
        {
          'id': f.id,
          'name': f.name,
          'type': f.type,
          'size': f.size,
          'at': f.sharedAt,
          'th': ?f.thumbnail,
        },
  ];

  // ---- Being asked ----

  /// Answers `/api/v1/saved-room/…`.
  Future<Response> handle(Request request) async {
    if (request.url.path.endsWith('/join')) return pairing.handle(request);
    final tag = request.headers[BIShareApi.savedRoomHeader];
    if (!_ready || _locked.contains(tag)) return Response(503);
    final room = _rooms[tag];
    if (room == null || room.isOver(_now().millisecondsSinceEpoch)) {
      return Response.notFound(
        jsonEncode({'fingerprint': _identity.fingerprint}),
        headers: {'content-type': 'application/json'},
      );
    }
    final sealed = await _read(request);
    final body = sealed == null ? null : await room.keys.openRequest(sealed);
    if (!_ready) return Response(503); // stopped while we read
    final from = body?['from'];
    final rid = body?['rid'];
    if (body == null ||
        body['v'] != 1 ||
        body['to'] != _identity.fingerprint ||
        from is! String ||
        from == _identity.fingerprint ||
        rid is! String) {
      return Response.forbidden(null);
    }
    if (request.url.path.endsWith('/file')) return transfers.serve(tag!, body);
    // A recording of an earlier message carries an earlier number.
    final n = _int(body['n']);
    if (n <= (room.lastFrom[from] ?? 0)) return Response(409);
    room.lastFrom[from] = n;

    final Map<String, Object?> answer;
    switch (body['op']) {
      case 'sync':
        await _learn(
          room,
          from,
          body,
          remoteIPv4Of(request),
          _int(body['port']),
        );
        final member = room.members[from];
        member?.holds = _int(body['have']);
        answer = {
          ..._about(room),
          'have': member?.row.filesRev ?? 0,
          if (_int(body['have']) != room.row.filesRev) 'files': _ownFiles(room),
        };
      case 'leave':
        await _markGone(room, from, _int(body['at']));
        _show();
        answer = {};
      default:
        return Response(400);
    }
    return Response.ok(
      await room.keys.sealReply(rid, answer),
      headers: {'content-type': 'application/octet-stream'},
    );
  }

  static Future<Uint8List?> _read(Request request) async {
    if ((request.contentLength ?? 0) > _maxMessage) return null;
    final bytes = BytesBuilder(copy: false);
    await for (final part in request.read()) {
      bytes.add(part);
      if (bytes.length > _maxMessage) return null;
    }
    return bytes.takeBytes();
  }

  // ---- Taking in what a member says ----

  /// [said] comes from the member [from] itself, reached at [host]:[port].
  Future<void> _learn(
    _Room room,
    String from,
    Map<String, dynamic> said,
    String? host,
    int? port,
  ) async {
    if (!_rooms.containsKey(room.row.tag)) return; // deleted meanwhile
    final now = _now().millisecondsSinceEpoch;
    final m = room.members.putIfAbsent(
      from,
      () => _Member(
        SavedRoomMember(
          room: room.row.tag,
          fingerprint: from,
          alias: from,
          deviceType: 'mobile',
          filesRev: 0,
          gone: false,
          changedAt: 0,
        ),
      ),
    );
    if (host != null && port != null && port > 0) {
      m
        ..host = host
        ..port = port;
    }
    m.seen = _now();

    // It holds the key and speaks: it is a member, whatever we heard before.
    final old = m.row;
    var row = old.copyWith(
      alias: _text(said['alias'], old.alias),
      deviceType: _text(said['type'], old.deviceType),
      host: Value(m.host),
      port: Value(m.port),
      gone: false,
      changedAt: old.gone
          ? old.changedAt + 1
          : max(old.changedAt, _int(said['at'])),
    );
    final files = said['files'];
    final rev = _int(said['rev']);
    if (files is List && rev > old.filesRev) {
      row = row.copyWith(filesRev: rev);
      await _takeFiles(room, from, files);
    }
    // The time alone is not worth a write every few seconds.
    if (row != old || now - (old.lastSeen ?? 0) > 600000) {
      row = row.copyWith(lastSeen: Value(now));
      await _dao.putMember(row.toCompanion(false));
    }
    m.row = row;

    await _learnAboutRoom(room, said);
    final others = said['members'];
    if (others is List) await _learnMembers(room, others);
    _show();
  }

  Future<void> _learnAboutRoom(_Room room, Map<String, dynamic> said) async {
    var row = room.row;
    final name = said['name'];
    final nameAt = _int(said['nameAt']);
    if (name is String &&
        name.isNotEmpty &&
        (nameAt > row.nameAt ||
            (nameAt == row.nameAt && name.compareTo(row.name) > 0))) {
      row = row.copyWith(name: name, nameAt: nameAt);
    }
    final expAt = _int(said['expAt']);
    if (expAt > row.expiresSetAt) {
      final exp = said['exp'];
      row = row.copyWith(
        expiresAt: Value(exp is int ? exp : null),
        expiresSetAt: expAt,
      );
    }
    if (row == room.row) return;
    await _putRoom(room, row);
    _scheduleExpiry();
  }

  Future<void> _learnMembers(_Room room, List<dynamic> said) async {
    for (final j in said) {
      if (j is! Map) continue;
      final fp = j['fp'];
      if (fp is! String || fp.isEmpty || fp == _identity.fingerprint) continue;
      final at = _int(j['at']);
      final known = room.members[fp];
      if (known != null && at <= known.row.changedAt) continue;
      final gone = j['gone'] == true;
      if (known != null && gone) {
        await _markGone(room, fp, at);
        continue;
      }
      final host = j['host'];
      final row = SavedRoomMember(
        room: room.row.tag,
        fingerprint: fp,
        alias: _text(j['alias'], known?.row.alias ?? fp),
        deviceType: _text(j['type'], known?.row.deviceType ?? 'mobile'),
        host: known?.row.host ?? (host is String ? host : null),
        port: known?.row.port ?? _int(j['port']),
        lastSeen: known?.row.lastSeen,
        filesRev: known?.row.filesRev ?? 0,
        gone: gone,
        changedAt: at,
      );
      await _dao.putMember(row.toCompanion(false));
      if (known != null) {
        known.row = row;
      } else {
        final m = room.members[fp] = _Member(row);
        if (_inSight[fp] case final d?) {
          m
            ..host = d.host
            ..port = d.port;
        }
        unawaited(_exchange(room, m));
      }
    }
  }

  Future<void> _takeFiles(_Room room, String owner, List<dynamic> said) async {
    final rows = [
      for (final j in said)
        if (j is Map)
          if (j['id'] case final String id when _fileId.hasMatch(id))
            SavedRoomFile(
              room: room.row.tag,
              id: id,
              owner: owner,
              name: _text(j['name'], 'file'),
              type: _text(j['type'], 'application/octet-stream'),
              size: _int(j['size']),
              sharedAt: _int(j['at']),
              thumbnail: j['th'] is String ? j['th'] as String : null,
              ownCopy: false,
            ),
    ];
    // Nobody can speak for a file of another member.
    rows.removeWhere((f) => (room.files[f.id]?.owner ?? owner) != owner);
    await _dao.replaceFiles(room.row.tag, owner, [
      for (final f in rows) f.toCompanion(false),
    ]);
    _filesNow(room, owner, {for (final f in rows) f.id: f});
  }

  /// [files] are all that [owner] shares now.
  void _filesNow(_Room room, String owner, Map<String, SavedRoomFile> files) {
    transfers.drop([
      for (final f in room.files.values)
        if (f.owner == owner && !files.containsKey(f.id)) f.id,
    ]);
    room.files
      ..removeWhere((_, f) => f.owner == owner)
      ..addAll(files);
  }

  /// An id becomes part of a path on this device.
  static final _fileId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  /// [fingerprint] deleted the room: it and its files are no longer part of it.
  Future<void> _markGone(_Room room, String fingerprint, int at) async {
    final m = room.members[fingerprint];
    if (m == null || m.row.gone || at < m.row.changedAt) return;
    m
      ..row = m.row.copyWith(gone: true, changedAt: at, filesRev: 0)
      ..seen = null
      ..holds = -1;
    await _dao.putMember(m.row.toCompanion(false));
    await _dao.replaceFiles(room.row.tag, fingerprint, const []);
    _filesNow(room, fingerprint, const {});
  }

  Future<void> _putRoom(_Room room, SavedRoom row) {
    room.row = row;
    return _dao.putRoom(row.toCompanion(false));
  }

  static int _int(Object? v) => v is int ? v : 0;
  static String _text(Object? v, String otherwise) =>
      v is String && v.isNotEmpty ? v : otherwise;

  // ---- What the screens see ----

  void _show() {
    final views = [for (final r in _rooms.values) _view(r)];
    if (listEquals(views, _shown)) return;
    _shown = List.unmodifiable(views);
    if (!_changes.isClosed) _changes.add(_shown);
  }

  SavedRoomView _view(_Room room) {
    final members =
        [
          for (final m in room.members.values)
            if (!m.row.gone)
              SavedRoomDevice(
                fingerprint: m.row.fingerprint,
                alias: m.row.alias,
                deviceType: m.row.deviceType,
                present: _isPresent(m),
              ),
        ]..sort((a, b) {
          if (a.present != b.present) return a.present ? -1 : 1;
          return a.alias.toLowerCase().compareTo(b.alias.toLowerCase());
        });
    final here = {
      for (final m in members)
        if (m.present) m.fingerprint,
    };
    final files = room.files.values.toList()
      ..sort((a, b) => b.sharedAt.compareTo(a.sharedAt));
    final expiresAt = room.row.expiresAt;
    return SavedRoomView(
      tag: room.row.tag,
      name: room.row.name,
      expiresAt: expiresAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(expiresAt),
      members: members,
      files: [
        for (final f in files)
          SavedRoomItem(
            file: RoomFile(
              id: f.id,
              fileName: f.name,
              fileType: f.type,
              size: f.size,
              ownerFingerprint: f.owner,
              ownerAlias: f.owner == _identity.fingerprint
                  ? _identity.alias
                  : room.members[f.owner]?.row.alias ?? f.owner,
              thumbnail: f.thumbnail,
            ),
            mine: f.owner == _identity.fingerprint,
            available:
                f.owner == _identity.fingerprint || here.contains(f.owner),
          ),
      ],
    );
  }
}

class _Room {
  _Room(this.row, this.keys);

  SavedRoom row;
  final SavedRoomKeys keys;
  final Map<String, _Member> members = {};
  final Map<String, SavedRoomFile> files = {};

  /// The number of the last message of each member.
  final Map<String, int> lastFrom = {};

  bool isOver(int now) => (row.expiresAt ?? now + 1) <= now;
}

class _Member {
  _Member(this.row) : host = row.host, port = row.port;

  SavedRoomMember row;
  String? host;
  int? port;

  /// When it was last heard.
  DateTime? seen;

  /// The revision of our list that it has.
  int holds = -1;

  bool busy = false;
  bool again = false;
}
