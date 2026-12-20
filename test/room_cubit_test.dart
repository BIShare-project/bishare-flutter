import 'dart:async';

import 'package:bishare/features/room/data/local_room_service.dart';
import 'package:bishare/features/room/data/room_activity.dart';
import 'package:bishare/features/room/data/room_service.dart';
import 'package:bishare/features/room/data/webrtc_room_service.dart';
import 'package:bishare/features/room/domain/room_models.dart';
import 'package:bishare/features/room/presentation/room_cubit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _Remote extends Mock implements RoomService {}

class _Local extends Mock implements LocalRoomService {}

class _Webrtc extends Mock implements WebrtcRoomService {}

void main() {
  late StreamController<RoomEvent> remote;
  late RoomCubit cubit;

  setUp(() async {
    remote = StreamController.broadcast();
    final service = _Remote();
    final local = _Local();
    final webrtc = _Webrtc();
    when(() => service.events).thenAnswer((_) => remote.stream);
    when(() => service.security).thenReturn(RoomSecurity.encrypted);
    when(service.createRemote).thenAnswer(
      (_) async => const RoomSession(
        code: 'ABCD',
        hostFingerprint: 'me',
        hostAlias: 'Me',
        isHost: true,
      ),
    );
    when(() => local.events).thenAnswer((_) => const Stream.empty());
    when(() => webrtc.events).thenAnswer((_) => const Stream.empty());
    cubit = RoomCubit(service, local, webrtc, RoomActivity());
    await cubit.createRoom();
  });

  tearDown(() async {
    await cubit.close();
    await remote.close();
  });

  Future<void> send(RoomEvent e) async {
    remote.add(e);
    await pumpEventQueue();
  }

  const file = RoomFile(
    id: 'f',
    fileName: 'a.txt',
    fileType: 'text/plain',
    size: 1,
    ownerFingerprint: 'x',
    ownerAlias: 'X',
  );

  test('losing the connection keeps the room and its files', () async {
    await send(const RoomFileAddedEvent(file));
    await send(const RoomConnectionEvent(connected: false));
    expect(cubit.state.status, RoomStatus.inRoom);
    expect(cubit.state.reconnecting, isTrue);
    expect(cubit.state.files, [file]);
    await send(const RoomConnectionEvent(connected: true));
    expect(cubit.state.reconnecting, isFalse);
  });

  test('a closed room says so instead of disappearing', () async {
    await send(const RoomClosedEvent());
    expect(cubit.state.status, RoomStatus.error);
    expect(cubit.state.error, 'room.closed');
    expect(cubit.state.session, isNull);
  });
}
