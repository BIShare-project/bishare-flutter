import 'package:equatable/equatable.dart';

import 'room_models.dart';

/// A room the user keeps (Home, Office), as the screens show it. It has no
/// host: it is active while at least one other device of it is on the same
/// network, and waits for them otherwise. It goes only when it is deleted
/// here, or at [expiresAt].
class SavedRoomView extends Equatable {
  const SavedRoomView({
    required this.tag,
    required this.name,
    required this.members,
    required this.files,
    this.expiresAt,
  });

  final String tag;
  final String name;
  final DateTime? expiresAt;

  /// The other devices, those here first.
  final List<SavedRoomDevice> members;

  /// The newest first.
  final List<SavedRoomItem> files;

  bool get active => members.any((m) => m.present);
  int get presentCount => members.where((m) => m.present).length;

  @override
  List<Object?> get props => [tag, name, expiresAt, members, files];
}

/// Another device of a saved room.
class SavedRoomDevice extends Equatable {
  const SavedRoomDevice({
    required this.fingerprint,
    required this.alias,
    required this.deviceType,
    required this.present,
  });

  final String fingerprint;
  final String alias;
  final String deviceType;

  /// On this network right now.
  final bool present;

  @override
  List<Object?> get props => [fingerprint, alias, deviceType, present];
}

/// A file shared in a saved room. It stays on the device that shared it.
class SavedRoomItem extends Equatable {
  const SavedRoomItem({
    required this.file,
    required this.mine,
    required this.available,
  });

  final RoomFile file;
  final bool mine;

  /// Its device is here, so it can be fetched.
  final bool available;

  @override
  List<Object?> get props => [file.id, file.ownerAlias, mine, available];
}
