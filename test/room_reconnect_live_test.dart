import 'dart:async';
import 'dart:io';

import 'package:bishare/core/identity/device_identity.dart';
import 'package:bishare/core/server/transfer_server.dart';
import 'package:bishare/features/history/data/history_repository.dart';
import 'package:bishare/features/room/data/room_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A Cloud room whose connection is cut and comes back, over a local room
/// worker. The socket goes through a proxy here, so it can be cut:
///
///   cd bishare-api && npx wrangler dev --port 8799
///   flutter test test/room_reconnect_live_test.dart \
///     --dart-define=BISHARE_API_BASE=http://127.0.0.1:8799 \
///     --dart-define=BISHARE_WS_BASE=ws://127.0.0.1:8798
const _live = bool.hasEnvironment('BISHARE_WS_BASE');

class _Identity implements DeviceIdentity {
  @override
  String get fingerprint => 'live-fp';
  @override
  String get alias => 'Live';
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

void main() {
  test('a cut connection is reported, then the room is back', () async {
    SharedPreferences.setMockInitialValues({});
    final sockets = <Socket>[];
    final proxy = await ServerSocket.bind('127.0.0.1', 8798);
    proxy.listen((client) async {
      final upstream = await Socket.connect('127.0.0.1', 8799);
      sockets.addAll([client, upstream]);
      unawaited(client.cast<List<int>>().pipe(upstream).catchError((_) {}));
      unawaited(upstream.cast<List<int>>().pipe(client).catchError((_) {}));
    });
    addTearDown(proxy.close);
    final room = RoomService(
      _Identity(),
      _Server(),
      _History(),
      await SharedPreferences.getInstance(),
    );
    final events = <RoomEvent>[];
    room.events.listen(events.add);
    Future<void> until(bool Function() done) async {
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (!done() && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    final session = await room.createRemote();
    await until(() => events.whereType<RoomSyncEvent>().isNotEmpty);
    for (final s in sockets) {
      s.destroy();
    }
    await until(() => events.whereType<RoomConnectionEvent>().length == 2);
    expect(
      [for (final e in events.whereType<RoomConnectionEvent>()) e.connected],
      [false, true],
    );
    expect(events.whereType<RoomSyncEvent>(), hasLength(2));
    expect(events.whereType<RoomClosedEvent>(), isEmpty);
    await room.close(session.code, session.hostToken!);
  }, skip: !_live ? 'needs a local room worker' : false);
}
