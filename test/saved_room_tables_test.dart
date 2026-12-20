import 'package:bishare/core/storage/app_database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

SavedRoomsCompanion _room(String tag, {String name = 'Home'}) =>
    SavedRoomsCompanion.insert(tag: tag, name: name, nameAt: 1, createdAt: 1);

SavedRoomMembersCompanion _member(String room, String fingerprint) =>
    SavedRoomMembersCompanion.insert(
      room: room,
      fingerprint: fingerprint,
      alias: fingerprint,
      deviceType: 'mobile',
      changedAt: 1,
    );

SavedRoomFilesCompanion _file(String room, String owner, String id) =>
    SavedRoomFilesCompanion.insert(
      room: room,
      id: id,
      owner: owner,
      name: '$id.jpg',
      type: 'image/jpeg',
      size: 10,
      sharedAt: 1,
    );

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('a room, its members and files are kept together', () async {
    final dao = db.savedRoomDao;
    await dao.putRoom(_room('r1'));
    await dao.putMember(_member('r1', 'phone'));
    await dao.putFile(_file('r1', 'phone', 'f1'));

    final rooms = await dao.load();
    expect(rooms.single.room.name, 'Home');
    expect(rooms.single.room.expiresAt, isNull);
    expect(rooms.single.members.single.fingerprint, 'phone');
    expect(rooms.single.files.single.name, 'f1.jpg');
  });

  test('renaming a room changes the row, not a second room', () async {
    final dao = db.savedRoomDao;
    await dao.putRoom(_room('r1'));
    await dao.putRoom(_room('r1', name: 'Office'));
    expect((await dao.load()).map((r) => r.room.name), ['Office']);
  });

  test("a member's new list replaces only that member's files", () async {
    final dao = db.savedRoomDao;
    await dao.putRoom(_room('r1'));
    await dao.putRoom(_room('r2'));
    await dao.putFile(_file('r1', 'phone', 'old'));
    await dao.putFile(_file('r1', 'laptop', 'kept'));
    await dao.putFile(_file('r2', 'phone', 'other-room'));

    await dao.replaceFiles('r1', 'phone', [_file('r1', 'phone', 'new')]);

    final rooms = {for (final r in await dao.load()) r.room.tag: r};
    expect(rooms['r1']!.files.map((f) => f.id), unorderedEquals(['new', 'kept']));
    expect(rooms['r2']!.files.map((f) => f.id), ['other-room']);
  });

  test('deleting a room takes its members and files, and no other room', () async {
    final dao = db.savedRoomDao;
    for (final tag in ['r1', 'r2']) {
      await dao.putRoom(_room(tag));
      await dao.putMember(_member(tag, 'phone'));
      await dao.putFile(_file(tag, 'phone', 'f'));
    }
    await dao.deleteRoom('r1');
    final left = (await dao.load()).single;
    expect(left.room.tag, 'r2');
    expect(left.members, hasLength(1));
    expect(left.files, hasLength(1));
    expect(await db.select(db.savedRoomMembers).get(), hasLength(1));
    expect(await db.select(db.savedRoomFiles).get(), hasLength(1));
  });
}
