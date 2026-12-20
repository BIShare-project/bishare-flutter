import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bishare/core/di/locator.dart';
import 'package:bishare/core/ui/app_showcase.dart';
import 'package:bishare/core/ui/app_ui.dart';
import 'package:bishare/features/discovery/data/discovery_service.dart';
import 'package:bishare/features/room/data/local_room_service.dart';
import 'package:bishare/features/room/data/room_activity.dart';
import 'package:bishare/features/room/data/room_service.dart';
import 'package:bishare/features/room/data/saved_room_pairing.dart';
import 'package:bishare/features/room/data/saved_room_service.dart';
import 'package:bishare/features/room/data/saved_room_transfers.dart';
import 'package:bishare/features/room/data/webrtc_room_service.dart';
import 'package:bishare/features/room/domain/room_models.dart';
import 'package:bishare/features/room/domain/saved_room.dart';
import 'package:bishare/features/room/presentation/room_cubit.dart';
import 'package:bishare/features/room/presentation/room_page.dart';
import 'package:bishare/features/room/presentation/saved_room_page.dart';
import 'package:bishare/features/room/presentation/saved_rooms_cubit.dart';
import 'package:bishare/features/room/presentation/widgets/room_file_row.dart';
// The texts the user reads, without loading assets in a test.
// ignore: implementation_imports
import 'package:easy_localization/src/localization.dart';
// ignore: implementation_imports
import 'package:easy_localization/src/translations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

class _Rooms extends Mock implements SavedRoomService {}

class _Transfers extends Mock implements SavedRoomTransfers {}

class _Pairing extends Mock implements SavedRoomPairing {}

class _Discovery extends Mock implements DiscoveryService {}

class _Request extends Mock implements JoinRequest {}

class _Join extends Mock implements PendingJoin {}

class _Remote extends Mock implements RoomService {}

class _Local extends Mock implements LocalRoomService {}

class _Webrtc extends Mock implements WebrtcRoomService {}

const _laptop = SavedRoomDevice(
  fingerprint: 'lap',
  alias: 'Laptop',
  deviceType: 'macos',
  present: true,
);
const _tablet = SavedRoomDevice(
  fingerprint: 'tab',
  alias: 'Tablet',
  deviceType: 'android',
  present: false,
);

SavedRoomItem _file(String id, String name, {SavedRoomDevice? from}) =>
    SavedRoomItem(
      file: RoomFile(
        id: id,
        fileName: name,
        fileType: 'application/pdf',
        size: 2048,
        ownerFingerprint: from?.fingerprint ?? 'me',
        ownerAlias: from?.alias ?? 'Phone',
      ),
      mine: from == null,
      available: from?.present ?? true,
    );

SavedRoomView _home({
  List<SavedRoomDevice> members = const [_laptop, _tablet],
  List<SavedRoomItem> files = const [],
  DateTime? expiresAt,
}) => SavedRoomView(
  tag: 'home',
  name: 'Home',
  members: members,
  files: files,
  expiresAt: expiresAt,
);

