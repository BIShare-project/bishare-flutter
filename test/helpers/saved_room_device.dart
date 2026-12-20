import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bishare/core/identity/device_identity.dart';
import 'package:bishare/core/io/file_access.dart';
import 'package:bishare/core/server/transfer_types.dart';
import 'package:bishare/core/storage/app_database.dart';
import 'package:bishare/features/discovery/domain/discovered_device.dart';
import 'package:bishare/features/room/data/room_activity.dart';
import 'package:bishare/features/room/data/saved_room_keys.dart';
import 'package:bishare/features/room/data/saved_room_service.dart';
import 'package:bishare/features/room/domain/saved_room.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

class FakeIdentity implements DeviceIdentity {
  FakeIdentity(this.fingerprint) : alias = fingerprint;
  @override
  final String fingerprint;
  @override
  String alias;
  @override
  String get deviceType => 'mobile';
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class MemoryKeys implements SavedRoomKeyStore {
  final keys = <String, Uint8List>{};
  @override
  Future<Uint8List?> read(String tag) async => keys[tag];
  @override
  Future<void> write(String tag, Uint8List key) async => keys[tag] = key;
  @override
  Future<void> delete(String tag) async => keys.remove(tag);
}

/// A system where the path of a file is enough.
class _PlainAccess extends FileAccess {
  const _PlainAccess();
  @override
  Future<String?> remember(String path) async => null;
}

/// Bookmarks that only say where the file is now.
class _SandboxAccess extends FileAccess {
  const _SandboxAccess(this.device);
  final RoomDevice device;

  @override
  Future<String?> remember(String path) async => 'bookmark of $path';

  @override
  Future<String?> reopen(String bookmark) async {
    device.reopened.add(bookmark);
    // The user moved it meanwhile; a bookmark follows.
    return '${bookmark.substring('bookmark of '.length)}.moved';
  }
}

/// A whole device on loopback: its own database, keys, server and view of the
/// network. Discovery is played by hand with [sees] and [losesSightOf].
class RoomDevice {
  RoomDevice(this.name, this._clock);

  final String name;
  final DateTime Function() _clock;
  final keys = MemoryKeys();
  late final identity = FakeIdentity(name);
  final _devices = StreamController<List<DiscoveredDevice>>.broadcast();
  final _inSight = <String, DiscoveredDevice>{};
  late final Directory dir;
  late final AppDatabase db;
  late SavedRoomService rooms;
  HttpServer? _http;
  int port = 0;

  /// Files this device received, as its Inbox would list them.
  final received = <ReceivedFile>[];

  final activity = RoomActivity();

  /// Cuts the next file this device sends after so many bytes, once.
  int? cutAfter;

  /// Sends only so many bytes of the next file, then nothing more until the
  /// device goes to [sleep].
  int? holdAfter;
  Completer<void> _asleep = Completer();

  /// Changes the bytes this device sends.
  List<int> Function(List<int> bytes)? tamper;

  /// Bytes of file answers sent so far, one entry per request.
  final served = <int>[];

  Directory get saved => Directory('${dir.path}/saved');
  List<String> get savedNames => [
    if (saved.existsSync())
      for (final f in saved.listSync(recursive: true).whereType<File>())
        f.uri.pathSegments.last,
  ];

  /// How much is kept of files that have not arrived whole yet.
  List<int> get partSizes => [
    if (saved.existsSync())
      for (final f in saved.listSync().whereType<File>())
        if (f.path.endsWith('.part')) f.lengthSync(),
  ];

  Directory get temp => Directory('${dir.path}/tmp');

  /// Where the app keeps its copies for rooms. On iOS the path changes with
  /// every update of the app.
  late var copies = Directory('${dir.path}/rooms');

  /// Plays the macOS sandbox: what was chosen can be read until the app
  /// closes, afterwards only through a bookmark.
  bool sandboxed = false;
  final reopened = <String>[];

  static Future<RoomDevice> start(
    String name,
    DateTime Function() clock,
  ) async {
    // Each device has a database of its own, in memory.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final d = RoomDevice(name, clock)
      ..dir = await Directory.systemTemp.createTemp('room-$name-')
      ..db = AppDatabase(NativeDatabase.memory());
    await d.temp.create();
    await d.wake();
    return d;
  }

  /// Starts the app: the server is up and the kept rooms are read again.
  Future<void> wake() async {
    await answerBeforeStart();
    await rooms.start();
  }

  /// The moment when the server answers and the rooms are not read yet.
  Future<void> answerBeforeStart() async {
    final http = await HttpServer.bind('127.0.0.1', port);
    port = http.port;
    _asleep = Completer();
    _http = http;
    rooms = SavedRoomService(
      identity: identity,
      dao: db.savedRoomDao,
      keys: keys,
      devices: _devices.stream,
      copies: copies,
      isTemporary: (path) => path.startsWith(temp.path),
      saveDirectory: () => saved,
      onReceived: (f) async => received.add(f),
      activity: activity,
      access: sandboxed ? _SandboxAccess(this) : const _PlainAccess(),
      port: port,
      retryAfter: const Duration(milliseconds: 20),
      every: const Duration(seconds: 30), // tests call tick() themselves
      now: _clock,
    );
    shelf_io.serveRequests(http, (request) async {
      final res = await rooms.handle(request);
      return request.url.path.endsWith('/file') && res.statusCode == 200
          ? res.change(body: _sent(res.read()))
          : res;
    });
  }

  Stream<List<int>> _sent(Stream<List<int>> body) async* {
    final at = served.length;
    served.add(0);
    final cut = cutAfter;
    final hold = holdAfter;
    cutAfter = holdAfter = null;
    await for (final part in body) {
      if (cut != null && served[at] + part.length > cut) {
        throw const SocketException('cut on purpose');
      }
      if (hold != null && served[at] + part.length > hold) {
        await _asleep.future;
        return;
      }
      served[at] += part.length;
      yield tamper?.call(part) ?? part;
    }
  }

  /// The app is gone: nothing answers at its address.
  Future<void> sleep() async {
    await rooms.stop();
    await _http?.close(force: true);
    _http = null;
    if (!_asleep.isCompleted) _asleep.complete();
  }

  Future<void> dispose() async {
    await sleep();
    await _devices.close();
    await db.close();
    await dir.delete(recursive: true);
  }

  /// How discovery lists this device.
  DiscoveredDevice at(int port) => DiscoveredDevice(
    fingerprint: name,
    alias: name,
    host: '127.0.0.1',
    port: port,
    lastSeen: _clock(),
    firstSeen: _clock(),
  );

  void sees(RoomDevice other, {int? port}) {
    _inSight[other.name] = other.at(port ?? other.port);
    _devices.add(_inSight.values.toList());
  }

  void losesSightOf(RoomDevice other) {
    _inSight.remove(other.name);
    _devices.add(_inSight.values.toList());
  }

  SavedRoomView get room => rooms.rooms.single;
  List<String> get present => [
    for (final m in room.members)
      if (m.present) m.fingerprint,
  ];
  List<String> get fileNames => [for (final f in room.files) f.file.fileName];

  File makeFile(String name, {bool temporary = false, String text = 'hello'}) {
    final f = File('${temporary ? temp.path : dir.path}/$name');
    f.writeAsStringSync(text);
    return f;
  }
}

/// Waits until [what] holds, or fails after a few seconds.
Future<void> eventually(bool Function() what, {String? reason}) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!what()) {
    if (DateTime.now().isAfter(end)) {
      throw StateError('never happened: ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
