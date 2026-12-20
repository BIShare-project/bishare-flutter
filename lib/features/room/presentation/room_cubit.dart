import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../remote/data/cloud_transfer_service.dart' show CloudDownloadException;
import '../data/local_room_service.dart';
import '../data/room_activity.dart';
import '../data/room_e2e.dart' show RoomE2E;
import '../data/room_service.dart';
import '../../../core/io/file_thumbnail.dart';
import '../data/saved_room_pairing.dart';
import '../data/saved_room_service.dart';
import '../data/webrtc_room_service.dart';
import '../domain/room_models.dart';
import '../../../core/review/review_prompter.dart';

enum RoomStatus {
  lobby,
  connecting,

  /// Waiting to be let into a saved room; see [RoomState.asking].
  asking,
  inRoom,
  error,
}

/// Immutable room screen state.
class RoomState {
  const RoomState({
    this.status = RoomStatus.lobby,
    this.session,
    this.members = const [],
    this.files = const [],
    this.uploadingLabel,
    this.connectingLabel = 'Connecting…',
    this.error = '',
    this.webRoomHint = false,
    this.webRoomCode,
    this.security = RoomSecurity.unknown,
    this.reconnecting = false,
    this.asking,
    this.joined,
  });

  final RoomStatus status;
  final RoomSession? session;
  final List<RoomMember> members;
  final List<RoomFile> files;

  /// Non-null while someone is uploading (e.g. "Alex · photo.jpg").
  final String? uploadingLabel;

  /// What we're doing during [RoomStatus.connecting] (e.g. "Looking for a
  /// local room…", "Joining room…").
  final String connectingLabel;
  final String error;

  /// One-shot: the code turned out to be a browser-hosted (WebRTC) room, which
  /// the app can't join without a TURN relay — the UI shows an explainer sheet
  /// and then dismisses it (resetting this flag).
  final bool webRoomHint;

  /// The code of the detected browser room — used to build the "open in browser
  /// and join" deep link.
  final String? webRoomCode;

  /// Whether this Cloud room's files are end-to-end encrypted, and whether
  /// the key has reached this device yet.
  final RoomSecurity security;

  /// The room can't be reached right now; the service keeps trying.
  final bool reconnecting;

  /// Our request to join a saved room, while [RoomStatus.asking].
  final PendingJoin? asking;

  /// One-shot: the tag of the saved room just joined, for the UI to open.
  final String? joined;

  bool get isHost => session?.isHost ?? false;

  RoomState copyWith({
    RoomStatus? status,
    RoomSession? session,
    List<RoomMember>? members,
    List<RoomFile>? files,
    String? uploadingLabel,
    bool clearUploading = false,
    String? connectingLabel,
    String? error,
    bool webRoomHint = false,
    String? webRoomCode,
    RoomSecurity? security,
    bool? reconnecting,
  }) => RoomState(
    status: status ?? this.status,
    session: session ?? this.session,
    members: members ?? this.members,
    files: files ?? this.files,
    uploadingLabel: clearUploading ? null : (uploadingLabel ?? this.uploadingLabel),
    connectingLabel: connectingLabel ?? this.connectingLabel,
    error: error ?? this.error,
    webRoomHint: webRoomHint,
    webRoomCode: webRoomCode ?? this.webRoomCode,
    security: security ?? this.security,
    reconnecting: reconnecting ?? this.reconnecting,
  );
}

/// Drives the Rooms screen: create/join a remote room, keep members + shared
/// files live over the WebSocket, add + download files.
class RoomCubit extends Cubit<RoomState> {
  RoomCubit(
    this._remote,
    this._local,
    this._webrtc,
    this._saved,
    this._activity,
  ) : super(const RoomState()) {
    _remoteSub = _remote.events.listen(_onEvent);
    _localSub = _local.events.listen(_onEvent);
    _webrtcSub = _webrtc.events.listen(_onEvent);
  }

  final RoomService _remote;
  final LocalRoomService _local;
  final WebrtcRoomService _webrtc;
  final SavedRoomService _saved;
  final RoomActivity _activity;
  late final StreamSubscription<RoomEvent> _remoteSub;
  late final StreamSubscription<RoomEvent> _localSub;
  late final StreamSubscription<RoomEvent> _webrtcSub;

