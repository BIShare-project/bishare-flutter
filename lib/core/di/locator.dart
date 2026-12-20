import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:get_it/get_it.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../review/review_prompter.dart';
import '../telemetry/telemetry_service.dart';

import '../config/feature_flags.dart';
import '../io/media_picker.dart';
import '../io/scratch_dir.dart';
import '../l10n/app_locales.dart';
import '../storage/save_folder_channel.dart';
import '../storage/android_downloads_channel.dart';
import '../../features/clipboard/data/clipboard_history_store.dart';
import '../../features/clipboard/data/clipboard_relay.dart';
import '../../features/clipboard/data/clipboard_service.dart';
import '../../features/clipboard/data/clipboard_token_store.dart';
import '../../features/discovery/data/discovery_service.dart';
import '../../features/favorites/data/favorites_repository.dart';
import '../../features/history/data/history_repository.dart';
import '../../features/nearby/data/nearby_service.dart';
import '../../features/onboarding/presentation/onboarding_page.dart'
    show kOnboardingDone;
import '../../features/remote/data/cloud_config_service.dart';
import '../../features/remote/data/cloud_transfer_service.dart';
import '../../features/remote/data/stream_relay_service.dart';
import '../../features/room/data/local_room_service.dart';
import '../../features/room/data/room_activity.dart';
import '../../features/room/data/room_service.dart';
import '../../features/room/data/saved_room_keys.dart';
import '../../features/room/data/saved_room_service.dart';
import '../../features/room/data/webrtc_room_service.dart';
import '../../features/web_nearby/data/web_nearby_service.dart';
import '../../features/vault/data/vault_account.dart';
import '../../features/vault/data/vault_api.dart';
import '../../features/vault/data/vault_background.dart';
import '../../features/vault/data/vault_backup_notice.dart';
import '../../features/vault/data/vault_purchases.dart';
import '../../features/vault/data/vault_reminders.dart';
import '../../features/vault/data/vault_downloader.dart';
import '../../features/vault/data/vault_downloads.dart';
import '../../features/vault/data/vault_files.dart';
import '../../features/vault/data/vault_keys.dart';
import '../../features/vault/data/vault_photo_backup.dart';
import '../../features/vault/data/vault_photo_library.dart';
import '../../features/vault/data/vault_links.dart';
import '../../features/vault/data/vault_shares.dart';
import '../../features/vault/data/vault_sync.dart';
import '../../features/vault/data/vault_thumbs.dart';
import '../../features/vault/data/vault_upload_notice.dart';
import '../../features/vault/data/vault_uploader.dart';
import '../../features/send/data/transfer_client.dart';
import '../deeplink/deep_link_service.dart';
import '../desktop/desktop_service.dart';
import '../devices/device_registry.dart';
import '../identity/device_identity.dart';
import '../identity/pinned_keys.dart';
import '../notifications/notification_service.dart';
import '../relay/relay_channel.dart';
import '../server/browser_share.dart';
import '../server/transfer_server.dart';
import '../storage/app_database.dart';

/// The service locator. The plan targets `injectable`-generated wiring; this
/// hand-written registration is the equivalent for the P0 scaffold and keeps the
/// dependency graph explicit and codegen-free.
final GetIt getIt = GetIt.instance;

