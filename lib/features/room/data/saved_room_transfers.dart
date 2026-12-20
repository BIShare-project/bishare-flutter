import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart' as dio;
import 'package:flutter/foundation.dart';
import 'package:shelf/shelf.dart';

import '../../../core/constants/protocol.dart';
import '../../../core/crypto/sealed_frames.dart';
import '../../../core/identity/device_identity.dart';
import '../../../core/io/move_file.dart';
import '../../../core/io/preserve_mtime.dart';
import '../../../core/protocol/file_metadata.dart';
import '../../../core/rust/rust_facade.dart';
import '../../../core/server/receive_naming.dart';
import '../../../core/server/transfer_types.dart';
import '../../../core/storage/app_database.dart';
import 'room_e2e.dart';
import 'saved_room_crypto.dart';

/// Why a file of a saved room did not arrive.
enum SavedRoomFileProblem {
  /// Its device does not answer, or stopped answering. What arrived is kept
  /// and the next try continues from there.
  away,

  /// Its device no longer has it.
  gone,

  /// The user stopped it.
  stopped,

  /// It could not be written here (no space, no access).
  storage,
}

class SavedRoomFileException implements Exception {
  const SavedRoomFileException(this.reason);
  final SavedRoomFileProblem reason;

  @override
  String toString() => 'SavedRoomFileException: ${reason.name}';
}

/// A file of a saved room on its way, in either direction.
@immutable
class RoomTransfer {
  const RoomTransfer({
    required this.fileId,
    required this.name,
    required this.alias,
    required this.sending,
    required this.done,
    required this.total,
  });

  final String fileId;
  final String name;

  /// The other device.
  final String alias;
  final bool sending;
  final int done;
  final int total;
}

/// Moving the files of saved rooms: straight from the device that shares one,
/// encrypted under a key of its own for every request, and continued where a
/// cut connection left off.
class SavedRoomTransfers {
  SavedRoomTransfers({
    required DeviceIdentity identity,
    required SavedRoomKeys? Function(String tag) keysOf,
    required SavedRoomFile? Function(String tag, String id) fileOf,
    required Future<String?> Function(SavedRoomFile file) pathOf,
    required ({String host, int port, String alias})? Function(
      String tag,
      String fingerprint,
    )
    addressOf,
    required Directory Function() saveDirectory,
    required Future<void> Function(ReceivedFile file) onReceived,
    required bool Function() addSender,
    required int Function() nextNumber,
    Duration retryAfter = const Duration(seconds: 1),
    DateTime Function() now = DateTime.now,
  }) : _identity = identity,
       _keysOf = keysOf,
       _fileOf = fileOf,
       _pathOf = pathOf,
       _addressOf = addressOf,
       _saveDirectory = saveDirectory,
       _onReceived = onReceived,
       _addSender = addSender,
       _nextNumber = nextNumber,
       _retryAfter = retryAfter,
       _now = now;

  final DeviceIdentity _identity;
  final SavedRoomKeys? Function(String tag) _keysOf;
  final SavedRoomFile? Function(String tag, String id) _fileOf;
  final Future<String?> Function(SavedRoomFile file) _pathOf;
  final ({String host, int port, String alias})? Function(
    String tag,
    String fingerprint,
  )
  _addressOf;
  final Directory Function() _saveDirectory;
  final Future<void> Function(ReceivedFile file) _onReceived;
  final bool Function() _addSender;
  final int Function() _nextNumber;
  final Duration _retryAfter;
  final DateTime Function() _now;

  /// Tries in a row that brought nothing before a download gives up.
  static const _maxIdleTries = 5;

  final dio.Dio _dio = dio.Dio(
    dio.BaseOptions(
      connectTimeout: const Duration(seconds: 4),
      // Between two pieces, not for the whole file.
      receiveTimeout: const Duration(seconds: 20),
      responseType: dio.ResponseType.stream,
      validateStatus: (_) => true,
    ),
  );