  /// Which transport backs the current room: Bonjour (local), WebRTC P2P
  /// (a browser-hosted local room), or the relay (remote). Mutually exclusive.
  bool _isLocal = false;
  bool _isWebrtc = false;

  /// A local room WE host runs DUAL transport: Bonjour (app peers on the LAN)
  /// AND WebRTC signaling (so web peers, which can't do Bonjour, can join too).
  /// Shares fan out to both; downloads route by which side holds the file.
  bool _localDual = false;

  /// Create a room. [local] = same-Wi-Fi Bonjour room (no internet); otherwise
  /// a relay room reachable from any network.
  Future<void> createRoom({bool local = false}) async {
    emit(state.copyWith(
      status: RoomStatus.connecting,
      connectingLabel: local
          ? 'room.connecting_create_local'.tr()
          : 'room.connecting_create_remote'.tr(),
    ));
    // Yield one turn so the connecting spinner actually paints before we touch
    // Bonjour / the relay — otherwise the synchronous run-up plus first-use
    // native hitch can make the lobby look frozen until the room appears.
    await Future<void>.delayed(Duration.zero);
    try {
      _isLocal = local;
      _isWebrtc = false;
      _localDual = false;
      final session =
          local ? await _local.createLocal() : await _remote.createRemote();
      if (local) {
        // Advertise the same code over WebRTC signaling so web peers (which
        // can't do Bonjour) can join this local room too. Dual transport.
        _webrtc.hostLocal(session.code);
        _localDual = true;
      }
      emit(
        RoomState(
          status: RoomStatus.inRoom,
          session: session,
          members: const [],
          files: const [],
          security: local ? RoomSecurity.unknown : _remote.security,
        ),
      );
    } on Object {
      emit(
        state.copyWith(
          status: RoomStatus.error,
          error: 'room.error_create'.tr(),
        ),
      );
    }
  }

