import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bishare/core/constants/protocol.dart';
import 'package:bishare/core/identity/device_identity.dart';
import 'package:bishare/core/server/transfer_server.dart';
import 'package:bishare/core/telemetry/telemetry_service.dart';
import 'package:bishare/features/history/data/history_repository.dart';
import 'package:bishare/features/room/data/local_room_service.dart';
import 'package:bishare/features/room/data/room_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _Identity implements DeviceIdentity {
  @override
  String get fingerprint => 'member-fp';
  @override
  String get alias => 'Member';
  @override
  String get deviceType => 'mobile';
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Server implements TransferServer {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _History implements HistoryRepository {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Telemetry implements TelemetryService {
  @override
  void recordLocalRoom() {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// A room host on loopback that can fall asleep (stop answering) and wake up
/// on the same port, like a phone whose screen went off.
class _Host {
  HttpServer? _http;
  int port = 0;
  String code = 'ABCD';
  String fingerprint = 'host-fp';
  final files = <Map<String, dynamic>>[];

  /// Files other members told us about.
  final announced = <Map<String, dynamic>>[];
  int infos = 0;

  /// Accepts requests but never answers them.
  bool frozen = false;

  Map<String, dynamic> get member => {
    'fingerprint': fingerprint,
    'alias': 'Host',
    'deviceType': 'desktop',
    'host': '127.0.0.1',
    'port': port,
  };

  Future<void> wake() async {
    final http = await HttpServer.bind('127.0.0.1', port);
    _http = http;
    port = http.port;
    http.listen((req) async {
      final sent = await utf8.decodeStream(req);
      if (frozen) return;
      final Object body;
      switch (req.uri.path) {
        case BIShareApi.roomJoin:
          body = {
            'members': [member],
            'files': files,
          };
        case BIShareApi.roomInfo:
          infos++;
          body = {'code': code, 'hostFingerprint': fingerprint};
        case BIShareApi.roomFileAdded:
          announced.add(jsonDecode(sent) as Map<String, dynamic>);
          body = {'ok': true};
        default:
          body = {'ok': true};
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(body));
      await req.response.close();
    });
  }

  Future<void> sleep() async {
    await _http?.close(force: true);
    _http = null;
  }
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind('127.0.0.1', 0);
  final port = s.port;
  await s.close();
  return port;
}

const _poll = Duration(milliseconds: 100);

void main() {
  late _Host host;
  late LocalRoomService member;
  late List<RoomEvent> events;
  late StreamSubscription<RoomEvent> sub;
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('bishare-local-room-');
    host = _Host();
    await host.wake();
    member = LocalRoomService(
      _Identity(),
      _Server(),
      _History(),
      _Telemetry(),
      port: await _freePort(),
      pollInterval: _poll,
    );
    events = [];
    sub = member.events.listen(events.add);
    await member.joinHost(
      code: 'ABCD',
      hostIp: '127.0.0.1',
      hostPort: host.port,
      hostAlias: 'Host',
      hostFingerprint: 'host-fp',
    );
  });

  tearDown(() async {
    await member.leave();
    await sub.cancel();
    await host.sleep();
    await tmp.delete(recursive: true);
  });

  Future<void> settle([int polls = 6]) => Future<void>.delayed(_poll * polls);

  List<bool> connection() => [
    for (final e in events.whereType<RoomConnectionEvent>()) e.connected,
  ];

  test('a host that stops answering does not close the room', () async {
    await host.sleep();
    await settle();
    expect(events.whereType<RoomClosedEvent>(), isEmpty);
  });

  test('a silent host is reported once, and once more when it is back', () async {
    await host.sleep();
    await settle();
    expect(connection(), [false]);
    await host.wake();
    await settle();
    expect(connection(), [false, true]);
  });

  test('a host that accepts but never answers counts as silent', () async {
    host.frozen = true;
    await settle();
    expect(connection(), [false]);
    host.frozen = false;
  });

  test('back in touch, the room catches up on files it missed', () async {
    await host.sleep();
    await settle();
    host.files.add(_hostFile('missed'));
    await host.wake();
    await settle();
    final sync = events.whereType<RoomSyncEvent>().single;
    expect([for (final f in sync.files) f.id], ['missed']);
  });

  test('a file shared while the host slept reaches it afterwards', () async {
    await host.sleep();
    await settle();
    final file = File('${tmp.path}/note.txt')..writeAsStringSync('hi');
    await member.addFile(file, name: 'note.txt', mime: 'text/plain');
    await settle(1); // the announcement fails while the host is asleep
    await host.wake();
    await settle();
    expect([for (final f in host.announced) f['fileName']], ['note.txt']);
    final sync = events.whereType<RoomSyncEvent>().single;
    expect([for (final f in sync.files) f.fileName], ['note.txt']);
  });

  test('a host that opened another room has closed this one', () async {
    host.code = 'WXYZ';
    await settle();
    expect(events.whereType<RoomClosedEvent>(), hasLength(1));
  });

  test('a host that moved to another address is followed', () async {
    await host.sleep();
    host.port = 0; // wakes up somewhere else
    await host.wake();
    await _post(member.port, BIShareApi.roomMemberJoined, host.member);
    await settle();
    final before = host.infos;
    await settle();
    expect(host.infos, greaterThan(before));
  });

  test('leaving while the host is silent ends the checks', () async {
    await host.sleep();
    await settle();
    await member.leave();
    events.clear();
    await host.wake();
    await settle(1); // a check already on its way may still land
    final before = host.infos;
    await settle();
    expect(events, isEmpty);
    expect(host.infos, before);
  });

  test('leaving does not wait for a host that never answers', () async {
    host.frozen = true;
    final watch = Stopwatch()..start();
    await member.leave();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    host.frozen = false;
  });

  group('coming back to the app', () {
    test('catches up even when no check failed meanwhile', () async {
      host.files.add(_hostFile('missed'));
      await member.resume();
      await pumpEventQueue(); // events land a turn after they are added
      final sync = events.whereType<RoomSyncEvent>().single;
      expect([for (final f in sync.files) f.id], ['missed']);
      expect(connection(), isEmpty);
    });

    test('reopens our server when the system closed it', () async {
      await member.server!.close(force: true);
      await expectLater(
        _get(member.port, BIShareApi.roomInfo),
        throwsA(isA<SocketException>()),
      );
      await member.resume();
      expect((await _get(member.port, BIShareApi.roomInfo))['code'], 'ABCD');
    });

    test('does nothing outside a room', () async {
      await member.leave();
      events.clear();
      await member.resume();
      expect(events, isEmpty);
      expect(member.server, isNull);
    });
  });

  test('a member that moved is reached at its new address', () async {
    // The host side: its server answers joins from anyone.
    final moved = _Host()..fingerprint = 'peer-fp';
    await moved.wake();
    addTearDown(moved.sleep);
    Uri join(int port) => Uri.parse(
      'http://127.0.0.1:${member.port}${BIShareApi.roomJoin}'
      '?fingerprint=peer-fp&alias=Peer&host=127.0.0.1&port=$port',
    );
    await _request('POST', join(await _freePort()));
    await _request('POST', join(moved.port));
    final file = File('${tmp.path}/a.txt')..writeAsStringSync('a');
    await member.addFile(file, name: 'a.txt', mime: 'text/plain');
    await settle(2);
    expect([for (final f in moved.announced) f['fileName']], ['a.txt']);
    expect(events.whereType<RoomMemberJoinedEvent>(), hasLength(1));
  });
}

Map<String, dynamic> _hostFile(String id) => {
  'id': id,
  'fileName': '$id.txt',
  'fileType': 'text/plain',
  'size': 1,
  'ownerFingerprint': 'host-fp',
  'ownerAlias': 'Host',
};

Future<Map<String, dynamic>> _request(
  String method,
  Uri uri, [
  Object? body,
]) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, uri);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close();
    return jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, dynamic>> _get(int port, String path) =>
    _request('GET', Uri.parse('http://127.0.0.1:$port$path'));

Future<Map<String, dynamic>> _post(int port, String path, Object body) =>
    _request('POST', Uri.parse('http://127.0.0.1:$port$path'), body);