Future<void> setupLocator() async {
  final prefs = await SharedPreferences.getInstance();
  const secure = FlutterSecureStorage();
  // Remote feature flags (drive visibility, free cloud-sync period): cached
  // copy applies immediately, the network refresh lands in the background.
  final featureFlags = FeatureFlags(prefs);
  // Best-effort: a failed cache/network read must not abort setup (which would
  // leave getIt unpopulated → blank launch). Defaults apply until refresh lands.
  try {
    await featureFlags.load();
  } on Object catch (e) {
    debugPrint('[locator] feature flags load failed: $e');
  }
  final identity = await DeviceIdentity.load(prefs: prefs, secure: secure);
  final saveDir = await _resolveSaveDirectory(prefs);

  final server = TransferServer(identity: identity, saveDirectory: saveDir);
  final db = AppDatabase();
  // Trim roster peers unseen for 90+ days (favorites are never purged) so the
  // Devices list can't grow unbounded. Fire-and-forget: startup never waits on
  // it, and a failure is harmless — the next launch retries.
  unawaited(db.purgeOlderThan(90));
  unawaited(sweepLegacyPickedImages(db.vaultDao));
  final history = HistoryRepository(db)..attach(server);
  final favorites = FavoritesRepository(db);
  final pinnedKeys = PinnedKeysStore(prefs);

  // Feed the browser Web-Share file list from the received-files log on disk.
  server.receivedFilesProvider = () async {
    final rows = await db.receivedRecords();
    return [
      for (final r in rows)
        if (r.savedPath != null && File(r.savedPath!).existsSync())
          BrowserFile(
            fileName: r.fileName,
            fileType: r.fileType ?? '',
            path: r.savedPath!,
            size: r.fileSize,
          ),
    ];
  };

  // Let the receiver consult favorites during an incoming prepare.
  server
    ..isFavorite = favorites.isFavorite
    ..favoriteAutoAccepts = favorites.favoriteAutoAccepts
    // P0: gate auto-accept on the sender's pinned key (TOFU pin + change detect).
    ..checkPinnedKey = pinnedKeys.recordAndCheck;

  // Local notifications on received files (best-effort). The Darwin init +
  // permission request can misbehave on a compat runtime; a failure must not
  // abort setup (getIt would stay empty → blank launch).
  final notifications = NotificationService();
  try {
    // First run: leave the prompt to the onboarding permission page.
    await notifications.init(
      requestNow: prefs.getBool(kOnboardingDone) ?? false,
    );
  } on Object catch (e) {
    debugPrint('[locator] notification init failed: $e');
  }
  notifications.attach(server);

  // Seed the advertise intent from persisted visibility so a device the user set
  // to "Hidden" never leaks a cold-start advertisement before SettingsCubit
  // applies. The 'visibility' pref stores Visibility.name ('everyone'|'hidden').
  final discovery = DiscoveryService(
    identity,
    advertise: prefs.getString('visibility') != 'hidden',
    knownHosts: db.recentKnownIps,
  );

  // Universal-clipboard sync (opt-in via Settings). Announced image bytes are
  // staged in the token store the transfer server serves; synced items land in
  // the drift-backed ring-buffer history; the cloud relay stays dormant until
  // its (OFF-default) setting turns it on. Incoming clipboards post a
  // best-effort local notification.
  final clipboardTokens = ClipboardTokenStore();
  server.clipboardTokens = clipboardTokens;
  final supportDir = await getApplicationSupportDirectory();
  final clipboardHistory = ClipboardHistoryStore(
    db,
    Directory('${supportDir.path}${Platform.pathSeparator}clipboard'),
  );
  final clipboard = ClipboardService(identity, discovery)
    ..tokenStore = clipboardTokens
    ..history = clipboardHistory
    // The factory keeps RelayChannelClient lazy (see its registration below):
    // no Dio/socket until the cloud toggle actually turns the relay on.
    ..relay = ClipboardRelay(() => getIt<RelayChannelClient>(), identity)
    ..onReceived = (sender, _) {
      notifications.notify(
        'notification.clipboard_synced'.tr(),
        'notification.clipboard_from'.tr(namedArgs: {'sender': sender}),
      );
    }
    ..onReceivedImage = (sender) {
      notifications.notify(
        'notification.clipboard_synced'.tr(),
        'notification.clipboard_image_from'.tr(namedArgs: {'sender': sender}),
      );
    };

  // Unified device roster (discovery ∪ favorites ∪ drift KnownDevices) with
  // presence, plus the sighting writer that keeps lastSeen/lastIp fresh.
  final deviceRegistry = PresenceDeviceRegistry(db, discovery, favorites);

  // Transfer client for the LAN send pipeline (TCP, E2E).
  final transferClient = TransferClient(identity);

  // Anonymous telemetry — shared by SendCubit/ReceiveCubit (via getIt) and
  // LocalRoomService (constructor-injected below), so keep one instance.
  final telemetry = TelemetryService(prefs);
  // One anonymous "opened today" ping per UTC day (honours the telemetry
  // opt-out). Never awaited: startup does not depend on the network.
  telemetry.recordActive();

  // What is on its way in rooms of any kind.
  final roomActivity = RoomActivity();
  final pickedCopies = await pickedCopyFolders();
  final savedRooms = SavedRoomService(
    identity: identity,
    dao: db.savedRoomDao,
    keys: SecureSavedRoomKeyStore(secure, prefs),
    devices: discovery.devices,
    copies: Directory('${supportDir.path}${Platform.pathSeparator}rooms'),
    isTemporary: (path) => isInside(path, pickedCopies),
    saveDirectory: () => server.saveDirectory,
    onReceived: history.recordReceived,
    addSender: () => server.nameWithSender,
    activity: roomActivity,
  );
  server.onSavedRoom = savedRooms.handle;

  getIt
    ..registerSingleton<SharedPreferences>(prefs)
    ..registerSingleton<TelemetryService>(telemetry)
    ..registerSingleton<ReviewPrompter>(ReviewPrompter(prefs))
    ..registerSingleton<FeatureFlags>(featureFlags)
    ..registerSingleton<DeviceIdentity>(identity)
    ..registerSingleton<AppDatabase>(db)
    ..registerSingleton<HistoryRepository>(history)
    ..registerSingleton<FavoritesRepository>(favorites)
    ..registerSingleton<PinnedKeysStore>(pinnedKeys)
    ..registerSingleton<DiscoveryService>(discovery)
    ..registerSingleton<PresenceDeviceRegistry>(deviceRegistry)
    ..registerSingleton<TransferServer>(server)
    ..registerSingleton<NotificationService>(notifications)
    ..registerSingleton<ClipboardService>(clipboard)
    ..registerSingleton<ClipboardHistoryStore>(clipboardHistory)
    ..registerSingleton<CloudTransferService>(
      CloudTransferService(server, history),
    )
    // Tier limits from GET /api/v1/config, cached per run (1 GiB fallback).
    // Lazy: no Dio until the remote-share flow first checks the limit.
    ..registerLazySingleton<CloudConfigService>(CloudConfigService.new)
    ..registerSingleton<RoomService>(
      RoomService(identity, server, history, prefs),
    )
    ..registerSingleton<LocalRoomService>(
      LocalRoomService(
        identity,
        server,
        history,
        telemetry,
        activity: roomActivity,
      ),
    )
    ..registerSingleton<RoomActivity>(roomActivity)
    ..registerSingleton<SavedRoomService>(savedRooms)
    ..registerSingleton<WebrtcRoomService>(
      WebrtcRoomService(identity, server, history),
    )
    ..registerSingleton<WebNearbyService>(
      WebNearbyService(identity, server, history),
    )
    ..registerSingleton<StreamRelayService>(StreamRelayService(server, history))
    ..registerSingleton<DeepLinkService>(DeepLinkService())
    ..registerSingleton<TransferClient>(transferClient)
    ..registerSingleton<NearbyService>(NearbyService())
    ..registerSingleton<DesktopService>(DesktopService(server))
    // Cloud relay WS+REST client (v2.4 premium features). Lazy: it stays
    // dormant — no socket, not even a Dio — until a feature calls connect().
    ..registerLazySingleton<RelayChannelClient>(RelayChannelClient.new)
    // BIShare Drive (drive-plan.md phase 3). Lazy: nothing is read from the
    // keychain or made until the Drive section first shows, which needs the
    // vault_enabled flag.
    ..registerLazySingleton<VaultKeyStore>(VaultKeyStore.new)
    ..registerLazySingleton<VaultApi>(() => VaultApi(getIt<VaultKeyStore>()))
    ..registerLazySingleton<VaultAccount>(
      () => VaultAccount(
        keys: getIt<VaultKeyStore>(),
        api: getIt<VaultApi>(),
        dao: db.vaultDao,
        // Before the index goes: nothing may write the old account's
        // names into it again, or keep sending its files.
        onForget: () async {
          await VaultBackground.schedule(on: false, wifiOnly: true);
          // The backup switch goes with the account (audit P6).
          await getIt<VaultPhotoBackup>().forget();
          await getIt<VaultSync>().stop();
          await getIt<VaultUploader>().stop();
          await getIt<VaultThumbs>().clear();
          await getIt<VaultDownloads>().clearCache();
        },
        deviceName: () => getIt<DeviceIdentity>().alias,
      ),
    )
    ..registerLazySingleton<VaultSync>(
      () => VaultSync(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
      ),
    )
    ..registerLazySingleton<VaultLinks>(
      () => VaultLinks(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
        prefs: prefs,
      ),
    )
    ..registerLazySingleton<VaultThumbs>(
      () => VaultThumbs(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
      ),
    )
    ..registerLazySingleton<VaultUploader>(
      () => VaultUploader(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
        sync: getIt<VaultSync>(),
        thumbs: getIt<VaultThumbs>(),
        retryAfter: const Duration(seconds: 15),
      ),
    )
    ..registerLazySingleton<VaultDownloader>(
      () => VaultDownloader(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
        sync: getIt<VaultSync>(),
      ),
    )
    ..registerLazySingleton<VaultDownloads>(
      () => VaultDownloads(
        downloader: getIt<VaultDownloader>(),
        dao: db.vaultDao,
      ),
    )
    ..registerLazySingleton<VaultShares>(
      () => VaultShares(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
        downloads: getIt<VaultDownloads>(),
        cloud: () => getIt<CloudTransferService>(),
        senderAlias: () => getIt<DeviceIdentity>().alias,
      ),
    )
    ..registerLazySingleton<VaultFiles>(
      () => VaultFiles(
        api: getIt<VaultApi>(),
        keys: getIt<VaultKeyStore>(),
        dao: db.vaultDao,
        sync: getIt<VaultSync>(),
      ),
    )
    // Plans bought through the App Store or Google Play (phase 7).
    ..registerLazySingleton<VaultPurchases>(
      () => VaultPurchases(
        account: getIt<VaultAccount>(),
        api: getIt<VaultApi>(),
        appleTrial: () => getIt<FeatureFlags>().driveTrial,
      ),
    )
    ..registerLazySingleton<PhotoLibrary>(DevicePhotoLibrary.new)
    ..registerLazySingleton<VaultPhotoBackup>(
      () => VaultPhotoBackup(
        library: getIt<PhotoLibrary>(),
        dao: db.vaultDao,
        uploader: getIt<VaultUploader>(),
        files: getIt<VaultFiles>(),
        keys: getIt<VaultKeyStore>(),
        prefs: getIt<SharedPreferences>(),
        // Before the translations load, tr() hands back the key: never name
        // the Drive folder that. The background run's saved name, else the
        // English one, as VaultBackground does.
        folderName: () {
          final name = 'vault.backup_folder'.tr();
          if (name != 'vault.backup_folder') return name;
          return getIt<SharedPreferences>().getString(
                VaultBackground.folderNameKey,
              ) ??
              'Camera';
        },
        catchUp: () => getIt<VaultSync>().pull(),
        onNoRoom: VaultBackupNotice(prefs: getIt<SharedPreferences>()).full,
      ),
    );

  // Drive's start check (task 3.6): once Drive is visible on this device,
  // read its state and check the key copy in the background. With the flag
  // off nothing Drive is touched, as above.
  void vaultStart() {
    if (!featureFlags.vaultVisible) return;
    featureFlags.removeListener(vaultStart);
    // Unfinished store purchases are handed over as soon as someone listens.
    getIt<VaultPurchases>().start();
    unawaited(
      getIt<VaultAccount>().load().then((_) async {
        final account = getIt<VaultAccount>();
        // Reminders on the dates the server named (task 7.6), kept in step
        // with what it says.
        final reminders = VaultReminders();
        // In the app's language, and again when it changes (audit P12).
        void remind() => unawaited(
          reminders.sync(
            account,
            (d) => DateFormat.yMMMd(appLocaleTag.value).format(d),
          ),
        );
        account.addListener(remind);
        appLocaleTag.addListener(remind);
        // A folder link lists the folder as it was when it was sent: after
        // each sync this device sends again the ones whose folder changed.
        final sync = getIt<VaultSync>();
        var wasSyncing = false;
        Future<void>? refreshing;
        sync.addListener(() {
          final ended = wasSyncing && !sync.syncing;
          wasSyncing = sync.syncing;
          if (!ended || refreshing != null) return;
          if (account.status != VaultStatus.ready) return;
          refreshing = getIt<VaultLinks>()
              .refreshFolders()
              .then(
                (_) {},
                onError: (Object e) {
                  debugPrint('[vault] folder links: $e');
                },
              )
              .whenComplete(() => refreshing = null);
        });
        final photos = getIt<VaultPhotoBackup>();
        final uploader = getIt<VaultUploader>()
          // A background run that is sending stops before the app sends.
          ..beforeRun = VaultBackground.takeOver;

        // A background run that finds the app up leaves the work to it.
        Future<void> backupNow() async {
          if (account.status != VaultStatus.ready) return;
          await photos.scan();
          await uploader.run();
        }

        await VaultBackground.initialize(onBackup: backupNow);
        // Uploads show in the notification shade (Android), held by a
        // foreground service so closing the app does not stop them.
        final notice = VaultUploadNotice(
          dao: db.vaultDao,
          uploader: uploader,
          prefs: prefs,
          foreground: true,
          onServiceRefused: VaultBackground.runSoon,
        )..hidden = false;
        unawaited(notice.start());
        AppLifecycleListener(
          onResume: () => VaultBackground.listen(onBackup: backupNow),
          onHide: () {
            notice.hidden = true;
            // iOS: the file in flight gets the time iOS gives.
            final run = uploader.running;
            if (run == null) return;
            unawaited(VaultBackground.extraTime(true));
            unawaited(
              run
                  .then((_) {}, onError: (Object _) {})
                  .whenComplete(() => VaultBackground.extraTime(false)),
            );
          },
          onShow: () {
            notice.hidden = false;
            unawaited(VaultBackground.extraTime(false));
          },
        );

        // Runs while the app is closed follow the switch (task 5.4).
        (bool, bool)? scheduled;
        void followSwitch() {
          final want = (
            account.status == VaultStatus.ready && photos.on,
            photos.wifiOnly,
          );
          if (want == scheduled) return;
          scheduled = want;
          unawaited(VaultBackground.saveTexts(prefs));
          unawaited(VaultBackground.schedule(on: want.$1, wifiOnly: want.$2));
        }

        photos.addListener(followSwitch);
        account.addListener(followSwitch);
        followSwitch();

        // Photo backup follows the key: on whenever this device has it.
        void backup() {
          if (account.status == VaultStatus.ready) {
            unawaited(photos.start());
          }
        }

        account.addListener(backup);
        if (account.status != VaultStatus.ready) return;
        // The index follows the server, and uploads left by the last run go on.
        unawaited(getIt<VaultSync>().start());
        unawaited(uploader.run());
        backup();
      }),
    );
  }

  featureFlags.addListener(vaultStart);
  vaultStart();
}