  /// Join by code. Local Bonjour rooms take priority (same-Wi-Fi, private),
  /// but we race local discovery against the relay join instead of waiting out
  /// the full local timeout first: a room code lives in exactly one realm (a
  /// host makes EITHER a local OR a remote room), so the realm that doesn't
  /// have the code always fails cleanly and the other wins. This keeps
  /// local-first behaviour while a remote-only code no longer sits on the
  /// "looking for a local room" spinner for the whole discovery window.
  Future<void> joinRoom(String code) async {
    final trimmed = code.trim().toUpperCase();
    if (trimmed.length < 4) return;
    emit(state.copyWith(
      status: RoomStatus.connecting,
      connectingLabel: 'room.connecting_finding'.tr(),
    ));
    // Yield one turn so the spinner paints before discovery / the relay call.
    await Future<void>.delayed(Duration.zero);

    final done = Completer<void>();
    var localMissed = false;
    var webrtcMissed = false;
    var savedMissed = false;
    Object? remoteError;

    // Only surface an error once ALL realms (Bonjour, WebRTC P2P, saved rooms, relay)
    // have given up; prefer the remote error message (a genuine local-only room
    // fails remote with 404, and a genuine remote room is what the user most
    // likely meant).
    void failIfAllMissed() {
      if (done.isCompleted) return;
      if (localMissed && webrtcMissed && savedMissed && remoteError != null) {
        done.completeError(remoteError!);
      }
    }

    // Local-first: a resolved local room wins immediately.
    unawaited(
      _local
          .joinLocal(trimmed, timeout: const Duration(seconds: 4))
          .then((local) {
        if (done.isCompleted) return;
        if (local != null) {
          _isLocal = true;
          _isWebrtc = false;
          _localDual = false;
          final (session, members, files) = local;
          emit(
            RoomState(
              status: RoomStatus.inRoom,
              session: session,
              members: members,
              files: files,
            ),
          );
          done.complete();
        } else {
          localMissed = true;
          failIfAllMissed();
        }
      }).catchError((Object _) {
        // joinLocal is self-guarding and shouldn't throw; treat any escape as
        // "no local room" so the remote result can still win.
        if (done.isCompleted) return;
        localMissed = true;
        failIfAllMissed();
      }),
    );

    // Remote runs concurrently so a remote-only code resolves as fast as the
    // relay answers rather than after the local discovery timeout.
    unawaited(
      _remote.joinRemote(trimmed).then((remote) {
        if (done.isCompleted) return;
        _isLocal = false;
        _isWebrtc = false;
        _localDual = false;
        final (session, members, files) = remote;
        emit(
          RoomState(
            status: RoomStatus.inRoom,
            session: session,
            members: members,
            files: files,
            security: _remote.security,
          ),
        );
        done.complete();
      }).catchError((Object e) {
        if (done.isCompleted) return;
        remoteError = e;
        failIfAllMissed();
      }),
    );

    // WebRTC P2P: if the code is a browser-hosted local room (no Bonjour host on
    // the LAN, no relay room), signaling finds a peer and this wins. Runs
    // concurrently; drops its signaling if another realm resolves first.
    unawaited(
      _webrtc.joinWebrtc(trimmed, timeout: const Duration(seconds: 4)).then((r) {
        if (done.isCompleted) {
          if (r != null) unawaited(_webrtc.leave());
          return;
        }
        if (r != null) {
          // A browser-hosted (WebRTC) room — join it directly. Transfers ride
          // the same ICE the web uses (GET /api/v1/webrtc/ice): direct paths
          // when the network allows, Cloudflare TURN relay when it doesn't —
          // which is what made this reliable enough to re-enable (the old
          // explainer-sheet fallback predates TURN).
          _isLocal = false;
          _isWebrtc = true;
          _localDual = false;
          final (session, members, files) = r;
          emit(
            RoomState(
              status: RoomStatus.inRoom,
              session: session,
              members: members,
              files: files,
            ),
          );
          done.complete();
        } else {
          webrtcMissed = true;
          failIfAllMissed();
        }
      }).catchError((Object _) {
        if (done.isCompleted) return;
        webrtcMissed = true;
        failIfAllMissed();
      }),
    );

    // A device nearby that is adding devices to one of its saved rooms.
    unawaited(
      _saved.pairing
          .ask(trimmed, timeout: const Duration(seconds: 4))
          .then((join) {
            if (done.isCompleted) {
              join?.cancel();
              return;
            }
            if (join != null) {
              emit(RoomState(status: RoomStatus.asking, asking: join));
              unawaited(_waitForAnswer(join));
              done.complete();
            } else {
              savedMissed = true;
              failIfAllMissed();
            }
          })
          .catchError((Object _) {
            if (done.isCompleted) return;
            savedMissed = true;
            failIfAllMissed();
          }),
    );

    try {
      await done.future;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      emit(
        state.copyWith(
          status: RoomStatus.error,
          error: code == 404
              ? 'room.error_not_found'.tr()
              : code == 426
                  ? 'room.error_update_required'.tr()
                  : 'room.error_join'.tr(),
        ),
      );
    } on Object {
      emit(
        state.copyWith(
          status: RoomStatus.error,
          error: 'room.error_join'.tr(),
        ),
      );
    }
  }

  Future<void> _waitForAnswer(PendingJoin join) async {
    final room = await join.done;
    if (isClosed || !identical(state.asking, join)) return; // given up here
    emit(
      room != null
          ? RoomState(joined: room.tag)
          : RoomState(
              status: RoomStatus.error,
              error: 'room.saved_refused'.tr(namedArgs: {'device': join.alias}),
            ),
    );
  }

  /// Gives up waiting to be let into a saved room.
  void stopAsking() {
    final join = state.asking;
    emit(const RoomState());
    join?.cancel();
  }

  void _onEvent(RoomEvent event) {
    if (state.status != RoomStatus.inRoom) return;
    switch (event) {
      case RoomSyncEvent(:final members, :final files):
        emit(state.copyWith(members: members, files: files));
      case RoomMemberJoinedEvent(:final member):
        if (state.members.any((m) => m.fingerprint == member.fingerprint)) return;
        emit(state.copyWith(members: [...state.members, member]));
      case RoomMemberLeftEvent(:final fingerprint):
        emit(
          state.copyWith(
            members:
                state.members.where((m) => m.fingerprint != fingerprint).toList(),
          ),
        );
      case RoomFileAddedEvent(:final file):
        if (state.files.any((f) => f.id == file.id)) return;
        emit(
          state.copyWith(files: [file, ...state.files], clearUploading: true),
        );
      case RoomUploadStartEvent(:final alias, :final fileName):
        // In an encrypted room the name on the wire is a placeholder.
        emit(state.copyWith(
          uploadingLabel: fileName == RoomE2E.sealedName ? alias : '$alias · $fileName',
        ));
      case RoomUploadDoneEvent():
        emit(state.copyWith(clearUploading: true));
      case RoomClosedEvent():
        emit(RoomState(status: RoomStatus.error, error: 'room.closed'.tr()));
      case RoomConnectionEvent(:final connected):
        emit(state.copyWith(reconnecting: !connected));
      case RoomSecurityEvent(:final security):
        emit(state.copyWith(security: security));
      case RoomFilesRevealedEvent(:final files):
        final byId = {for (final f in files) f.id: f};
        emit(state.copyWith(files: [for (final f in state.files) byId[f.id] ?? f]));
    }
  }

