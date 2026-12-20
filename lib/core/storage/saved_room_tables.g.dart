// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'saved_room_tables.dart';

// ignore_for_file: type=lint
mixin _$SavedRoomDaoMixin on DatabaseAccessor<AppDatabase> {
  $SavedRoomsTable get savedRooms => attachedDatabase.savedRooms;
  $SavedRoomMembersTable get savedRoomMembers =>
      attachedDatabase.savedRoomMembers;
  $SavedRoomFilesTable get savedRoomFiles => attachedDatabase.savedRoomFiles;
  SavedRoomDaoManager get managers => SavedRoomDaoManager(this);
}

class SavedRoomDaoManager {
  final _$SavedRoomDaoMixin _db;
  SavedRoomDaoManager(this._db);
  $$SavedRoomsTableTableManager get savedRooms =>
      $$SavedRoomsTableTableManager(_db.attachedDatabase, _db.savedRooms);
  $$SavedRoomMembersTableTableManager get savedRoomMembers =>
      $$SavedRoomMembersTableTableManager(
        _db.attachedDatabase,
        _db.savedRoomMembers,
      );
  $$SavedRoomFilesTableTableManager get savedRoomFiles =>
      $$SavedRoomFilesTableTableManager(
        _db.attachedDatabase,
        _db.savedRoomFiles,
      );
}
