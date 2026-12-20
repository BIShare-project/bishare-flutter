import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bonsoir/bonsoir.dart';
import 'package:dio/dio.dart' as dio;
import 'package:flutter/foundation.dart' show compute, debugPrint, visibleForTesting;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import '../../../core/constants/cloud.dart' show ShareCodes;
import '../../../core/constants/protocol.dart';
import '../../../core/identity/device_identity.dart';
import '../../../core/io/preserve_mtime.dart';
import '../../../core/telemetry/telemetry_service.dart';
import '../../../core/network/local_ip.dart';
import '../../../core/server/transfer_server.dart';
import '../../../core/server/transfer_types.dart';
import '../../history/data/history_repository.dart';
import '../domain/room_models.dart';
import 'room_activity.dart';
import 'room_service.dart'
    show
        RoomEvent,
        RoomMemberJoinedEvent,
        RoomMemberLeftEvent,
        RoomFileAddedEvent,
        RoomConnectionEvent,
        RoomSyncEvent,
        RoomClosedEvent;
import '../../../core/server/receive_folders.dart';

/// Local (same-Wi-Fi) transfer rooms over Bonjour + HTTP on port 58319 — no
/// relay/internet. Byte-for-byte compatible with the native `RoomService` local
/// protocol: each participant advertises/browses `_bishare-room._tcp` and runs
/// an HTTP server; the host fans out member/file events to peers, members poll
/// the host for liveness, and files are pulled directly from their owner.
///
/// A host that stops answering has usually just gone to sleep, so the room
/// stays open and the member keeps trying; it closes only when the host says
/// so, or answers for another room. Back in touch, the member joins again to
/// catch up on what both sides missed.
///
/// Emits the same [RoomEvent]s as the remote [RoomService] so the cubit/UI are
/// shared.
class LocalRoomService {
  LocalRoomService(
    this._identity,
    this._server,
    this._history,
    this._telemetry, {
    RoomActivity? activity,
    int port = BISharePort.room,
    Duration pollInterval = const Duration(seconds: 5),
  }) : _activity = activity ?? RoomActivity(),
       _port = port,
       _pollInterval = pollInterval;

  final DeviceIdentity _identity;
  final TransferServer _server;
  final HistoryRepository _history;
  final TelemetryService _telemetry;
  final RoomActivity _activity;

  /// Our own room server's port. A peer's port comes from its advertisement
  /// or its join, never from here.
  final int _port;
  final Duration _pollInterval;
  final dio.Dio _dio =
      dio.Dio(dio.BaseOptions(connectTimeout: const Duration(seconds: 6)));

  final StreamController<RoomEvent> _events =
      StreamController<RoomEvent>.broadcast();
  Stream<RoomEvent> get events => _events.stream;

  HttpServer? _http;
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _discoverySub;
  Timer? _pollTimer;

  /// In a room, as its host or a member.
  bool _active = false;

  /// Counts the rooms this service has been in, so an answer that arrives
  /// after its room ended is recognised and dropped.
  int _stay = 0;
  Future<void>? _check; // the check under way
  bool _hostLost = false;

  /// We may have missed something: join again at the next answer.
  bool _stale = false;
  String _advertisedIp = '';

  String _code = '';
  bool _isHost = false;
  String _hostAlias = '';
  String _hostFingerprint = '';

  final List<RoomMember> _members = [];
  final List<RoomFile> _files = [];
  final Map<String, String> _fileStorage = {}; // fileId -> my local file path
  // fingerprint -> host:port for everyone we can reach (host + members).
  final Map<String, ({String host, int port})> _endpoints = {};

  @visibleForTesting
  int get port => _port;
  @visibleForTesting
  HttpServer? get server => _http;

  /// Call when the app comes back to the foreground. While it was away the
  /// system may have closed our server (iOS) or dropped the advertisement, the
  /// address may have changed, and what others sent did not arrive.
  Future<void> resume() async {
    if (!_active) return;
    final stay = _stay;
    if (!await _serverAnswers()) {
      if (stay != _stay) return;
      await _http?.close(force: true);
      if (stay != _stay) return;
      await _startServer();
    }
    if (stay != _stay) return;
    if (_isHost) {
      await _readvertise();
    } else {
      _stale = true;
      await _check;
      if (stay == _stay && _stale) await _checkHost();
    }
  }

