import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mime/mime.dart';

import '../../../core/io/file_thumbnail.dart';
import '../../../core/io/scratch_dir.dart';
import '../../../core/review/review_prompter.dart';
import '../../discovery/data/discovery_service.dart';
import '../data/saved_room_pairing.dart';
import '../data/saved_room_service.dart';
import '../domain/saved_room.dart';

/// The rooms the user keeps, live. The rooms themselves run in
/// [SavedRoomService] from the start of the app, whatever screen is open.
class SavedRoomsCubit extends Cubit<List<SavedRoomView>> {
  SavedRoomsCubit(this._rooms, this._discovery) : super(_rooms.rooms) {
    _sub = _rooms.changes.listen(emit);
  }

  final SavedRoomService _rooms;
  final DiscoveryService _discovery;
  late final StreamSubscription<List<SavedRoomView>> _sub;

  SavedRoomView? byTag(String tag) =>
      state.where((r) => r.tag == tag).firstOrNull;

  /// Makes a room and returns its tag.
  Future<String> create(String name, {DateTime? expiresAt}) async =>
      (await _rooms.create(name.trim(), expiresAt: expiresAt)).tag;

  Future<void> rename(String tag, String name) =>
      _rooms.rename(tag, name.trim());

  Future<void> setExpiry(String tag, DateTime? at) => _rooms.setExpiry(tag, at);

  Future<void> delete(String tag) => _rooms.delete(tag);

  // ---- Files ----

  Future<void> addFile(String tag, String path) async {
    final mime = lookupMimeType(path) ?? 'application/octet-stream';
    await _rooms.share(
      tag,
      path,
      mime: mime,
      thumbnail: await generateThumbnail(path, mime),
    );
  }

  Future<void> removeFile(String tag, String id) => _rooms.unshare(tag, id);

  /// Fetches a file into the folder of its type and the Inbox. Throws
  /// `SavedRoomFileException`.
  Future<File> download(String tag, SavedRoomItem item) async {
    final file = await _rooms.transfers.download(tag, item.file.id);
    noteTransferSuccess();
    return file;
  }

  /// The file to look at: our own where it is, another's in a temporary
  /// place. Null when our own can no longer be read.
  Future<File?> open(String tag, SavedRoomItem item) async {
    if (item.mine) {
      final path = await _rooms.ownPath(tag, item.file.id);
      return path == null || !File(path).existsSync() ? null : File(path);
    }
    return _rooms.transfers.download(
      tag,
      item.file.id,
      into: await appTempDir(),
    );
  }

  void stop(String id) => _rooms.transfers.stop(id);

  // ---- Adding devices ----

  ValueListenable<List<JoinRequest>> get requests => _rooms.pairing.requests;

  bool _wasHidden = false;

  /// Lets devices ask to join [tag] with the code this returns. A device set
  /// to Hidden can be found until [closeForJoining]: the other one has to
  /// reach it.
  String openForJoining(String tag) {
    _wasHidden = !_discovery.advertising;
    if (_wasHidden) unawaited(_discovery.setAdvertising(true));
    return _rooms.pairing.open(tag);
  }

  void closeForJoining() {
    _rooms.pairing.close();
    if (_wasHidden) unawaited(_discovery.setAdvertising(false));
    _wasHidden = false;
  }

  @override
  Future<void> close() async {
    await _sub.cancel();
    return super.close();
  }
}
