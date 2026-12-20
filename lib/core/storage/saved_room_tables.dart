import 'package:drift/drift.dart';

import 'app_database.dart';

part 'saved_room_tables.g.dart';

/// Rooms the user keeps (Home, Office): they stay until deleted here, or until
/// the time chosen for them. All times are milliseconds since the epoch. The
/// room key is never in the database; see `SavedRoomKeyStore`.
class SavedRooms extends Table {
  /// `SavedRoomKeys.tag`.
  TextColumn get tag => text()();
  TextColumn get name => text()();

  /// When the name was last changed, on whichever device: the latest wins.
  IntColumn get nameAt => integer()();
  IntColumn get createdAt => integer()();

  /// When the room deletes itself on every member; null = never.
  IntColumn get expiresAt => integer().nullable()();

  /// When [expiresAt] was last changed: the latest wins.
  IntColumn get expiresSetAt => integer().withDefault(const Constant(0))();

  /// Counts the changes to the files this device shares in the room.
  IntColumn get filesRev => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {tag};
}

/// The other devices of a saved room.
class SavedRoomMembers extends Table {
  TextColumn get room => text()();
  TextColumn get fingerprint => text()();
  TextColumn get alias => text()();
  TextColumn get deviceType => text()();

  /// Where it answered last, tried first when the app starts.
  TextColumn get host => text().nullable()();
  IntColumn get port => integer().nullable()();
  IntColumn get lastSeen => integer().nullable()();

  /// The revision of its file list that we hold.
  IntColumn get filesRev => integer().withDefault(const Constant(0))();

  /// It deleted the room. The row stays, so that a member who has not heard
  /// yet does not bring it back.
  BoolColumn get gone => boolean().withDefault(const Constant(false))();

  /// When it joined or left: the latest wins.
  IntColumn get changedAt => integer()();

  @override
  Set<Column> get primaryKey => {room, fingerprint};
}

/// Files shared in a saved room: ours, and what the others told us of theirs.
class SavedRoomFiles extends Table {
  TextColumn get room => text()();
  TextColumn get id => text()();

  /// Fingerprint of the device that shared it, and holds it.
  TextColumn get owner => text()();
  TextColumn get name => text()();
  TextColumn get type => text()();
  IntColumn get size => integer()();
  IntColumn get sharedAt => integer()();
  TextColumn get thumbnail => text().nullable()();

  /// Ours only: where the file is.
  TextColumn get path => text().nullable()();

  /// Ours only: opens the file again after the app was closed, where the path
  /// alone does not (`FileAccess`).
  TextColumn get bookmark => text().nullable()();

  /// Ours only: [path] is a copy BIShare made for the room, deleted with it.
  BoolColumn get ownCopy => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {room, id};
}

/// One saved room with everything known about it.
class SavedRoomRecord {
  const SavedRoomRecord(this.room, this.members, this.files);
  final SavedRoom room;
  final List<SavedRoomMember> members;
  final List<SavedRoomFile> files;
}

@DriftAccessor(tables: [SavedRooms, SavedRoomMembers, SavedRoomFiles])
class SavedRoomDao extends DatabaseAccessor<AppDatabase>
    with _$SavedRoomDaoMixin {
  SavedRoomDao(super.db);

  /// Every saved room, the oldest first.
  Future<List<SavedRoomRecord>> load() async {
    final rooms = await (select(
      savedRooms,
    )..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get();
    final members = await select(savedRoomMembers).get();
    final files = await select(savedRoomFiles).get();
    return [
      for (final room in rooms)
        SavedRoomRecord(
          room,
          members.where((m) => m.room == room.tag).toList(),
          files.where((f) => f.room == room.tag).toList(),
        ),
    ];
  }

  Future<void> putRoom(SavedRoomsCompanion row) =>
      into(savedRooms).insertOnConflictUpdate(row);

  Future<void> putMember(SavedRoomMembersCompanion row) =>
      into(savedRoomMembers).insertOnConflictUpdate(row);

  Future<void> putFile(SavedRoomFilesCompanion row) =>
      into(savedRoomFiles).insertOnConflictUpdate(row);

  Future<void> deleteFile(String room, String id) => (delete(
    savedRoomFiles,
  )..where((t) => t.room.equals(room) & t.id.equals(id))).go();

  /// [owner]'s files in [room] are now exactly [rows].
  Future<void> replaceFiles(
    String room,
    String owner,
    List<SavedRoomFilesCompanion> rows,
  ) => transaction(() async {
    await (delete(
      savedRoomFiles,
    )..where((t) => t.room.equals(room) & t.owner.equals(owner))).go();
    await batch((b) => b.insertAllOnConflictUpdate(savedRoomFiles, rows));
  });

  Future<void> deleteRoom(String tag) => transaction(() async {
    await (delete(savedRoomFiles)..where((t) => t.room.equals(tag))).go();
    await (delete(savedRoomMembers)..where((t) => t.room.equals(tag))).go();
    await (delete(savedRooms)..where((t) => t.tag.equals(tag))).go();
  });
}