  Future<bool> _serverAnswers() async {
    try {
      await _dio.getUri<dynamic>(
        Uri.parse('http://127.0.0.1:$_port${BIShareApi.roomInfo}'),
        options: dio.Options(receiveTimeout: const Duration(seconds: 1)),
      );
      return true;
    } on Object {
      return false;
    }
  }

  // ---- Host: create ----

  Future<RoomSession> createLocal() async {
    _code = _generateCode();
    _isHost = true;
    _hostAlias = _identity.alias;
    _hostFingerprint = _identity.fingerprint;
    await _startServer();
    final ip = await LocalIp.resolve();
    // The host is a participant of its own room. Register it in _members so the
    // join response (a joiner's entire initial roster) actually contains the
    // host — previously it was absent, so members never saw the host
    // ("penyedia tidak muncul di list anggota"). The fan-out in _handleJoin
    // skips this self entry so the host never POSTs a join event to itself.
    _members
      ..clear()
      ..add(_self(ip));
    await _advertise(ip);
    _active = true;
    // Anonymous, opt-out telemetry: a local (LAN) room never touches the relay,
    // so report it once here so it shows up in the public stats. Fire-and-forget.
    _telemetry.recordLocalRoom();
    return RoomSession(
      code: _code,
      hostFingerprint: _hostFingerprint,
      hostAlias: _hostAlias,
      isHost: true,
      remote: false,
    );
  }

  RoomMember _self(String ip) => RoomMember(
    fingerprint: _hostFingerprint,
    alias: _hostAlias,
    deviceType: _identity.deviceType,
    host: ip,
    port: _port,
  );

  Future<void> _advertise(String ip) async {
    final broadcast = BonsoirBroadcast(
      service: BonsoirService(
        name: 'room-$_code',
        type: BIShareService.room,
        port: _port,
        attributes: {
          'roomCode': _code,
          'hostAlias': _hostAlias,
          'hostFingerprint': _hostFingerprint,
          'hostIP': ip,
        },
      ),
    );
    _broadcast = broadcast;
    _advertisedIp = ip;
    await broadcast.initialize();
    await broadcast.start();
  }

  /// Announces the room again after the app was away, and tells the members
  /// if this host has a new address.
  Future<void> _readvertise() async {
    final stay = _stay;
    final ip = await LocalIp.resolve();
    if (stay != _stay) return;
    final moved = ip != _advertisedIp;
    try {
      await _broadcast?.stop();
      if (stay != _stay) return;
      await _advertise(ip);
      if (stay != _stay) {
        await _broadcast?.stop();
        return;
      }
    } on Object catch (e) {
      // Members already here reach us by address; only new joins need it.
      debugPrint('[LocalRoom] advertising again failed: $e');
    }
    if (!moved) return;
    final me = _self(ip);
    _members
      ..removeWhere((m) => m.fingerprint == _hostFingerprint)
      ..insert(0, me);
    _fanOutMember(me);
  }

  // ---- Member: join ----