void main() {
  late _Rooms rooms;
  late _Transfers transfers;
  late _Pairing pairing;
  late _Discovery discovery;
  late ValueNotifier<List<JoinRequest>> requests;
  late StreamController<List<SavedRoomView>> changes;
  late RoomActivity activity;
  late RoomCubit quick;

  setUpAll(() {
    registerFallbackValue(Duration.zero);
    Localization.load(
      const Locale('en'),
      translations: Translations(
        jsonDecode(File('assets/translations/en.json').readAsStringSync())
            as Map<String, dynamic>,
      ),
    );
  });

  setUp(() {
    rooms = _Rooms();
    transfers = _Transfers();
    pairing = _Pairing();
    discovery = _Discovery();
    requests = ValueNotifier(const []);
    changes = StreamController.broadcast(sync: true);
    activity = RoomActivity();
    when(() => rooms.changes).thenAnswer((_) => changes.stream);
    when(() => rooms.transfers).thenReturn(transfers);
    when(() => rooms.pairing).thenReturn(pairing);
    when(() => pairing.requests).thenReturn(requests);
    when(() => pairing.open(any())).thenReturn('KMPR');
    when(() => discovery.advertising).thenReturn(true);
    getIt
      ..allowReassignment = true
      ..registerSingleton<RoomActivity>(activity);
  });

  Future<void> pump(
    WidgetTester tester,
    List<SavedRoomView> now, {
    String at = '/',
    _Pairing? asks,
  }) async {
    tester.view.physicalSize = const Size(390, 844) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final showcase = registerAppShowcase();
    addTearDown(showcase.unregister);
    when(() => rooms.rooms).thenReturn(now);
    final remote = _Remote();
    final local = _Local();
    final webrtc = _Webrtc();
    when(() => remote.events).thenAnswer((_) => const Stream.empty());
    when(() => local.events).thenAnswer((_) => const Stream.empty());
    when(() => webrtc.events).thenAnswer((_) => const Stream.empty());
    when(() => remote.joinRemote(any())).thenAnswer(
      (_) =>
          Completer<(RoomSession, List<RoomMember>, List<RoomFile>)>().future,
    );
    when(
      () => local.joinLocal(any(), timeout: any(named: 'timeout')),
    ).thenAnswer((_) async => null);
    when(
      () => webrtc.joinWebrtc(any(), timeout: any(named: 'timeout')),
    ).thenAnswer((_) async => null);
    quick = RoomCubit(remote, local, webrtc, rooms, activity);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: RoomPage()),
          routes: [
            GoRoute(
              path: 'room/:tag',
              builder: (_, s) => SavedRoomPage(tag: s.pathParameters['tag']!),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider(create: (_) => SavedRoomsCubit(rooms, discovery)),
          BlocProvider(create: (_) => quick),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    if (at != '/') {
      unawaited(router.push(at));
      await tester.pumpAndSettle();
    }
  }

  /// Lets a toast and a spinner come and go without waiting for them to end.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await settle(tester);
  }

  group('the lobby', () {
    testWidgets('lists saved rooms with who is here, and opens one', (
      tester,
    ) async {
      await pump(tester, [
        _home(),
        const SavedRoomView(
          tag: 'office',
          name: 'Office',
          members: [_tablet],
          files: [],
        ),
      ]);
      expect(find.text('Saved rooms'), findsOneWidget);
      expect(find.text('Active · Laptop'), findsOneWidget);
      expect(find.text('Waiting for its devices'), findsOneWidget);
      await tapText(tester, 'Home');
      expect(find.byType(SavedRoomPage), findsOneWidget);
    });

    testWidgets('has no empty section when there are none', (tester) async {
      await pump(tester, const []);
      expect(find.text('Saved rooms'), findsNothing);
      expect(find.text('Saved room'), findsOneWidget);
    });

    testWidgets('makes a room with a name and opens it', (tester) async {
      await pump(tester, const []);
      when(
        () => rooms.create(any(), expiresAt: any(named: 'expiresAt')),
      ).thenAnswer((_) async {
        changes.add([_home(members: const [])]);
        return _home(members: const []);
      });
      await tapText(tester, 'Saved room');
      await tapText(tester, 'Create room');
      verifyNever(
        () => rooms.create(any(), expiresAt: any(named: 'expiresAt')),
      );
      await tester.enterText(find.byType(TextField).last, ' Home ');
      await tester.pump();
      await tapText(tester, 'Create room');
      verify(() => rooms.create('Home')).called(1);
      expect(find.byType(SavedRoomPage), findsOneWidget);
      expect(find.text('No other devices yet'), findsOneWidget);
    });

    testWidgets('a new room can delete itself', (tester) async {
      await pump(tester, const []);
      when(
        () => rooms.create(any(), expiresAt: any(named: 'expiresAt')),
      ).thenAnswer((_) async => _home());
      await tapText(tester, 'Saved room');
      await tester.enterText(find.byType(TextField).last, 'Meeting');
      await tapText(tester, 'Delete automatically');
      await tapText(tester, 'In 1 hour');
      expect(find.textContaining('Deletes itself'), findsOneWidget);
      final before = DateTime.now();
      await tapText(tester, 'Create room');
      final at =
          verify(
                () => rooms.create(
                  'Meeting',
                  expiresAt: captureAny(named: 'expiresAt'),
                ),
              ).captured.single
              as DateTime;
      expect(at.difference(before).inMinutes, inInclusiveRange(59, 60));
    });
  });

  group('joining', () {
    testWidgets('shows the number, then opens the room', (tester) async {
      await pump(tester, const []);
      final answer = Completer<SavedRoomView?>();
      final join = _Join();
      when(() => join.alias).thenReturn('Laptop');
      when(() => join.number).thenReturn('482913');
      when(() => join.done).thenAnswer((_) => answer.future);
      when(
        () => pairing.ask(any(), timeout: any(named: 'timeout')),
      ).thenAnswer((_) async => join);
      unawaited(quick.joinRoom('KMPR'));
      await settle(tester);
      expect(find.text('Waiting for Laptop'), findsOneWidget);
      expect(
        find.text('Tap Allow on Laptop if it shows the same number.'),
        findsOneWidget,
      );
      expect(find.textContaining('482'), findsOneWidget);
      changes.add([_home()]);
      answer.complete(_home());
      await settle(tester);
      expect(find.byType(SavedRoomPage), findsOneWidget);
      expect(quick.state.status, RoomStatus.lobby);
      // The lobby below must not bring the keyboard up over the room.
      expect(tester.testTextInput.isVisible, isFalse);
    });

    testWidgets('can be given up', (tester) async {
      await pump(tester, const []);
      final join = _Join();
      var cancelled = false;
      when(() => join.alias).thenReturn('Laptop');
      when(() => join.number).thenReturn('482913');
      when(
        () => join.done,
      ).thenAnswer((_) => Completer<SavedRoomView?>().future);
      when(() => join.cancel).thenReturn(() => cancelled = true);
      when(
        () => pairing.ask(any(), timeout: any(named: 'timeout')),
      ).thenAnswer((_) async => join);
      unawaited(quick.joinRoom('KMPR'));
      await settle(tester);
      await tapText(tester, 'Cancel');
      expect(cancelled, isTrue);
      expect(find.text('Start a room'), findsOneWidget);
    });
  });

  group('the room', () {
    testWidgets('says who is away, also to a screen reader', (tester) async {
      final semantics = tester.ensureSemantics();
      await pump(tester, [_home()], at: '/room/home');
      expect(find.text('Active · Laptop'), findsOneWidget);
      expect(
        tester.getSemantics(find.text('Tablet')),
        isSemantics(value: 'Away'),
      );
      expect(tester.getSemantics(find.text('Laptop')), isSemantics(value: ''));
      semantics.dispose();
    });

    testWidgets('downloads from a device that is here', (tester) async {
      final file = _file('a', 'plan.pdf', from: _laptop);
      when(
        () => transfers.download('home', 'a'),
      ).thenAnswer((_) async => File('plan.pdf'));
      await pump(tester, [
        _home(files: [file]),
      ], at: '/room/home');
      await tester.tap(find.byTooltip('Download'));
      await settle(tester);
      verify(() => transfers.download('home', 'a')).called(1);
      expect(find.text('Saved plan.pdf'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('says so at once when the device of a file is away', (
      tester,
    ) async {
      await pump(tester, [
        _home(files: [_file('a', 'plan.pdf', from: _tablet)]),
      ], at: '/room/home');
      expect(find.text('Tablet is away'), findsOneWidget);
      await tester.tap(find.byTooltip('Download'));
      await settle(tester);
      verifyNever(() => transfers.download(any(), any()));
      expect(
        find.textContaining('Tablet is not on this network right now'),
        findsOneWidget,
      );
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    for (final (problem, text) in [
      (SavedRoomFileProblem.gone, 'Laptop no longer has this file.'),
      (
        SavedRoomFileProblem.storage,
        'The file could not be saved here. Check the free space.',
      ),
      (SavedRoomFileProblem.stopped, null),
    ]) {
      testWidgets('a download that ends as ${problem.name}', (tester) async {
        when(
          () => transfers.download('home', 'a'),
        ).thenThrow(SavedRoomFileException(problem));
        await pump(tester, [
          _home(files: [_file('a', 'plan.pdf', from: _laptop)]),
        ], at: '/room/home');
        await tester.tap(find.byTooltip('Download'));
        await settle(tester);
        if (text == null) {
          expect(find.byType(SnackBar), findsNothing);
          expect(find.textContaining('Laptop no'), findsNothing);
          expect(find.textContaining('could not'), findsNothing);
        } else {
          expect(find.text(text), findsOneWidget);
        }
        expect(find.textContaining('Saved plan'), findsNothing);
        await tester.pumpAndSettle(const Duration(seconds: 5));
      });
    }

    testWidgets('shows how far a file is, and stops it', (tester) async {
      await pump(tester, [
        _home(files: [_file('a', 'plan.pdf', from: _laptop)]),
      ], at: '/room/home');
      const moving = RoomTransfer(
        fileId: 'a',
        name: 'plan.pdf',
        alias: 'Laptop',
        sending: false,
        done: 0,
        total: 2048,
      );
      activity.note('t', moving, 1024);
      await settle(tester);
      expect(find.text('1.0 KB of 2.0 KB'), findsOneWidget);
      // A second fetch of the same file would only be in the way.
      final row = find.descendant(
        of: find.byType(RoomFileRow),
        matching: find.byType(InkWell),
      );
      expect(tester.widget<InkWell>(row.first).onTap, isNull);
      await tester.tap(find.byTooltip('Stop'));
      verify(() => transfers.stop('a')).called(1);
    });

    testWidgets('takes our own file out again', (tester) async {
      when(() => rooms.unshare(any(), any())).thenAnswer((_) async {});
      await pump(tester, [
        _home(files: [_file('a', 'plan.pdf')]),
      ], at: '/room/home');
      await tester.tap(
        find.descendant(
          of: find.byType(RoomFileRow),
          matching: find.byType(AppIconButton),
        ),
      );
      await settle(tester);
      await tapText(tester, 'Remove from room');
      verify(() => rooms.unshare('home', 'a')).called(1);
    });

    testWidgets('lets in a device that shows the same number', (tester) async {
      await pump(tester, [_home()], at: '/room/home');
      await tester.tap(find.byTooltip('Add devices'));
      await settle(tester);
      verify(() => pairing.open('home')).called(1);
      expect(find.text('KMPR'), findsOneWidget);
      expect(find.text('Waiting for a device…'), findsOneWidget);
      var allowed = 0;
      final request = _Request();
      when(() => request.alias).thenReturn('Pixel');
      when(() => request.deviceType).thenReturn('android');
      when(() => request.number).thenReturn('482913');
      when(() => request.allow).thenReturn(() async => allowed++);
      when(() => request.deny).thenReturn(() {});
      requests.value = [request];
      await settle(tester);
      expect(find.text('Pixel'), findsOneWidget);
      expect(find.textContaining('482'), findsOneWidget);
      await tapText(tester, 'Allow');
      expect(allowed, 1);
      // It is in: say so, and wait for the next one.
      requests.value = const [];
      changes.add([
        _home(
          members: const [
            _laptop,
            _tablet,
            SavedRoomDevice(
              fingerprint: 'pix',
              alias: 'Pixel',
              deviceType: 'android',
              present: true,
            ),
          ],
        ),
      ]);
      await settle(tester);
      expect(find.text('Pixel joined'), findsOneWidget);
      expect(find.text('Laptop joined'), findsNothing);
      expect(find.text('Waiting for a device…'), findsOneWidget);
      // The code works only while the sheet is open.
      verifyNever(pairing.close);
      await tester.tapAt(const Offset(195, 40));
      await settle(tester);
      verify(pairing.close).called(1);
    });

    testWidgets('the word under the plus opens the sheet too', (tester) async {
      await pump(tester, [_home()], at: '/room/home');
      await tapText(tester, 'Add');
      expect(find.text('KMPR'), findsOneWidget);
    });

    testWidgets('a hidden device can be found only while adding devices', (
      tester,
    ) async {
      when(() => discovery.advertising).thenReturn(false);
      when(() => discovery.setAdvertising(any())).thenAnswer((_) async {});
      await pump(tester, [_home()], at: '/room/home');
      await tester.tap(find.byTooltip('Add devices'));
      await settle(tester);
      verify(() => discovery.setAdvertising(true)).called(1);
      await tester.tapAt(const Offset(195, 40));
      await settle(tester);
      verify(() => discovery.setAdvertising(false)).called(1);
    });

    testWidgets('is deleted only after asking', (tester) async {
      when(() => rooms.delete(any())).thenAnswer((_) async => changes.add([]));
      await pump(tester, [_home()], at: '/room/home');
      final menu = find.byTooltip('More');
      await tester.tap(menu);
      await settle(tester);
      await tapText(tester, 'Delete room');
      verifyNever(() => rooms.delete(any()));
      expect(find.text('Delete “Home”?'), findsOneWidget);
      await tapText(tester, 'Cancel');
      verifyNever(() => rooms.delete(any()));
      expect(find.byType(SavedRoomPage), findsOneWidget);
      await tester.tap(menu);
      await settle(tester);
      await tapText(tester, 'Delete room');
      await tester.tap(find.text('Delete room').last);
      await settle(tester);
      verify(() => rooms.delete('home')).called(1);
      expect(find.byType(SavedRoomPage), findsNothing);
      expect(find.textContaining('end time'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('closes and says why when its time is over', (tester) async {
      await pump(tester, [
        _home(expiresAt: DateTime.now().add(const Duration(hours: 1))),
      ], at: '/room/home');
      expect(find.textContaining('Deletes itself'), findsOneWidget);
      // Whatever is open above the room goes too.
      await tester.tap(find.byTooltip('Add devices'));
      await settle(tester);
      changes.add([]);
      await settle(tester);
      expect(find.byType(SavedRoomPage), findsNothing);
      expect(find.text('KMPR'), findsNothing);
      expect(
        find.text('The room reached its end time and was deleted.'),
        findsOneWidget,
      );
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });
  });

  test('every language has every text of the rooms', () {
    Set<String> keys(String lang) {
      final all =
          jsonDecode(File('assets/translations/$lang').readAsStringSync())
              as Map<String, dynamic>;
      return (all['room'] as Map<String, dynamic>).keys.toSet();
    }

    final used = {
      for (final f in Directory(
        'lib/features/room',
      ).listSync(recursive: true).whereType<File>())
        for (final m in RegExp(
          r"'room\.([a-z0-9_]+)'",
        ).allMatches(f.readAsStringSync()))
          m[1]!,
    };
    expect(used, isNotEmpty);
    for (final f in Directory('assets/translations').listSync()) {
      final name = f.uri.pathSegments.last;
      expect(used.difference(keys(name)), isEmpty, reason: name);
    }
  });
}
