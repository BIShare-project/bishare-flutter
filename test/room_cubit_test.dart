import 'dart:async';

import 'package:bishare/features/room/data/local_room_service.dart';
import 'package:bishare/features/room/data/room_activity.dart';
import 'package:bishare/features/room/data/room_service.dart';
import 'package:bishare/features/room/data/saved_room_pairing.dart';
import 'package:bishare/features/room/data/saved_room_service.dart';
import 'package:bishare/features/room/data/webrtc_room_service.dart';
import 'package:bishare/features/room/domain/room_models.dart';
import 'package:bishare/features/room/domain/saved_room.dart';
import 'package:bishare/features/room/presentation/room_cubit.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _Remote extends Mock implements RoomService {}

class _Local extends Mock implements LocalRoomService {}

class _Webrtc extends Mock implements WebrtcRoomService {}

class _Saved extends Mock implements SavedRoomService {}

class _Pairing extends Mock implements SavedRoomPairing {}

class _Join extends Mock implements PendingJoin {}

void main() {
  late StreamController<RoomEvent> remote;
  late RoomCubit cubit;
  late _Pairing pairing;
  late _Local local;

  setUpAll(() => registerFallbackValue(Duration.zero));
  setUp(() async {
    remote = StreamController.broadcast();
    final service = _Remote();
    local = _Local();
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
    // No room of any other kind has the code that is typed.
    when(() => service.joinRemote(any())).thenAnswer(
      (_) async => throw DioException(
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: 404),
      ),
    );
    when(
      () => local.joinLocal(any(), timeout: any(named: 'timeout')),
    ).thenAnswer((_) async => null);
    when(
      () => webrtc.joinWebrtc(any(), timeout: any(named: 'timeout')),
    ).thenAnswer((_) async => null);
    final saved = _Saved();
    pairing = _Pairing();
    when(() => saved.pairing).thenReturn(pairing);
    when(
      () => pairing.ask(any(), timeout: any(named: 'timeout')),
    ).thenAnswer((_) async => null);
    cubit = RoomCubit(service, local, webrtc, saved, RoomActivity());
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

  group('a code of a saved room', () {
    const home = SavedRoomView(tag: 'T', name: 'Home', members: [], files: []);
    late Completer<SavedRoomView?> answer;
    late _Join join;

    setUp(() {
      answer = Completer();
      join = _Join();
      when(() => join.alias).thenReturn('Laptop');
      when(() => join.number).thenReturn('123456');
      when(() => join.done).thenAnswer((_) => answer.future);
      when(
        () => pairing.ask(any(), timeout: any(named: 'timeout')),
      ).thenAnswer((_) async => join);
    });

    test('shows the number while the other device decides', () async {
      await cubit.joinRoom('wxyz');
      expect(cubit.state.status, RoomStatus.asking);
      expect(cubit.state.asking, same(join));
      verify(
        () => pairing.ask('WXYZ', timeout: any(named: 'timeout')),
      ).called(1);
    });

    test('let in: back to the lobby, with the room to open', () async {
      await cubit.joinRoom('wxyz');
      answer.complete(home);
      await pumpEventQueue();
      expect(cubit.state.status, RoomStatus.lobby);
      expect(cubit.state.joined, 'T');
      expect(cubit.state.asking, isNull);
    });

    test('refused: says by whom', () async {
      await cubit.joinRoom('wxyz');
      answer.complete(null);
      await pumpEventQueue();
      expect(cubit.state.status, RoomStatus.error);
      expect(cubit.state.error, 'room.saved_refused');
    });

    test('given up here: the lobby, without an error', () async {
      when(() => join.cancel).thenReturn(() => answer.complete(null));
      await cubit.joinRoom('wxyz');
      cubit.stopAsking();
      await pumpEventQueue();
      expect(cubit.state.status, RoomStatus.lobby);
      expect(cubit.state.error, isEmpty);
      expect(cubit.state.joined, isNull);
    });
  });

  test('a code nobody has says so once every kind of room was tried', () async {
    await cubit.joinRoom('wxyz');
    expect(cubit.state.status, RoomStatus.error);
    expect(cubit.state.error, 'room.error_not_found');
  });

  test(
    'a late answer of a saved room does not disturb the room joined',
    () async {
      final late = Completer<PendingJoin?>();
      when(
        () => pairing.ask(any(), timeout: any(named: 'timeout')),
      ).thenAnswer((_) => late.future);
      final join = _Join();
      var cancelled = 0;
      when(() => join.cancel).thenReturn(() => cancelled++);
      when(
        () => local.joinLocal(any(), timeout: any(named: 'timeout')),
      ).thenAnswer(
        (_) async => (
          const RoomSession(
            code: 'WXYZ',
            hostFingerprint: 'h',
            hostAlias: 'H',
            isHost: false,
            remote: false,
          ),
          const <RoomMember>[],
          const <RoomFile>[],
        ),
      );
      await cubit.joinRoom('wxyz');
      expect(cubit.state.status, RoomStatus.inRoom);
      late.complete(join);
      await pumpEventQueue();
      expect(cubit.state.status, RoomStatus.inRoom);
      expect(cancelled, 1);
    },
  );
}