  /// Browse for `room-<code>` and join it. Returns null if no local room with
  /// that code appears within [timeout] (the caller can then try remote).
  Future<(RoomSession, List<RoomMember>, List<RoomFile>)?> joinLocal(
    String code, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    // Per-call locals: the join race abandons the losing realm with an unawaited
    // joinLocal, so a still-running search must NEVER tear down a LATER call's
    // discovery via shared fields. This call owns its discovery + subscription +
    // target code; the shared fields exist only for dispose()'s force-stop and
    // are cleared identity-guarded (see [_stopJoinDiscovery]).
    final targetCode = code.toUpperCase();
    final found = Completer<BonsoirService?>();
    final discovery = BonsoirDiscovery(type: BIShareService.room);
    StreamSubscription<BonsoirDiscoveryEvent>? sub;
    try {
      await discovery.initialize();
      sub = discovery.eventStream?.listen((event) {
        switch (event) {
          case BonsoirDiscoveryServiceFoundEvent(:final service):
            if (service.name == 'room-$targetCode') {
              discovery.serviceResolver.resolveService(service);
            }
          case BonsoirDiscoveryServiceResolvedEvent(:final service):
            if (service.name == 'room-$targetCode' && !found.isCompleted) {
              found.complete(service);
            }
          default:
            break;
        }
      });
      _discovery = discovery;
      _discoverySub = sub;
      await discovery.start();

      final service =
          await found.future.timeout(timeout, onTimeout: () => null);
      await _stopJoinDiscovery(discovery, sub);
      if (service == null) return null; // no local room — caller falls back

      final attrs = service.attributes;
      final hostIp =
          attrs['hostIP'] ??
          (service.hostAddresses.isNotEmpty ? service.hostAddresses.first : '');
      if (hostIp.isEmpty) return null;
      return await joinHost(
        code: targetCode,
        hostIp: hostIp,
        hostPort: service.port,
        hostAlias: attrs['hostAlias'] ?? '',
        hostFingerprint: attrs['hostFingerprint'] ?? '',
      );
    } on Object {
      // Local join failed (Bonjour unavailable / host unreachable) — clean up
      // and let the caller fall back to a remote room.
      await _stopJoinDiscovery(discovery, sub);
      _teardown();
      return null;
    }
  }

  /// Joins the room [code] at a host already found on the network.
  @visibleForTesting
  Future<(RoomSession, List<RoomMember>, List<RoomFile>)> joinHost({
    required String code,
    required String hostIp,
    required int hostPort,
    required String hostAlias,
    required String hostFingerprint,
  }) async {
    _code = code;
    _hostAlias = hostAlias;
    _hostFingerprint = hostFingerprint;
    _isHost = false;
    _endpoints[_hostFingerprint] = (host: hostIp, port: hostPort);

    // Start our own server first so the host/peers can reach us for fan-out.
    await _startServer();
    final (members, files) = await _requestJoin();
    _members
      ..clear()
      ..addAll(members.where((m) => m.fingerprint != _identity.fingerprint));
    _files
      ..clear()
      ..addAll(files);
    for (final m in _members) {
      if (m.host.isNotEmpty) {
        _endpoints[m.fingerprint] = (host: m.host, port: m.port);
      }
    }
    _active = true;
    _pollTimer = Timer.periodic(_pollInterval, (_) => _checkHost());
    return (
      RoomSession(
        code: _code,
        hostFingerprint: _hostFingerprint,
        hostAlias: _hostAlias,
        isHost: false,
        remote: false,
      ),
      _members.toList(),
      _files.toList(),
    );
  }

  /// Asks the host to let us in; answers with its members and files.
  Future<(List<RoomMember>, List<RoomFile>)> _requestJoin() async {
    final host = _endpoints[_hostFingerprint]!;
    final myIp = await LocalIp.resolve();
    final res = await _dio.postUri<String>(
      Uri.parse(
        'http://${host.host}:${host.port}${BIShareApi.roomJoin}'
        '?alias=${Uri.encodeComponent(_identity.alias)}'
        '&fingerprint=${_identity.fingerprint}'
        '&host=$myIp&port=$_port&deviceType=${_identity.deviceType}'
        '&code=$_code',
      ),
      options: dio.Options(responseType: dio.ResponseType.plain),
    );
    // The join response embeds every shared file's base64 thumbnail, so the
    // payload can be large. Decode it on a background isolate to keep the UI
    // thread free while the cubit is showing the connecting spinner.
    final raw = res.data;
    final body = _asMap(
      raw == null || raw.isEmpty
          ? const <String, dynamic>{}
          : await compute<String, dynamic>(jsonDecode, raw),
    );
    return (
      [
        for (final m in (body['members'] as List? ?? []))
          RoomMember.fromJson((m as Map).cast<String, dynamic>()),
      ],
      [
        for (final f in (body['files'] as List? ?? []))
          RoomFile.fromJson((f as Map).cast<String, dynamic>()),
      ],
    );
  }