/// Where received files land.
///
/// * **macOS** (sandboxed): if the user picked a custom folder before, re-grant
///   write access via its security-scoped bookmark and save straight there; else
///   the app Documents dir. The Settings "Save location" row changes this.
/// * **Windows / Linux**: the plain custom path (applied by [SettingsCubit]) or
///   the app Documents dir.
/// * **iOS**: the app Documents dir (iOS surfaces it in the Files app).
/// * **Android**: public Downloads directory (visible in Files app + Gallery).
///
/// The default location gets a `BIShare/` subfolder; a folder the person
/// chose is used as it is (from 2.9.2; choices made before keep their
/// `BIShare/` subfolder, see SettingsCubit._savedLocation).
Future<Directory> _resolveSaveDirectory(SharedPreferences prefs) async {
  if (Platform.isMacOS) {
    final picked = await SaveFolderChannel.restore();
    if (picked != null && picked.isNotEmpty && Directory(picked).existsSync()) {
      return prefs.getBool(SaveFolderChannel.exactKey) ?? false
          ? SaveFolderChannel.exact(picked)
          : SaveFolderChannel.bishareSubdir(picked);
    }
  }
  if (Platform.isAndroid) {
    // Android: use public Downloads (visible in Files app + Gallery)
    // Note: Requires scoped storage (Android 10+), Downloads is always writable
    final downloadsPath = await AndroidDownloadsPath.getPublicDownloads();
    if (downloadsPath != null && downloadsPath.isNotEmpty) {
      final dir = Directory('$downloadsPath${Platform.pathSeparator}BIShare');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    }
    // Fallback to app Documents if channel unavailable
  }
  final visible = await _visibleSaveBase();
  if (visible != null) return visible;
  // iOS, Windows, Linux (and the fallback for the rest)
  final base = await getApplicationDocumentsDirectory();
  final dir = Directory('${base.path}${Platform.pathSeparator}BIShare');
  if (!dir.existsSync()) dir.createSync(recursive: true);
  return dir;
}

