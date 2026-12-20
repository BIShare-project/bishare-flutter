import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import 'saved_room_tables.dart';
import 'sync_tables.dart';
import 'vault_tables.dart';

part 'app_database.g.dart';

/// One row per completed file transfer (sent or received). The Inbox is simply a
/// query over `direction == 'received'`; History is the full table. Replaces the
/// native SwiftData `TransferRecord`.
class TransferRecords extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get fileName => text()();
  TextColumn get savedPath => text().nullable()(); // set for received files
  IntColumn get fileSize => integer()();
  TextColumn get fileType => text().nullable()();
  TextColumn get direction => text()(); // 'sent' | 'received'
  TextColumn get deviceAlias => text()();
  TextColumn get deviceFingerprint => text().nullable()();
  BoolColumn get encrypted => boolean().withDefault(const Constant(false))();
  BoolColumn get verified => boolean().withDefault(const Constant(true))();
  DateTimeColumn get timestamp => dateTime()();

  /// The still and the motion of one received Live Photo share this id
  /// (schemaVersion 7).
  TextColumn get liveGroup => text().nullable()();
}

/// A trusted peer (star + optional custom name + per-device auto-accept).
class FavoriteDevices extends Table {
  TextColumn get fingerprint => text()();
  TextColumn get customName => text().nullable()();
  BoolColumn get autoAccept => boolean().withDefault(const Constant(false))();
  DateTimeColumn get addedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {fingerprint};
}

/// Every peer this device has ever seen (a discovery sighting). The persistent
/// roster behind the Devices dashboard; live online/away/offline presence is
/// layered on top by `PresenceDeviceRegistry`. `capabilities` and `workspaceId`
/// are reserved for later waves (capability badges, workspace scoping).
class KnownDevices extends Table {
  TextColumn get fingerprint => text()();
  TextColumn get alias => text()();
  TextColumn get deviceModel => text().nullable()();
  TextColumn get deviceType => text().nullable()();
  DateTimeColumn get lastSeen => dateTime()();
  TextColumn get lastIp => text().nullable()();
  TextColumn get capabilities => text().nullable()();
  TextColumn get workspaceId => text().nullable()();

  @override
  Set<Column> get primaryKey => {fingerprint};
}

/// One synced clipboard item (text or image), ring-buffered to the last
/// [BIShareConfig.clipboardHistoryMax] entries by `ClipboardHistoryStore`.
/// Image entries keep their bytes on disk (`filePath`, plus an optional small
/// `previewPath` when only the announce preview was obtained).
class ClipboardHistory extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get kind => text()(); // 'text' | 'image'
  // Dart getter can't be `text` (collides with drift's Table.text builder);
  // `.named` keeps the SQL column name from the plan.
  TextColumn get textContent => text().named('text').nullable()();
  TextColumn get mime => text().nullable()();
  TextColumn get fileName => text().nullable()();
  TextColumn get filePath => text().nullable()();
  TextColumn get previewPath => text().nullable()();
  TextColumn get senderAlias => text()();
  TextColumn get senderFingerprint => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();
}

@DriftDatabase(
  tables: [
    TransferRecords,
    FavoriteDevices,
    KnownDevices,
    ClipboardHistory,
    // Folder sync (Tahap 4, schemaVersion 4) — see sync_tables.dart.
    SyncPairs,
    SyncEntries,
    SyncTombstones,
    SyncConflicts,
    SyncPeerState,
    ExpectedChanges,
    SyncCloudBlobs,
    // BIShare Drive (schemaVersion 5) — see vault_tables.dart.
    VaultObjects,
    VaultTransfers,
    VaultState,
    VaultBackedUpAssets,
    // Saved rooms (schemaVersion 9) — see saved_room_tables.dart.
    SavedRooms,
    SavedRoomMembers,
    SavedRoomFiles,
  ],
  daos: [SyncDao, VaultDao, SavedRoomDao],
)
class AppDatabase extends _$AppDatabase {
  /// Pass a custom [executor] in tests (e.g. `NativeDatabase.memory()`); the app
  /// uses drift_flutter's lazy, background-isolate connection, shared with
  /// Drive's background run (VaultBackground) when both are up in one
  /// process, so the screens see what that run writes.
  AppDatabase([QueryExecutor? executor])
    : super(
        executor ??
            driftDatabase(
              name: 'bishare',
              native: const DriftNativeOptions(shareAcrossIsolates: true),
            ),
      );