  /// Stops THIS join call's discovery + subscription, then clears the shared
  /// fields only if they still point at these objects — a concurrent joinLocal
  /// may have replaced them with its own, which must be left running. Idempotent.
  Future<void> _stopJoinDiscovery(
    BonsoirDiscovery discovery,
    StreamSubscription<BonsoirDiscoveryEvent>? sub,
  ) async {
    try {
      await sub?.cancel();
    } on Object catch (_) {}
    try {
      await discovery.stop();
    } on Object catch (_) {}
    if (identical(_discoverySub, sub)) _discoverySub = null;
    if (identical(_discovery, discovery)) _discovery = null;
  }

  // ---- Server (both host + members run it) ----

  Future<void> _startServer() async {
    final router = Router()
      ..get(BIShareApi.roomInfo, _handleInfo)
      ..post(BIShareApi.roomJoin, _handleJoin)
      ..get(BIShareApi.roomFiles, _handleFiles)
      ..get(BIShareApi.roomDownload, _handleDownload)
      ..post(BIShareApi.roomFileAdded, _handleFileAdded)
      ..post(BIShareApi.roomKicked, _handleKicked)
      ..post(BIShareApi.roomMemberLeft, _handleMemberLeft)
      ..post(BIShareApi.roomMemberJoined, _handleMemberJoined);
    _http = await shelf_io.serve(
      router.call,
      InternetAddress.anyIPv4,
      _port,
      shared: true,
    );
  }

  Response _handleInfo(Request req) => Response.ok(
    jsonEncode({
      'code': _code,
      'hostAlias': _hostAlias,
      'hostFingerprint': _hostFingerprint,
      'memberCount': _members.length,
      'fileCount': _files.length,
    }),
    headers: {'content-type': 'application/json'},
  );

  Future<Response> _handleJoin(Request req) async {
    final q = req.url.queryParameters;
    final fingerprint = q['fingerprint'];
    final alias = q['alias'];
    final host = q['host'];
    if (fingerprint == null || alias == null || host == null) {
      return Response(400, body: '{"error":"missing params"}');
    }
    // Apps up to 2.9.5 do not send the code they joined with; let them in
    // until they are few enough to require it.
    final code = q['code'];
    if (code != null && code != _code) {
      return Response.forbidden('{"error":"wrong code"}');
    }
    final member = RoomMember(
      fingerprint: fingerprint,
      alias: alias,
      deviceType: q['deviceType'] ?? 'mobile',
      host: host,
      port: int.tryParse(q['port'] ?? '') ?? _port,
    );
    final known = _upsertMember(member);
    if (known != _Known.same) _fanOutMember(member);
    return Response.ok(
      jsonEncode({
        'members': _members.map(_memberJson).toList(),
        'files': _files.map(_fileJson).toList(),
      }),
      headers: {'content-type': 'application/json'},
    );
  }

  /// Adds [member], or notes the new address of one we already had.
  _Known _upsertMember(RoomMember member) {
    final i = _members.indexWhere((m) => m.fingerprint == member.fingerprint);
    if (i >= 0 &&
        (member.host.isEmpty ||
            (_members[i].host == member.host &&
                _members[i].port == member.port))) {
      return _Known.same;
    }
    if (i >= 0) {
      _members[i] = member;
    } else {
      _members.add(member);
      _events.add(RoomMemberJoinedEvent(member));
    }
    if (member.host.isNotEmpty) {
      _endpoints[member.fingerprint] = (host: member.host, port: member.port);
    }
    return i >= 0 ? _Known.moved : _Known.added;
  }

  /// Tells the other members about [member] (new, or at a new address).
  void _fanOutMember(RoomMember member) {
    final payload = jsonEncode(_memberJson(member));
    for (final m in _members) {
      // Skip the member itself and the host self entry (fanning to our own
      // endpoint would POST to ourselves).
      if (m.fingerprint == member.fingerprint ||
          m.fingerprint == _hostFingerprint ||
          m.host.isEmpty) {
        continue;
      }
      _post(m.host, m.port, BIShareApi.roomMemberJoined, payload);
    }
  }