/// The default save folder where the user can find it, on the desktops whose
/// app Documents folder is hidden:
///
/// * macOS: the sandbox's Documents is `~/Library/Containers/com.bishare.app/
///   Data/Documents`, out of sight. The sandbox may write to `~/Downloads`
///   (the `files.downloads.read-write` entitlement), so files go to
///   `~/Downloads/BIShare`, as AirDrop does.
/// * Linux Snap: `$HOME` is `~/snap/bishare/<rev>`; the `home` plug lets the
///   app write to the real home, so files go to `~/Documents/BIShare`.
///
/// Null elsewhere, or when that folder cannot be made: the caller falls back
/// to the app Documents folder.
Future<Directory?> _visibleSaveBase() async {
  try {
    String? base;
    if (Platform.isMacOS) {
      final downloads = await getDownloadsDirectory();
      // Inside the sandbox this is the container's Downloads link to the real
      // ~/Downloads; resolve it so the app shows the path the user knows.
      if (downloads != null) base = downloads.resolveSymbolicLinksSync();
    } else if (Platform.isLinux) {
      final realHome = Platform.environment['SNAP_REAL_HOME'];
      if (realHome != null && realHome.isNotEmpty) base = '$realHome/Documents';
    }
    if (base == null) return null;
    final dir = Directory('$base${Platform.pathSeparator}BIShare');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  } on Object catch (e) {
    debugPrint('[locator] visible save folder unavailable: $e');
    return null;
  }
}
