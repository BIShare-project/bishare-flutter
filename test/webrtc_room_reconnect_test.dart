import 'dart:async';
import 'dart:io';

import 'package:bishare/core/identity/device_identity.dart';
import 'package:bishare/core/server/transfer_server.dart';
import 'package:bishare/features/history/data/history_repository.dart';
import 'package:bishare/features/room/data/room_service.dart';
import 'package:bishare/features/room/data/webrtc_room_service.dart';
import 'package:bishare/features/room/data/webrtc_signaling.dart';
import 'package:flutter_test/flutter_test.dart';

class _Identity implements DeviceIdentity {
  @override
  String get fingerprint => 'host-fp';
  @override
  String get alias => 'Host';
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

class _Signaling extends WebrtcSignaling {
  _Signaling(super.self, super.code);
  int connects = 0;
  @override
  void connect() => connects++;
  @override
  void close() {}
}

/// Keeps the TURN-credential warm-up off the network.
class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('offline');
}

void main() {
  late _Signaling sig;
  late WebrtcRoomService room;
  late List<RoomEvent> events;
  late StreamSubscription<RoomEvent> sub;
  const retry = Duration(milliseconds: 20);

  setUp(() {
    HttpOverrides.global = _Offline();
    room = WebrtcRoomService(
      _Identity(),
      _Server(),
      _History(),
      signaling: (self, code) => sig = _Signaling(self, code),
      retryAfter: retry,
    );
    events = [];
    sub = room.events.listen(events.add);
    room.hostLocal('ABCD');
  });

  tearDown(() async {
    await room.leave();
    await sub.cancel();
    HttpOverrides.global = null;
  });

  SignalPeer peer(String id) => SignalPeer(peerId: id, alias: id, emoji: '');

  test('browsers can find the room again after a drop', () async {
    expect(sig.connects, 1);
    sig.onClose!();
    await Future<void>.delayed(retry * 3);
    expect(sig.connects, 2);
  });

  test('refusals are retried ever more slowly', () async {
    sig.onClose!();
    await Future<void>.delayed(retry * 1.5);
    expect(sig.connects, 2);
    sig.onClose!();
    await Future<void>.delayed(retry * 1.5);
    expect(sig.connects, 2);
    await Future<void>.delayed(retry * 1.5);
    expect(sig.connects, 3);
  });

  test('a browser that left during the drop is removed', () async {
    sig.onPeers!([peer('a'), peer('b')]);
    sig.onClose!();
    sig.onPeers!([peer('b')]);
    await pumpEventQueue();
    expect(
      [for (final e in events.whereType<RoomMemberLeftEvent>()) e.fingerprint],
      ['a'],
    );
    expect(events.whereType<RoomMemberJoinedEvent>(), hasLength(2));
  });

  test('leaving ends the retries', () async {
    sig.onClose!();
    await room.leave();
    await Future<void>.delayed(retry * 3);
    expect(sig.connects, 1);
  });
}