  Response _handleFiles(Request req) => Response.ok(
    jsonEncode(_files.map(_fileJson).toList()),
    headers: {'content-type': 'application/json'},
  );

  Future<Response> _handleDownload(Request req) async {
    final id = req.url.queryParameters['fileId'];
    final path = id == null ? null : _fileStorage[id];
    if (path == null || !File(path).existsSync()) {
      return Response.notFound('{"error":"file not found"}');
    }
    final file = File(path);
    final size = file.lengthSync();
    final mtimeMs = mtimeOf(file);
    return Response.ok(
      _activity.counted(
        file.openRead(),
        RoomTransfer(
          fileId: id!,
          name: _files.where((f) => f.id == id).firstOrNull?.fileName ?? '',
          alias: '',
          sending: true,
          done: 0,
          total: size,
        ),
      ),
      headers: {
        'content-type': 'application/octet-stream',
        'content-length': '$size',
        if (mtimeMs != null) 'x-file-mtime': '$mtimeMs',
      },
    );
  }

  Future<Response> _handleFileAdded(Request req) async {
    final body = _asMap(jsonDecode(await req.readAsString()));
    final file = RoomFile.fromJson(body);
    final idx = _files.indexWhere((f) => f.id == file.id);
    if (idx < 0) {
      _files.add(file);
      _events.add(RoomFileAddedEvent(file));
    } else if (file.thumbnail != null && _files[idx].thumbnail == null) {
      _files[idx] = file;
      _events.add(RoomFileAddedEvent(file));
    }
    return Response.ok('{"ok":true}');
  }

  Response _handleKicked(Request req) {
    _events.add(const RoomClosedEvent());
    _teardown();
    return Response.ok('{"ok":true}');
  }

  Future<Response> _handleMemberLeft(Request req) async {
    final body = _asMap(jsonDecode(await req.readAsString()));
    final fp = body['fingerprint'] as String?;
    if (fp != null) {
      _members.removeWhere((m) => m.fingerprint == fp);
      _endpoints.remove(fp);
      _events.add(RoomMemberLeftEvent(fp));
      // A leaving member notifies only the host, so the host must relay the
      // departure to the remaining peers — otherwise they keep a stale roster
      // entry (mirror of the join fan-out). Only the host relays; peers that
      // receive this relayed event just remove and never re-relay.
      if (_isHost) {
        final payload = jsonEncode({'fingerprint': fp});
        for (final m in _members) {
          if (m.fingerprint == _hostFingerprint || m.host.isEmpty) continue;
          _post(m.host, m.port, BIShareApi.roomMemberLeft, payload);
        }
      }
    }
    return Response.ok('{"ok":true}');
  }

  Future<Response> _handleMemberJoined(Request req) async {
    final body = _asMap(jsonDecode(await req.readAsString()));
    final fp = body['fingerprint'] as String?;
    if (fp != null && fp != _identity.fingerprint) {
      _upsertMember(RoomMember.fromJson(body));
    }
    return Response.ok('{"ok":true}');
  }

  // ---- Add / download files ----

  /// Share a local file into the room: store it, add it to our list, and
  /// broadcast `file-added` to the host + every member.
  Future<void> addFile(
    File file, {
    required String name,
    required String mime,
    String? thumbnailBase64,
  }) async {
    final id = _generateId();
    _fileStorage[id] = file.path;
    final room = RoomFile(
      id: id,
      fileName: name,
      fileType: mime,
      size: await file.length(),
      ownerFingerprint: _identity.fingerprint,
      ownerAlias: _identity.alias,
      thumbnail: thumbnailBase64,
    );
    _files.add(room);
    _events.add(RoomFileAddedEvent(room));
    _announceFile(room);
  }

  void _announceFile(RoomFile file) {
    final payload = jsonEncode(_fileJson(file));
    for (final e in _endpoints.entries) {
      _post(e.value.host, e.value.port, BIShareApi.roomFileAdded, payload);
    }
  }