  /// Dismiss the "this is a browser room" explainer sheet (back to the lobby).
  void dismissWebRoomHint() => emit(const RoomState());

  /// Upload a local file into the room (with an image/video thumbnail so peers
  /// see a preview in the list).
  Future<void> addFile(
    File file, {
    required String name,
    required String mime,
  }) async {
    final code = state.session?.code;
    if (code == null) return;
    final thumb = await generateThumbnail(file.path, mime);
    try {
      if (_isLocal) {
        await _local.addFile(file, name: name, mime: mime, thumbnailBase64: thumb);
        if (_localDual) {
          // Fan the same file to any web peers over WebRTC. Bonjour already put
          // our own file in the list, so don't let WebRTC emit it again.
          await _webrtc.addFile(file, name: name, mime: mime, emitOwn: false);
        }
      } else if (_isWebrtc) {
        await _webrtc.addFile(file, name: name, mime: mime);
      } else {
        await _activity.during(
          RoomTransfer(
            fileId: file.path,
            name: name,
            alias: '',
            sending: true,
            done: 0,
            total: await file.length(),
          ),
          (onProgress) => _remote.uploadFile(
            code,
            file,
            fileName: name,
            mimeType: mime,
            thumbnailBase64: thumb,
            onProgress: onProgress,
          ),
        );
      }
      noteTransferSuccess();
    } on Object {
      // Clear any stuck "uploading…" indicator, then let the UI report it.
      emit(state.copyWith(clearUploading: true));
      rethrow;
    }
  }

  /// Download a shared file to the save directory (records it in the Inbox).
  Future<File> download(RoomFile file) =>
      _download(file).then((saved) {
        noteTransferSuccess();
        return saved;
      });

  Future<File> _download(RoomFile file) {
    final code = state.session?.code;
    if (code == null) throw const CloudDownloadException('You left the room.');
    if (_isWebrtc) return _webrtc.downloadFile(file);
    if (_isLocal) {
      // Dual room: a file a web peer pushed is held by the WebRTC side.
      if (_localDual && _webrtc.hasFile(file.id)) return _webrtc.downloadFile(file);
      return _local.downloadFile(file);
    }
    return _activity.during(
      _arriving(file),
      (onProgress) =>
          _remote.downloadFile(code, file, onProgress: onProgress),
    );
  }

  /// Download a shared file to a temp location for previewing (no Inbox record).
  Future<File> downloadTemp(RoomFile file) {
    final code = state.session?.code;
    if (code == null) throw const CloudDownloadException('You left the room.');
    if (_isWebrtc) return _webrtc.downloadToTemp(file);
    if (_isLocal) {
      if (_localDual && _webrtc.hasFile(file.id)) return _webrtc.downloadToTemp(file);
      return _local.downloadToTemp(file);
    }
    return _activity.during(
      _arriving(file),
      (onProgress) =>
          _remote.downloadToTemp(code, file, onProgress: onProgress),
    );
  }

  static RoomTransfer _arriving(RoomFile file) => RoomTransfer(
    fileId: file.id,
    name: file.fileName,
    alias: file.ownerAlias,
    sending: false,
    done: 0,
    total: file.size,
  );

  Future<void> leave() async {
    final s = state.session;
    if (s != null) {
      if (_isLocal) {
        await _local.leave();
        if (_localDual) await _webrtc.leave();
      } else if (_isWebrtc) {
        await _webrtc.leave();
      } else if (s.isHost && s.hostToken != null) {
        await _remote.close(s.code, s.hostToken!);
      } else {
        await _remote.leave(s.code);
      }
    }
    emit(const RoomState());
  }

  @override
  Future<void> close() {
    _remoteSub.cancel();
    _localSub.cancel();
    _webrtcSub.cancel();
    return super.close();
  }
}