  /// Everything on its way right now.
  final ValueNotifier<List<RoomTransfer>> active = ValueNotifier(const []);
  final Map<Object, RoomTransfer> _live = {};
  final Map<String, _Download> _downloads = {};
  DateTime _shownAt = DateTime(0);

  void dispose() {
    for (final d in _downloads.values) {
      d.token.cancel();
    }
    _dio.close(force: true);
  }

  // ---- Sending ----

  /// Answers [BIShareApi.savedRoomFile]; [asked] came from a member.
  Future<Response> serve(String tag, Map<String, dynamic> asked) async {
    final id = asked['id'];
    final shared = id is String ? _fileOf(tag, id) : null;
    final path = shared?.path == null ? null : await _pathOf(shared!);
    final keys = _keysOf(tag);
    if (shared == null || path == null || keys == null) return Response(410);
    final file = File(path);
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file) return Response(410);
    try {
      await (await file.open()).close();
    } on FileSystemException {
      return Response(410); // no longer allowed to read it
    }

    final size = stat.size;
    final mtime = mtimeOf(file) ?? 0;
    // Continue only the very file the other side has the start of.
    final offset = asked['offset'];
    final start =
        offset is int &&
            offset > 0 &&
            offset <= size &&
            asked['size'] == size &&
            asked['mtime'] == mtime
        ? offset
        : 0;
    final head = utf8.encode(
      jsonEncode({'size': size, 'mtime': mtime, 'offset': start}),
    );
    final salt = RoomE2E.random(16);
    final key = await keys.fileKey('${asked['rid']}', salt);
    final alias = _addressOf(tag, '${asked['from']}')?.alias ?? '';
    return Response.ok(
      _counted(
        SealedFrames.seal(
          key: key,
          head: head,
          file: file,
          start: start,
          end: size,
        ),
        RoomTransfer(
          fileId: shared.id,
          name: shared.name,
          alias: alias,
          sending: true,
          done: start,
          total: size,
        ),
      ),
      headers: {
        'content-type': 'application/octet-stream',
        'content-length': '${SealedFrames.lengthOf(head.length, size - start)}',
        BIShareApi.savedRoomSaltHeader: RoomE2E.b64u(salt),
      },
    );
  }

  Stream<List<int>> _counted(
    Stream<List<int>> frames,
    RoomTransfer transfer,
  ) async* {
    final ticket = Object();
    var done = transfer.done;
    try {
      _note(ticket, transfer, done);
      await for (final frame in frames) {
        yield frame;
        done = min(done + frame.length, transfer.total);
        _note(ticket, transfer, done);
      }
    } finally {
      _finish(ticket);
    }
  }

  // ---- Fetching ----

  /// Fetches file [id] of room [tag] from the device that shares it, into
  /// the folder of its type and the Inbox; or, for a look at it, into the
  /// temporary folder [into]. Throws [SavedRoomFileException].
  Future<File> download(String tag, String id, {Directory? into}) {
    final running = _downloads[id];
    if (running != null && running.into?.path == into?.path) {
      return running.result;
    }
    final download = _Download(into);
    _downloads[id] = download;
    return download.result = _run(tag, id, download).whenComplete(() {
      if (identical(_downloads[id], download)) _downloads.remove(id);
      _finish(download);
    });
  }

  /// Stops fetching [id] and drops what arrived of it.
  void stop(String id) => _downloads[id]?.token.cancel();

  /// The files [ids] are no longer in their room: whatever arrives or arrived
  /// of them goes.
  void drop(Iterable<String> ids) {
    for (final id in ids) {
      stop(id);
      if (!_downloads.containsKey(id)) {
        _Part.find(_saveDirectory(), id)?.delete();
      }
    }
  }

  /// Deletes the starts of files nobody came back for in a week.
  void sweep() {
    final old = _now().subtract(const Duration(days: 7));
    for (final part in _Part.all(_saveDirectory())) {
      if (part.file.lastModifiedSync().isBefore(old)) part.delete();
    }
  }

  Future<File> _run(String tag, String id, _Download download) async {
    final shared = _fileOf(tag, id);
    if (shared == null) {
      throw const SavedRoomFileException(SavedRoomFileProblem.gone);
    }
    final dir = download.into ?? _saveDirectory();
    try {
      await dir.create(recursive: true);
      for (var idle = 0; ;) {
        final had = _Part.find(dir, id)?.length ?? 0;
        final part = await _fetch(tag, shared, dir, download);
        if (part != null && part.length == part.size) {
          return await _keep(shared, part, download, tag);
        }
        if (download.token.isCancelled) {
          throw const SavedRoomFileException(SavedRoomFileProblem.stopped);
        }
        final has = _Part.find(dir, id)?.length ?? 0;
        idle = has > had ? 0 : idle + 1;
        if (idle >= _maxIdleTries) {
          throw const SavedRoomFileException(SavedRoomFileProblem.away);
        }
        await Future<void>.delayed(_retryAfter * (idle + 1));
      }
    } on FileSystemException catch (e) {
      debugPrint('[SavedRoom] cannot write: $e');
      throw const SavedRoomFileException(SavedRoomFileProblem.storage);
    } on SavedRoomFileException catch (e) {
      // Only a device that may come back is worth keeping the start for.
      if (e.reason != SavedRoomFileProblem.away) _Part.find(dir, id)?.delete();
      rethrow;
    }
  }

  /// One request: takes in what the other device sends from where we are.
  /// Null when it brought no more than the connection allowed.
  Future<_Part?> _fetch(
    String tag,
    SavedRoomFile shared,
    Directory dir,
    _Download download,
  ) async {
    final keys = _keysOf(tag);
    final address = _addressOf(tag, shared.owner);
    if (keys == null || address == null) return null;
    final old = _Part.find(dir, shared.id);
    final rid = RoomE2E.b64u(RoomE2E.random(16));
    RandomAccessFile? out;
    try {
      final sealed = await keys.sealRequest({
        'v': 1,
        'rid': rid,
        'n': _nextNumber(),
        'from': _identity.fingerprint,
        'to': shared.owner,
        'id': shared.id,
        'offset': old?.length ?? 0,
        'size': old?.size,
        'mtime': old?.mtime,
      });
      final res = await _dio.post<dio.ResponseBody>(
        'http://${address.host}:${address.port}${BIShareApi.savedRoomFile}',
        data: Stream.value(sealed),
        cancelToken: download.token,
        options: dio.Options(
          headers: {
            BIShareApi.savedRoomHeader: tag,
            dio.Headers.contentLengthHeader: sealed.length,
          },
          contentType: 'application/octet-stream',
        ),
      );
      final body = res.data;
      final salt = res.headers.value(BIShareApi.savedRoomSaltHeader);
      if (res.statusCode == 410) {
        throw const SavedRoomFileException(SavedRoomFileProblem.gone);
      }
      if (res.statusCode != BIShareStatus.ok || body == null || salt == null) {
        await body?.stream.listen(null).cancel();
        return null;
      }
      final key = await keys.fileKey(rid, RoomE2E.fromB64u(salt));
      _Part? part;
      var done = 0;
      await for (final plain in SealedFrames.open(body.stream, key)) {
        if (part == null) {
          final head = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
          done = head['offset'] as int;
          part = _Part(
            dir,
            shared.id,
            head['size'] as int,
            head['mtime'] as int,
          );
          if (done == 0 || done != old?.length) {
            old?.delete();
            done = 0;
          }
          out = await part.file.open(
            mode: done == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend,
          );
          _note(download, _progressOf(shared, address.alias, part.size), done);
          continue;
        }
        await out!.writeFrom(plain);
        done += plain.length;
        _note(download, _progressOf(shared, address.alias, part.size), done);
      }
      return part;
    } on dio.DioException {
      return null; // cut off, or nobody there
    } on FormatException catch (e) {
      // Nothing that failed to open was written.
      debugPrint('[SavedRoom] a file answer was refused: ${e.message}');
      return null;
    } on HttpException {
      return null;
    } on SocketException {
      return null;
    } finally {
      await out?.close();
    }
  }

  RoomTransfer _progressOf(SavedRoomFile f, String alias, int total) =>
      RoomTransfer(
        fileId: f.id,
        name: f.name,
        alias: alias,
        sending: false,
        done: 0,
        total: total,
      );

  Future<File> _keep(
    SavedRoomFile shared,
    _Part part,
    _Download download,
    String tag,
  ) async {
    final alias = _addressOf(tag, shared.owner)?.alias ?? '';
    final into = download.into;
    final String target;
    if (into == null) {
      target = ReceiveNaming.targetFile(
        _saveDirectory(),
        FileMetadata(
          id: shared.id,
          fileName: shared.name,
          size: part.size,
          fileType: shared.type,
        ),
        alias,
        addSender: _addSender(),
      ).path;
    } else {
      // Its own name, in a folder of its own.
      final sep = Platform.pathSeparator;
      final dir = Directory('${into.path}${sep}room-${shared.id}');
      await dir.create(recursive: true);
      target = '${dir.path}$sep${Rust.sanitizeFilename(shared.name)}';
    }
    final file = await moveFile(part.file, target);
    await applyReceivedMtime(file, part.mtime);
    if (into == null) {
      try {
        await _onReceived(
          ReceivedFile(
            fileName: file.uri.pathSegments.last,
            savedPath: file.path,
            size: part.size,
            senderAlias: alias,
            senderFingerprint: shared.owner,
            receivedAt: DateTime.now(),
            verified: true,
            encrypted: true,
            fileType: shared.type,
          ),
        );
      } on Object catch (e) {
        debugPrint('[SavedRoom] saved, but not listed: $e');
      }
    }
    return file;
  }

  // ---- Progress ----

  void _note(Object ticket, RoomTransfer t, int done) {
    final first = !_live.containsKey(ticket);
    _live[ticket] = RoomTransfer(
      fileId: t.fileId,
      name: t.name,
      alias: t.alias,
      sending: t.sending,
      done: done,
      total: t.total,
    );
    final now = DateTime.now();
    if (!first && now.difference(_shownAt).inMilliseconds < 100) return;
    _shownAt = now;
    active.value = List.unmodifiable(_live.values);
  }

  void _finish(Object ticket) {
    if (_live.remove(ticket) == null) return;
    active.value = List.unmodifiable(_live.values);
  }
}