  /// Download a shared file from its owner and record it in the Inbox.
  Future<File> downloadFile(RoomFile file) async {
    final ep = _endpoints[file.ownerFingerprint];
    if (ep == null) {
      throw const _LocalRoomException('That device is no longer reachable.');
    }
    final target = await _uniquePath(file.fileName);
    try {
      await _fetch(file, ep, target);
    } on Object {
      // _uniquePath reserved the name; don't leave an empty file behind.
      if (target.existsSync()) target.deleteSync();
      rethrow;
    }
    try {
      await _history.recordReceived(
        ReceivedFile(
          fileName: target.uri.pathSegments.last,
          savedPath: target.path,
          size: await target.length(),
          senderAlias: file.ownerAlias,
          receivedAt: DateTime.now(),
          verified: false,
          fileType: file.fileType,
        ),
      );
    } on Object {
      // downloaded fine; just not recorded
    }
    return target;
  }

  Future<void> _fetch(
    RoomFile file,
    ({String host, int port}) from,
    File target,
  ) => _activity.during(
    RoomTransfer(
      fileId: file.id,
      name: file.fileName,
      alias: file.ownerAlias,
      sending: false,
      done: 0,
      total: file.size,
    ),
    (onProgress) async {
      final res = await _dio.downloadUri(
        Uri.parse(
          'http://${from.host}:${from.port}${BIShareApi.roomDownload}?fileId=${file.id}',
        ),
        target.path,
        onReceiveProgress: onProgress,
      );
      await applyReceivedMtime(
        target,
        int.tryParse(res.headers.value('x-file-mtime') ?? ''),
      );
    },
  );