  @override
  int get schemaVersion => 9;

  /// The ONE incremental upgrade path. Every future schema bump adds its own
  /// `if (from < N)` block below (from < 4, from < 5, …) — never edit or
  /// reorder a shipped block, or upgrades from old installs break.
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) => m.createAll(),
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.createTable(knownDevices);
      }
      if (from < 3) {
        await m.createTable(clipboardHistory);
      }
      if (from < 4) {
        // Folder sync (Tahap 4). Additive — no existing table is touched.
        // `syncDao` (and the sync table getters) are generated from the
        // @DriftDatabase daos/tables registration above.
        await m.createTable(syncPairs);
        await m.createTable(syncEntries);
        await m.createTable(syncTombstones);
        await m.createTable(syncConflicts);
        await m.createTable(syncPeerState);
        await m.createTable(expectedChanges);
        await m.createTable(syncCloudBlobs);
      }
      if (from < 5) {
        // BIShare Drive (drive-plan.md task 4.1). Additive, as above.
        await m.createTable(vaultObjects);
        await m.createTable(vaultTransfers);
        await m.createTable(vaultState);
        await m.createTable(vaultBackedUpAssets);
      }
      // From 5 only: a database made at 4 or before got the column with the
      // table just above.
      if (from == 5) {
        // Photo backup (drive-plan.md task 5.2): which library asset an
        // upload is.
        await m.addColumn(vaultTransfers, vaultTransfers.assetId);
      }
      if (from < 7) {
        // Live Photos received as a pair (transfer-quality-plan.md Phase 4).
        // Only when missing: a build made between the column and the version
        // bump left v6 databases that have it, and adding it twice failed
        // every open after.
        final cols = await customSelect(
          "SELECT name FROM pragma_table_info('transfer_records')",
        ).get();
        if (!cols.any((c) => c.read<String>('name') == 'live_group')) {
          await m.addColumn(transferRecords, transferRecords.liveGroup);
        }
      }
      // From 5 on: a database made before 5 got the columns with the
      // tables in the `from < 5` block.
      if (from >= 5 && from < 8) {
        // Live Photos in the Drive (VAULT-SPEC "Live Photos"). Only when
        // missing, for the same reason as above.
        for (final (TableInfo<Table, dynamic> table, GeneratedColumn column) in [
          (vaultObjects, vaultObjects.liveGroup),
          (vaultTransfers, vaultTransfers.liveGroup),
        ]) {
          final cols = await customSelect(
            "SELECT name FROM pragma_table_info('${table.actualTableName}')",
          ).get();
          if (!cols.any((c) => c.read<String>('name') == 'live_group')) {
            await m.addColumn(table, column);
          }
        }
      }
      if (from < 9) {
        // Saved rooms (saved-rooms-plan.md). Additive.
        await m.createTable(savedRooms);
        await m.createTable(savedRoomMembers);
        await m.createTable(savedRoomFiles);
      }
    },
  );

  // ---- transfer history ----
  Stream<List<TransferRecord>> watchReceived() =>
      (select(transferRecords)
            ..where((t) => t.direction.equals('received'))
            ..orderBy([(t) => OrderingTerm.desc(t.timestamp)])
            ..limit(500))
          .watch();

  Stream<List<TransferRecord>> watchAll() =>
      (select(transferRecords)
            ..orderBy([(t) => OrderingTerm.desc(t.timestamp)])
            ..limit(1000))
          .watch();

  /// One-shot received list (newest first) — used by the browser file list.
  Future<List<TransferRecord>> receivedRecords() =>
      (select(transferRecords)
            ..where((t) => t.direction.equals('received'))
            ..orderBy([(t) => OrderingTerm.desc(t.timestamp)])
            ..limit(500))
          .get();

  Future<int> insertRecord(TransferRecordsCompanion row) =>
      into(transferRecords).insert(row);

  /// The other half of the received Live Photo saved at [savedPath], if any.
  Future<TransferRecord?> receivedLivePartner(String savedPath) async {
    final r =
        await (select(transferRecords)
              ..where(
                (t) => t.savedPath.equals(savedPath) & t.liveGroup.isNotNull(),
              )
              ..limit(1))
            .getSingleOrNull();
    final group = r?.liveGroup;
    if (r == null || group == null) return null;
    return (select(transferRecords)
          ..where((t) => t.liveGroup.equals(group) & t.id.equals(r.id).not())
          ..limit(1))
        .getSingleOrNull();
  }

  /// Received rows saved at [savedPath] (a file that was then replaced).
  Future<void> deleteReceivedAt(String savedPath) =>
      (delete(transferRecords)..where(
            (t) =>
                t.direction.equals('received') & t.savedPath.equals(savedPath),
          ))
          .go();

  Future<void> deleteRecord(int id) =>
      (delete(transferRecords)..where((t) => t.id.equals(id))).go();

  Future<void> clearHistory() => delete(transferRecords).go();

  // ---- favorites ----
  Stream<List<FavoriteDevice>> watchFavorites() =>
      select(favoriteDevices).watch();

  Future<void> upsertFavorite(FavoriteDevicesCompanion row) =>
      into(favoriteDevices).insertOnConflictUpdate(row);

  Future<void> removeFavorite(String fingerprint) => (delete(
    favoriteDevices,
  )..where((t) => t.fingerprint.equals(fingerprint))).go();

  // ---- known devices ----
  Stream<List<KnownDevice>> watchKnownDevices() => (select(
    knownDevices,
  )..orderBy([(t) => OrderingTerm.desc(t.lastSeen)])).watch();

  Future<void> upsertKnownDevice(KnownDevicesCompanion row) =>
      into(knownDevices).insertOnConflictUpdate(row);

  Future<void> deleteKnownDevice(String fingerprint) => (delete(
    knownDevices,
  )..where((t) => t.fingerprint.equals(fingerprint))).go();

  /// Last addresses of roster peers seen within [within], newest first: who
  /// discovery greets when it starts (DiscoveryService.knownHosts).
  Future<List<String>> recentKnownIps({
    Duration within = const Duration(days: 7),
    int limit = 16,
  }) async {
    final since = DateTime.now().subtract(within);
    final rows =
        await (select(knownDevices)
              ..where(
                (t) => t.lastSeen.isBiggerOrEqualValue(since) & t.lastIp.isNotNull(),
              )
              ..orderBy([(t) => OrderingTerm.desc(t.lastSeen)])
              ..limit(limit))
            .get();
    return [for (final r in rows) ?r.lastIp];
  }

  /// Drops roster entries not seen for [days] days — keeps the Devices list
  /// from accumulating peers that are long gone. Starred (favorite) devices are
  /// never purged: a trusted peer stays on the roster through any absence.
  Future<void> purgeOlderThan(int days) {
    final favoriteFingerprints = selectOnly(favoriteDevices)
      ..addColumns([favoriteDevices.fingerprint]);
    return (delete(knownDevices)..where(
          (t) =>
              t.lastSeen.isSmallerThanValue(
                DateTime.now().subtract(Duration(days: days)),
              ) &
              t.fingerprint.isNotInQuery(favoriteFingerprints),
        ))
        .go();
  }

  // ---- clipboard history (ring buffer — see ClipboardHistoryStore) ----
  Stream<List<ClipboardHistoryData>> watchClipboard(int limit) =>
      (select(clipboardHistory)
            ..orderBy([(t) => OrderingTerm.desc(t.id)])
            ..limit(limit))
          .watch();

  Future<int> insertClipboardEntry(ClipboardHistoryCompanion row) =>
      into(clipboardHistory).insert(row);

  /// Rows past the newest [keep] (oldest-first tail) — what the ring buffer
  /// trims after an insert.
  Future<List<ClipboardHistoryData>> clipboardOverflow(int keep) =>
      (select(clipboardHistory)
            ..orderBy([(t) => OrderingTerm.desc(t.id)])
            ..limit(-1, offset: keep))
          .get();

  Future<void> deleteClipboardEntry(int id) =>
      (delete(clipboardHistory)..where((t) => t.id.equals(id))).go();

  Future<List<ClipboardHistoryData>> allClipboardEntries() =>
      select(clipboardHistory).get();

  Future<void> clearClipboardHistory() => delete(clipboardHistory).go();
}