class _Download {
  _Download(this.into);
  final Directory? into;
  final dio.CancelToken token = dio.CancelToken();
  late Future<File> result;
}

/// The start of a file that is still arriving. Its name says which version of
/// which file it is, so it can be continued after a restart.
class _Part {
  _Part(Directory dir, this.id, this.size, this.mtime)
    : file = File(
        '${dir.path}${Platform.pathSeparator}.room-$id-$size-$mtime.part',
      );
  _Part._(this.file, this.id, this.size, this.mtime);

  final File file;
  final String id;
  final int size;
  final int mtime;

  int get length => file.existsSync() ? file.lengthSync() : 0;

  void delete() {
    try {
      file.deleteSync();
    } on FileSystemException {
      // Already gone.
    }
  }

  static _Part? find(Directory dir, String id) =>
      all(dir).where((p) => p.id == id).firstOrNull;

  static final _name = RegExp(r'^\.room-([A-Za-z0-9_-]+)-(\d+)-(\d+)\.part$');

  static List<_Part> all(Directory dir) {
    try {
      return [
        for (final e in dir.listSync().whereType<File>())
          if (_name.firstMatch(e.uri.pathSegments.last) case final m?)
            _Part._(e, m[1]!, int.parse(m[2]!), int.parse(m[3]!)),
      ];
    } on FileSystemException {
      return const []; // no such folder yet
    }
  }
}