  /// Same as [downloadFile] but to a temp path (for previewing).
  Future<File> downloadToTemp(RoomFile file) async {
    final ep = _endpoints[file.ownerFingerprint];
    if (ep == null) {
      throw const _LocalRoomException('That device is no longer reachable.');
    }
    final safe = file.fileName.split(RegExp(r'[/\\]')).last;
    final target = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}bishare-room-${DateTime.now().microsecondsSinceEpoch}-$safe',
    );
    await _fetch(file, ep, target);
    return target;
  }

  // ---- Liveness + leave ----

  /// Member: is the host there, and still hosting this room? One at a time.
  Future<void> _checkHost() => _check ??= _askHost(_stay);

  Future<void> _askHost(int stay) async {
    try {
      final host = _endpoints[_hostFingerprint]!;
      final res = await _dio.getUri<dynamic>(
        Uri.parse('http://${host.host}:${host.port}${BIShareApi.roomInfo}'),
        // A sleeping phone can still accept a connection and never answer it.
        options: dio.Options(receiveTimeout: _pollInterval),
      );
      if (stay != _stay) return;
      final code = _asMap(res.data)['code'];
      if (code is String && code.isNotEmpty && code != _code) {
        _events.add(const RoomClosedEvent());
        _teardown();
        return;
      }
      if (_hostLost || _stale) await _catchUp(stay);
    } on Object {
      if (stay != _stay || _hostLost) return;
      _hostLost = true;
      _events.add(const RoomConnectionEvent(connected: false));
    } finally {
      if (stay == _stay) _check = null;
    }
  }

  /// Joins the host again and settles what either side missed: its list of
  /// members and files replaces ours, and files it does not have are kept and,
  /// when they are ours, announced again.
  Future<void> _catchUp(int stay) async {
    final (members, files) = await _requestJoin();
    if (stay != _stay) return;
    _members
      ..clear()
      ..addAll(members.where((m) => m.fingerprint != _identity.fingerprint));
    for (final m in _members) {
      if (m.host.isNotEmpty) {
        _endpoints[m.fingerprint] = (host: m.host, port: m.port);
      }
    }
    final listed = {for (final f in files) f.id};
    final unlisted = _files.where((f) => !listed.contains(f.id)).toList();
    _files
      ..clear()
      ..addAll(files)
      ..addAll(unlisted);
    for (final f in unlisted) {
      if (f.ownerFingerprint == _identity.fingerprint) _announceFile(f);
    }
    _stale = false;
    _events.add(RoomSyncEvent(null, _members.toList(), _files.toList()));
    if (_hostLost) {
      _hostLost = false;
      _events.add(const RoomConnectionEvent(connected: true));
    }
  }

  Future<void> leave() async {
    if (_isHost) {
      // Tell everyone the room is closing.
      final me = _identity.fingerprint;
      for (final e in _endpoints.entries) {
        if (e.key == me) continue;
        _post(e.value.host, e.value.port, BIShareApi.roomKicked, '');
      }
    } else {
      final payload = jsonEncode({'fingerprint': _identity.fingerprint});
      final host = _endpoints[_hostFingerprint];
      // Not awaited: the host may be asleep, and leaving must not wait for it.
      if (host != null) {
        _post(host.host, host.port, BIShareApi.roomMemberLeft, payload);
      }
    }
    _teardown();
  }

  void _teardown() {
    _active = false;
    _stay++;
    _check = null;
    _hostLost = false;
    _stale = false;
    _pollTimer?.cancel();
    _pollTimer = null;
    _discoverySub?.cancel();
    _discovery?.stop();
    _discovery = null;
    _broadcast?.stop();
    _broadcast = null;
    _http?.close(force: true);
    _http = null;
    _members.clear();
    _files.clear();
    _fileStorage.clear();
    _endpoints.clear();
  }

  // ---- helpers ----

  Map<String, dynamic> _memberJson(RoomMember m) => {
    'fingerprint': m.fingerprint,
    'alias': m.alias,
    'deviceType': m.deviceType,
    'host': m.host,
    'port': m.port,
  };

  Map<String, dynamic> _fileJson(RoomFile f) => {
    'id': f.id,
    'fileName': f.fileName,
    'fileType': f.fileType,
    'size': f.size,
    'ownerAlias': f.ownerAlias,
    'ownerFingerprint': f.ownerFingerprint,
    'addedAt': DateTime.now().toUtc().toIso8601String(),
    if (f.thumbnail != null) 'thumbnail': f.thumbnail,
  };

  void _post(String host, int port, String path, String body) {
    _dio
        .postUri<dynamic>(
          Uri.parse('http://$host:$port$path'),
          data: body,
          options: dio.Options(
            contentType: 'application/json',
            receiveTimeout: const Duration(seconds: 10),
          ),
        )
        .ignore();
  }

  Map<String, dynamic> _asMap(dynamic v) =>
      v is Map ? v.cast<String, dynamic>() : <String, dynamic>{};

  String _generateCode() {
    final rand = Random.secure();
    return List.generate(
      ShareCodes.roomLength,
      (_) => ShareCodes.roomCharset[rand.nextInt(ShareCodes.roomCharset.length)],
    ).join();
  }

  String _generateId() {
    final rand = Random.secure();
    return List.generate(
      16,
      (_) => ShareCodes.roomCharset[rand.nextInt(ShareCodes.roomCharset.length)],
    ).join();
  }

  Future<File> _uniquePath(String fileName) async {
    // The type subfolder (or the folder chosen for the type), like every
    // other receive path (ReceiveFolders).
    final dir = ReceiveFolders.dirFor(_server.saveDirectory, fileName, null);
    final safe = fileName.split(RegExp(r'[/\\]')).last.trim();
    final base = safe.isEmpty ? 'file' : safe;
    final dot = base.lastIndexOf('.');
    final stem = dot > 0 ? base.substring(0, dot) : base;
    final ext = dot > 0 ? base.substring(dot) : '';
    var candidate = base;
    var n = 1;
    while (true) {
      final file = File('${dir.path}${Platform.pathSeparator}$candidate');
      try {
        file.createSync(exclusive: true);
        return file;
      } on FileSystemException {
        candidate = '$stem ($n)$ext';
        n++;
      }
    }
  }
}

enum _Known { same, moved, added }

class _LocalRoomException implements Exception {
  const _LocalRoomException(this.message);
  final String message;
  @override
  String toString() => message;
}
