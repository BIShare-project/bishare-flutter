import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:gal/gal.dart';
import 'package:mime/mime.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/config/feature_flags.dart';
import '../../../../core/di/locator.dart';
import '../../../../core/identity/device_identity.dart';
import '../../../../core/io/media_picker.dart';
import '../../../../core/io/photos_saver.dart';
import '../../../../core/io/picked_mtime.dart';
import '../../../../core/server/receive_folders.dart';
import '../../../../core/server/transfer_server.dart';
import '../../../../core/storage/android_downloads_channel.dart';
import '../../../../core/storage/app_database.dart';
import '../../../../core/storage/vault_tables.dart';
import '../../../../core/ui/app_ui.dart';
import '../../../../core/ui/shell_tab.dart';
import '../../../send/presentation/tray_cubit.dart';
import '../../data/vault_account.dart';
import '../../data/vault_api.dart';
import '../../data/vault_downloads.dart';
import '../../data/vault_files.dart';
import '../../data/vault_keys.dart';
import '../../data/vault_meta.dart';
import '../../data/vault_links.dart';
import '../../data/vault_uploader.dart';
import 'drive_controller.dart';
import 'drive_format.dart';

/// Everything a Drive item can have done to it, with the sheets and messages
/// that go with it (drive-plan.md tasks 4.7, 4.8, 4.10).
class DriveActions {
  DriveActions(this.context, this.ctrl);

  final BuildContext context;
  final DriveController ctrl;

  VaultDao get _dao => getIt<AppDatabase>().vaultDao;
  VaultFiles get _files => getIt<VaultFiles>();
  VaultUploader get _uploader => getIt<VaultUploader>();
  VaultDownloads get _downloads => getIt<VaultDownloads>();

  static bool get _phone => Platform.isAndroid || Platform.isIOS;

  void _say(
    String key, {
    ToastType type = ToastType.info,
    Map<String, String>? args,
  }) {
    if (context.mounted) toast(context, key.tr(namedArgs: args), type: type);
  }

  String _errorKey(Object e) => switch (e is VaultApiException ? e.code : '') {
    'NETWORK' => 'vault.error_network',
    'VAULT_BAD_NAME' => 'vault.error_bad_name',
    'VAULT_MOVE_INTO_ITSELF' => 'vault.error_move_into_itself',
    'STORAGE_LIMIT_EXCEEDED' => 'vault.error_full',
    'VAULT_READ_ONLY' => 'vault.error_read_only',
    'TRANSFER_TOO_LARGE' => 'vault.error_too_large_to_share',
    'TRANSFER_RATE_LIMITED' => 'vault.error_rate_limited',
    'RATE_LIMITED' => 'vault.error_rate_limited',
    'VAULT_LINK_LIMIT' => 'vault.error_link_limit',
    'VAULT_LINK_TOO_MANY' => 'vault.error_link_too_many',
    'VAULT_LINK_NOT_FOUND' => 'vault.error_link_gone',
    'VAULT_LINK_EXPIRED' => 'vault.error_link_gone',
    'SMTP_NOT_CONFIGURED' || 'EMAIL_FAILED' => 'vault.link_email_failed',
    _ => 'vault.error_failed',
  };

  Future<bool> _guard(Future<void> Function() step) async {
    try {
      await step();
      return true;
    } on Object catch (e) {
      debugPrint('[vault] $e');
      _say(_errorKey(e), type: ToastType.error);
      return false;
    }
  }

  // ---- adding ------------------------------------------------------------------------

  Future<void> addFiles() async {
    await _enqueue(await pickFilePaths());
  }

  Future<void> addMedia() async => _enqueue(await pickMediaPaths());

  /// Desktop: a whole folder, with its folders.
  Future<void> addFolder() async {
    final path = await FilePicker.getDirectoryPath();
    if (path == null) return;
    await _guard(() async {
      final n = await _uploader.enqueueFolder(
        Directory(path),
        _files,
        parent: ctrl.folder,
      );
      _say('vault.queued_n', args: {'count': '$n'});
    });
  }

  /// Files and folders dropped on the window (desktop).
  Future<void> dropped(List<String> paths) async {
    if (!ctrl.canAdd) {
      _say('vault.drop_only_in_folders');
      return;
    }
    final files = <String>[];
    for (final p in paths) {
      if (await FileSystemEntity.isDirectory(p)) {
        await _guard(() async {
          await _uploader.enqueueFolder(
            Directory(p),
            _files,
            parent: ctrl.folder,
          );
        });
      } else {
        files.add(p);
      }
    }
    await _enqueue(files);
  }

  Future<void> _enqueue(List<String> paths) async {
    if (paths.isEmpty) return;
    await _guard(() async {
      await _uploader.enqueue([
        for (final p in paths) File(p),
      ], parent: ctrl.folder);
      _say('vault.queued_n', args: {'count': '${paths.length}'});
    });
  }

  /// The "+" menu.
  Future<void> addMenu() async {
    final pick = await showAppSheet<String>(
      context,
      icon: AppIcons.uploadFile,
      title: 'vault.add_title'.tr(),
      builder: (ctx) => AppSheetGroup(
        first: true,
        children: [
          if (_phone)
            AppSheetAction(
              icon: AppIcons.image,
              label: 'vault.add_media'.tr(),
              onTap: () => Navigator.pop(ctx, 'media'),
            ),
          AppSheetAction(
            icon: AppIcons.fileDocument,
            label: 'vault.add_files'.tr(),
            onTap: () => Navigator.pop(ctx, 'files'),
          ),
          if (!_phone)
            AppSheetAction(
              icon: AppIcons.folderOpen,
              label: 'vault.add_folder'.tr(),
              onTap: () => Navigator.pop(ctx, 'folder'),
            ),
          AppSheetAction(
            icon: AppIcons.newFolder,
            label: 'vault.new_folder'.tr(),
            onTap: () => Navigator.pop(ctx, 'mkdir'),
          ),
        ],
      ),
    );
    switch (pick) {
      case 'media':
        await addMedia();
      case 'files':
        await addFiles();
      case 'folder':
        await addFolder();
      case 'mkdir':
        await newFolder();
    }
  }

  Future<void> newFolder() async {
    final name = await askName(
      title: 'vault.new_folder'.tr(),
      initial: '',
      action: 'vault.create'.tr(),
    );
    if (name == null) return;
    await _guard(() => _files.mkdir(name, parent: ctrl.folder));
  }

  Future<String?> askName({
    required String title,
    required String initial,
    required String action,
  }) async {
    final controller = TextEditingController(text: initial);
    // Select the name without its extension, as file managers do.
    final dot = initial.lastIndexOf('.');
    controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: dot > 0 ? dot : initial.length,
    );
    final name = await showAppSheet<String>(
      context,
      icon: AppIcons.renameEdit,
      title: title,
      builder: (ctx) {
        void submit() => Navigator.pop(ctx, controller.text.trim());
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppTextField(
              controller: controller,
              autofocus: true,
              hint: 'vault.name_hint'.tr(),
              onSubmitted: (_) => submit(),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: AppButton(label: action, onPressed: submit),
            ),
          ],
        );
      },
    );
    disposeAfterSheet(controller);
    return name == null || name.isEmpty || name == initial ? null : name;
  }

  // ---- opening and getting files out ----------------------------------------------------

  Future<void> open(VaultObject o) async {
    if (o.kind == 'dir') {
      if (ctrl.view == DriveView.trash) return;
      if (ctrl.view != DriveView.files || ctrl.searching) {
        await ctrl.reveal(o.id);
      } else {
        ctrl.open(o);
      }
      return;
    }
    final f = await fetch(o, purpose: 'open');
    if (f == null || !context.mounted) return;
    await showFilePreview(
      context,
      path: f.path,
      name: o.name,
      mimeType: o.mime ?? lookupMimeType(o.name) ?? 'application/octet-stream',
      size: o.size,
      actions: [
        PreviewAction(
          icon: AppIcons.linkCopy,
          label: 'vault.share_link'.tr(),
          onTap: () => unawaited(shareLink(o)),
        ),
        PreviewAction(
          icon: AppIcons.send,
          label: 'home.send'.tr(),
          onTap: () => unawaited(sendToDevice(f.path)),
        ),
      ],
    );
  }

  /// Puts [path] on the Send tab and goes there, to choose a device.
  Future<void> sendToDevice(String path) async {
    final tray = context.read<TrayCubit>();
    Navigator.of(context, rootNavigator: true).popUntil((r) => r.isFirst);
    await tray.addDropped([path]);
    shellTabRequest.value = ShellTabId.send;
  }

  /// [o] in a cache folder (reused while it is there), or at [into], with a
  /// progress sheet that can cancel. Null when cancelled or failed.
  Future<File?> fetch(
    VaultObject o, {
    required String purpose,
    File? into,
  }) async {
    final File target;
    if (into != null) {
      target = into;
    } else {
      final dir = await VaultDownloads.cacheFor(purpose, o.id);
      target = File('${dir.path}/${safeFileName(o.name)}');
      if (await target.exists() && await target.length() == (o.size ?? -1)) {
        return target;
      }
      await dir.create(recursive: true);
    }
    if (!context.mounted) return null;
    var cancelled = false;
    var finished = false;
    VaultDownloadJob? job;
    BuildContext? sheetContext;
    final sheet = showAppSheet<void>(
      context,
      icon: AppIcons.downloadFile,
      title: o.name,
      subtitle: 'vault.getting'.tr(),
      dismissible: false,
      builder: (ctx) {
        sheetContext = ctx;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListenableBuilder(
              listenable: _downloads,
              builder: (_, _) => LinearProgressIndicator(value: job?.fraction),
            ),
            const SizedBox(height: 14),
            AppSheetAction(
              icon: AppIcons.close,
              label: 'vault.cancel'.tr(),
              onTap: () => Navigator.pop(ctx),
            ),
          ],
        );
      },
    );
    // Closed before the file arrived (Cancel, or Android's back): stop it,
    // so nothing opens later out of the blue.
    unawaited(
      sheet.then((_) {
        if (finished) return;
        cancelled = true;
        final j = job;
        if (j != null) _downloads.cancel(j);
      }),
    );
    final run = _downloads.file(o, target);
    job = _downloads.jobs.isEmpty ? null : _downloads.jobs.first;
    final file = await run;
    finished = true;
    // Offline, the download can fail before the sheet was ever built.
    if (sheetContext == null) await WidgetsBinding.instance.endOfFrame;
    final ctx = sheetContext;
    if (!cancelled && ctx != null && ctx.mounted) Navigator.pop(ctx);
    await sheet;
    if (file == null && !cancelled) {
      _say(_errorKey(job?.error ?? Object()), type: ToastType.error);
    }
    return cancelled ? null : file;
  }

  /// The system share sheet with the files of [items] (folders are skipped).
  Future<void> share(List<VaultObject> items) async {
    final files = <XFile>[];
    for (final o in items.where((o) => o.kind == 'file')) {
      final f = await fetch(o, purpose: 'open');
      if (f == null) return;
      files.add(XFile(f.path, mimeType: o.mime));
    }
    if (files.isEmpty) {
      _say('vault.share_only_files');
      return;
    }
    await _shareSheet(
      ShareParams(files: files, sharePositionOrigin: _origin()),
    );
  }

  /// Where the share sheet points from: iPad needs it, or the call fails.
  Rect? _origin() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  Future<void> _shareSheet(ShareParams params) async {
    try {
      await SharePlus.instance.share(params);
    } on Object catch (e) {
      debugPrint('[vault] share: $e');
      _say('vault.error_failed', type: ToastType.error);
    }
  }

  /// Phones: photos and videos into the photo library, as received files go
  /// there (Inbox): the file untouched under its own name and date, and a
  /// Live Photo's photo and motion as one Live Photo.
  ///
  /// - iPhone/iPad: Photos gets the file ([PhotosSaver]); a Live Photo whose
  ///   other half is in the same folder goes in as one.
  /// - Android: the file is saved where received files go (BIShare/Images,
  ///   BIShare/Videos) with its own date, and the gallery indexes it there,
  ///   both halves of a Live Photo included.
  Future<void> saveToPhotos(List<VaultObject> items) async {
    if (Platform.isIOS && !await Gal.requestAccess(toAlbum: true)) {
      _say('vault.error_failed', type: ToastType.error);
      return;
    }
    var n = 0;
    final pairsDone = <String>{};
    for (final o in items.where((o) => isMedia(o.mime))) {
      final partner = await _dao.livePartner(o);
      final group = o.liveGroup;
      if (partner != null && group != null && !pairsDone.add(group)) continue;
      final ok = Platform.isAndroid
          ? await _saveToGallery(o, partner)
          : await _saveToPhotos(o, partner);
      if (ok == null) return;
      if (ok) n++;
    }
    if (n > 0) {
      _say(
        'vault.saved_n_to_photos',
        type: ToastType.success,
        args: {'count': '$n'},
      );
    }
  }

  /// iOS. Null when a download was cancelled.
  Future<bool?> _saveToPhotos(VaultObject o, VaultObject? partner) async {
    final f = await fetch(o, purpose: 'open');
    if (f == null) return null;
    final isVideo = (o.mime ?? '').startsWith('video/');
    if (partner != null &&
        isMedia(partner.mime) &&
        (partner.mime ?? '').startsWith('video/') != isVideo) {
      final pf = await fetch(partner, purpose: 'open');
      if (pf == null) return null;
      final (image, video) = isVideo ? (pf, f) : (f, pf);
      final imageName = isVideo ? partner.name : o.name;
      if (await PhotosSaver.saveLive(
        image: image,
        video: video,
        name: imageName,
      )) {
        return true;
      }
      debugPrint('[vault] Live Photo refused, saving ${o.name} alone');
    }
    return _guard(
      () => PhotosSaver.save(f, name: o.name, video: isVideo, mtimeMs: o.mtime),
    );
  }

  /// Android. Null when a download was cancelled.
  Future<bool?> _saveToGallery(VaultObject o, VaultObject? partner) async {
    final saveDir = getIt<TransferServer>().saveDirectory;
    final paths = <String>[];
    for (final x in [o, ?partner]) {
      final dir = ReceiveFolders.dirFor(saveDir, x.name, x.mime);
      final f = await fetch(
        x,
        purpose: 'save',
        into: freeLocalFile(dir, safeFileName(x.name)),
      );
      if (f == null) return paths.isEmpty ? null : false;
      paths.add(f.path);
    }
    return await AndroidDownloadsPath.scanMedia(paths) > 0;
  }

  /// Computers: files and whole folders into the receive folder, or a folder
  /// the person picks ([choose]).
  Future<void> download(List<VaultObject> items, {bool choose = false}) async {
    Directory dir = getIt<TransferServer>().saveDirectory;
    if (choose) {
      final picked = await FilePicker.getDirectoryPath();
      if (picked == null) return;
      dir = Directory(picked);
    }
    _say('vault.downloading_n', args: {'count': '${items.length}'});
    var ok = 0;
    for (final o in items) {
      if (o.kind == 'dir') {
        if (await _downloads.folder(o, dir) != null) ok++;
      } else {
        final out = freeLocalFile(dir, safeFileName(o.name));
        if (await _downloads.file(o, out) != null) ok++;
      }
    }
    if (ok > 0) {
      _say(
        'vault.saved_to',
        type: ToastType.success,
        args: {'folder': dir.path},
      );
    }
  }

  // ---- changing things --------------------------------------------------------------------

  Future<void> rename(VaultObject o) async {
    final name = await askName(
      title: 'vault.rename'.tr(),
      initial: o.name,
      action: 'vault.rename'.tr(),
    );
    if (name == null) return;
    await _guard(() => _files.rename(o.id, name));
  }

  Future<void> moveOrCopy(List<VaultObject> items, {required bool copy}) async {
    final target = await pickFolder(
      title: (copy ? 'vault.copy_to' : 'vault.move_to').tr(),
      action: (copy ? 'vault.copy_here' : 'vault.move_here').tr(),
      exclude: {
        for (final o in items)
          if (o.kind == 'dir') o.id,
      },
      start: ctrl.folder,
    );
    if (target == null) return;
    final parent = target.isEmpty ? null : target;
    final ids = [for (final o in items) o.id];
    final done = await _guard(() async {
      if (copy) {
        await _files.copy(ids, parent);
      } else {
        await _files.move(ids, parent);
      }
    });
    if (done) {
      ctrl.clearSelection();
      _say(copy ? 'vault.copied' : 'vault.moved', type: ToastType.success);
    }
  }

  Future<void> trash(List<VaultObject> items) async {
    final done = await _guard(
      () => _files.trash([for (final o in items) o.id]),
    );
    if (done) {
      ctrl.clearSelection();
      _say('vault.moved_to_trash', type: ToastType.success);
    }
  }

  Future<void> restore(List<VaultObject> items) async {
    final done = await _guard(
      () => _files.restore([for (final o in items) o.id]),
    );
    if (done) {
      ctrl.clearSelection();
      _say('vault.restored', type: ToastType.success);
    }
  }

  Future<void> deleteForGood(
    List<VaultObject> items, {
    bool all = false,
  }) async {
    // Only what is in the trash can be deleted for good.
    items = [
      for (final o in items)
        if (o.trashedAt != null) o,
    ];
    if (items.isEmpty) return;
    final t = context.tokens;
    final ok = await showAppSheet<bool>(
      context,
      icon: AppIcons.trashDelete,
      iconColor: t.danger,
      title: all
          ? 'vault.empty_trash_title'.tr()
          : items.length == 1
          ? 'vault.delete_for_good_one'.tr(
              namedArgs: {'name': items.single.name},
            )
          : 'vault.delete_for_good_n'.tr(
              namedArgs: {'count': '${items.length}'},
            ),
      subtitle: 'vault.delete_for_good_body'.tr(),
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetAction(
            icon: AppIcons.trashDelete,
            label: 'vault.delete_for_good'.tr(),
            destructive: true,
            onTap: () => Navigator.pop(ctx, true),
          ),
          AppSheetAction(
            icon: AppIcons.close,
            label: 'vault.cancel'.tr(),
            onTap: () => Navigator.pop(ctx, false),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final done = await _guard(
      () => _files.deleteForGood([for (final o in items) o.id]),
    );
    if (done) ctrl.clearSelection();
  }

  // ---- information and links ------------------------------------------------------------

  Future<void> details(VaultObject o) async {
    final path = o.parent == null
        ? <VaultObject>[]
        : await _dao.pathTo(o.parent!);
    final location = [
      'vault.drive'.tr(),
      for (final p in path) p.name,
    ].join(' / ');
    final same = o.blobId == null ? 0 : await _dao.countWithBlob(o.blobId!) - 1;
    VaultMeta? meta;
    try {
      final keys = getIt<VaultKeyStore>();
      final vaultId = await keys.vaultId();
      final vk = await keys.vaultKey();
      if (vaultId != null && vk != null) {
        meta = VaultMetaCodec.open(vk, vaultId, o.id, o.encMeta);
      }
    } on Object {
      meta = null;
    }
    final counts = o.kind == 'dir'
        ? (await _dao.liveChildren(o.id)).length
        : null;
    if (!context.mounted) return;
    final locale = context.locale.toLanguageTag();
    String when(int ms) => DateFormat.yMMMd(
      locale,
    ).add_jm().format(DateTime.fromMillisecondsSinceEpoch(ms));
    final rows = <(String, String)>[
      (
        'vault.info_kind'.tr(),
        o.kind == 'dir' ? 'vault.folder'.tr() : kindLabel(o),
      ),
      if (o.kind == 'file') ('vault.info_size'.tr(), decimalBytes(o.size ?? 0)),
      if (o.kind == 'file' && o.blobSize != null)
        (
          'vault.info_stored'.tr(),
          meta?.compression == 'deflate'
              ? 'vault.info_stored_compressed'.tr(
                  namedArgs: {'size': decimalBytes(o.blobSize!)},
                )
              : decimalBytes(o.blobSize!),
        ),
      if (counts != null) ('vault.info_items'.tr(), '$counts'),
      ('vault.info_location'.tr(), location),
      ('vault.info_modified'.tr(), when(o.mtime)),
      ('vault.info_added'.tr(), when(o.createdAt)),
      if (same > 0)
        ('vault.info_same'.tr(), 'vault.info_same_value'.plural(same)),
    ];
    final muted = AppType.secondary.copyWith(color: context.tokens.text2);
    await showAppSheet<void>(
      context,
      icon: o.kind == 'dir' ? AppIcons.folder : AppIcons.fileDocument,
      title: o.name,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (k, v) in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: 120, child: Text(k, style: muted)),
                  Expanded(child: SelectableText(v)),
                ],
              ),
            ),
          const SizedBox(height: 6),
          Text('vault.info_private'.tr(), style: muted.copyWith(fontSize: 12)),
        ],
      ),
    );
  }

  /// A link to [o], a file or a folder, that anyone opens in a browser
  /// (drive-plan.md 6B.3). Links to it that still open come first; a new one
  /// lasts 1, 7 or 30 days, or until it is turned off.
  Future<void> shareLink(VaultObject o) async {
    final links = getIt<VaultLinks>();
    var existing = const <VaultLink>[];
    if (!await _guard(() async => existing = await links.list(root: o.id))) {
      return;
    }
    if (!context.mounted) return;
    final days = ValueNotifier<int>(7);
    final pick = await showAppSheet<Object>(
      context,
      icon: AppIcons.linkCopy,
      title: 'vault.link_title'.tr(),
      subtitle: 'vault.link_body'.tr(namedArgs: {'name': o.name}),
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final l in existing)
            AppSheetAction(
              icon: AppIcons.linkCopy,
              label: _linkSummary(l),
              onTap: () => Navigator.pop(ctx, l),
            ),
          if (existing.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              'vault.link_new'.tr(),
              style: AppType.secondary
                  .copyWith(color: ctx.tokens.text2)
                  .copyWith(fontSize: 12),
            ),
            const SizedBox(height: 8),
          ],
          ValueListenableBuilder<int>(
            valueListenable: days,
            builder: (_, d, _) => Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final v in const [1, 7, 30, 0])
                  AppButton(
                    label: _lifetime(v),
                    variant: v == d
                        ? AppButtonVariant.primary
                        : AppButtonVariant.outline,
                    size: AppButtonSize.small,
                    onPressed: () => days.value = v,
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          AppButton(
            label: 'vault.link_create'.tr(),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    final lifetime = days.value;
    days.dispose();
    if (pick is VaultLink) return _showLink(pick);
    if (pick != true) return;
    VaultLink? made;
    await _guard(() async => made = await links.create(o, days: lifetime));
    final link = made;
    if (link != null && context.mounted) await _showLink(link);
  }

  String _lifetime(int days) =>
      days == 0 ? 'vault.link_forever'.tr() : 'vault.link_days'.plural(days);

  /// When [l] stops opening, in the app's language.
  String _ends(VaultLink l) => l.expiresAt == null
      ? 'vault.link_until_off'.tr()
      : 'vault.link_until'.tr(
          namedArgs: {
            'when': DateFormat.MMMd(
              context.locale.toLanguageTag(),
            ).add_jm().format(l.expiresAt!.toLocal()),
          },
        );

  /// What Share link sends: what it is, that it opens in a browser, how long
  /// it works, a line saying what BIShare is, then the link. Like the transfer
  /// link's message (remote.share_message); Copy still copies the bare link.
  String _shareMessage(VaultLink l, String url) {
    final args = {
      'name': l.name ?? 'vault.link_share_files'.tr(),
      'url': url,
      if (l.expiresAt != null)
        'when': DateFormat.MMMd(
          context.locale.toLanguageTag(),
        ).add_jm().format(l.expiresAt!.toLocal()),
    };
    return l.expiresAt == null
        ? 'vault.link_share_message_open'.tr(namedArgs: args)
        : 'vault.link_share_message_until'.tr(namedArgs: args);
  }

  String _linkSummary(VaultLink l) =>
      '${_ends(l)} · ${'vault.link_opens'.plural(l.opens)}';

  /// The link, with what can be done with it.
  Future<void> _showLink(VaultLink link) async {
    final url = link.url;
    await showAppSheet<void>(
      context,
      icon: AppIcons.linkCopy,
      title: link.name ?? 'vault.link_ready'.tr(),
      subtitle: _ends(link),
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (url != null) ...[
            BiShareQr(data: url, size: 200),
            const SizedBox(height: 12),
            SelectableText(url, maxLines: 2, textAlign: TextAlign.center),
            const SizedBox(height: 14),
            AppSheetAction(
              icon: AppIcons.copyDuplicate,
              label: 'vault.link_copy'.tr(),
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: url));
                if (ctx.mounted) Navigator.pop(ctx);
                _say('vault.link_copied', type: ToastType.success);
              },
            ),
            AppSheetAction(
              icon: AppIcons.shareLink,
              label: 'vault.link_share'.tr(),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(
                  _shareSheet(
                    ShareParams(
                      text: _shareMessage(link, url),
                      sharePositionOrigin: _origin(),
                    ),
                  ),
                );
              },
            ),
            AppSheetAction(
              icon: AppIcons.mailSend,
              label: 'vault.link_email'.tr(),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_emailLink(link));
              },
            ),
          ] else
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                'vault.link_no_key'.tr(),
                textAlign: TextAlign.center,
                style: AppType.secondary.copyWith(color: ctx.tokens.text2),
              ),
            ),
          AppSheetAction(
            icon: AppIcons.close,
            label: 'vault.link_turn_off'.tr(),
            destructive: true,
            onTap: () {
              Navigator.pop(ctx);
              unawaited(turnOffLink(link));
            },
          ),
        ],
      ),
    );
  }

  /// Mail the link to someone; BIShare sends it, signed with this device's name.
  Future<void> _emailLink(VaultLink link) async {
    final controller = TextEditingController();
    final to = await showAppSheet<String>(
      context,
      icon: AppIcons.mailSend,
      title: 'vault.link_email_title'.tr(),
      subtitle: 'vault.link_email_body'.tr(),
      builder: (ctx) {
        void submit() => Navigator.pop(ctx, controller.text.trim());
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppTextField(
              controller: controller,
              autofocus: true,
              keyboardType: TextInputType.emailAddress,
              hint: 'vault.link_email_hint'.tr(),
              onSubmitted: (_) => submit(),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: AppButton(
                label: 'vault.link_email_send'.tr(),
                onPressed: submit,
              ),
            ),
          ],
        );
      },
    );
    disposeAfterSheet(controller);
    if (to == null || to.isEmpty) return;
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(to)) {
      _say('vault.link_email_bad', type: ToastType.error);
      return;
    }
    final sent = await _guard(
      () => getIt<VaultLinks>().email(
        link,
        to: to,
        name: getIt<DeviceIdentity>().alias,
      ),
    );
    if (sent) {
      _say('vault.link_email_sent', type: ToastType.success, args: {'to': to});
    }
  }

  /// Turn [link] off after a confirmation; true when it was.
  Future<bool> turnOffLink(VaultLink link) async {
    final t = context.tokens;
    final ok = await showAppSheet<bool>(
      context,
      icon: AppIcons.close,
      iconColor: t.danger,
      title: 'vault.link_turn_off_title'.tr(),
      subtitle: 'vault.link_turn_off_body'.tr(),
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetAction(
            icon: AppIcons.close,
            label: 'vault.link_turn_off'.tr(),
            destructive: true,
            onTap: () => Navigator.pop(ctx, true),
          ),
          AppSheetAction(
            icon: AppIcons.close,
            label: 'vault.cancel'.tr(),
            onTap: () => Navigator.pop(ctx, false),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    final done = await _guard(() => getIt<VaultLinks>().revoke(link.id));
    if (done) _say('vault.link_turned_off', type: ToastType.success);
    return done;
  }

  /// Every link of the Drive that still opens (drive-plan.md 6B.3).
  Future<void> manageLinks() async {
    var all = const <VaultLink>[];
    if (!await _guard(() async => all = await getIt<VaultLinks>().list())) {
      return;
    }
    if (!context.mounted) return;
    final pick = await showAppSheet<VaultLink>(
      context,
      icon: AppIcons.linkCopy,
      title: 'vault.links_title'.tr(),
      subtitle: all.isEmpty ? 'vault.links_empty'.tr() : null,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final l in all)
            AppSheetAction(
              icon: l.folder ? AppIcons.folder : AppIcons.fileDocument,
              label:
                  '${l.name ?? 'vault.link_gone_name'.tr()} · ${_linkSummary(l)}',
              onTap: () => Navigator.pop(ctx, l),
            ),
        ],
      ),
    );
    if (pick != null && context.mounted) await _showLink(pick);
  }

  // ---- the folder picker ----------------------------------------------------------------

  /// A folder of the Drive, browsed from [start]; '' for the top. Folders in
  /// [exclude] (the ones being moved) cannot be entered or chosen.
  Future<String?> pickFolder({
    required String title,
    required String action,
    Set<String> exclude = const {},
    String? start,
  }) async {
    final path = start == null ? <VaultObject>[] : await _dao.pathTo(start);
    if (!context.mounted) return null;
    return showAppSheet<String>(
      context,
      icon: AppIcons.moveFile,
      title: title,
      builder: (ctx) => _FolderPicker(
        initial: path,
        exclude: exclude,
        action: action,
        onNewFolder: (parent) async {
          final name = await askName(
            title: 'vault.new_folder'.tr(),
            initial: '',
            action: 'vault.create'.tr(),
          );
          if (name == null) return null;
          String? id;
          await _guard(
            () async => id = await _files.mkdir(name, parent: parent),
          );
          return id;
        },
      ),
    );
  }
}

/// Whether "Save to Drive" belongs on this device now: Drive is on for it
/// (the vault_enabled flag) and it holds the key.
bool get driveReady =>
    getIt.isRegistered<FeatureFlags>() &&
    getIt<FeatureFlags>().vaultVisible &&
    getIt.isRegistered<VaultAccount>() &&
    getIt<VaultAccount>().status == VaultStatus.ready;

/// "Save to Drive" from outside the Drive screens (a received file in Inbox,
/// files shared into the app): choose a folder, then the files join the
/// upload queue. False when the person closed the picker.
Future<bool> saveToDrive(BuildContext context, List<String> paths) async {
  if (paths.isEmpty) return false;
  final actions = DriveActions(
    context,
    DriveController(getIt<AppDatabase>().vaultDao),
  );
  final target = await actions.pickFolder(
    title: 'vault.save_to_drive'.tr(),
    action: 'vault.save_here'.tr(),
  );
  if (target == null) return false;
  try {
    await getIt<VaultUploader>().enqueue([
      for (final p in paths) File(p),
    ], parent: target.isEmpty ? null : target);
  } on Object catch (e) {
    debugPrint('[vault] save to Drive: $e');
    if (context.mounted) {
      toast(context, 'vault.error_failed'.tr(), type: ToastType.error);
    }
    return false;
  }
  if (context.mounted) {
    toast(
      context,
      'vault.queued_n'.tr(namedArgs: {'count': '${paths.length}'}),
      type: ToastType.success,
    );
  }
  return true;
}

class _FolderPicker extends StatefulWidget {
  const _FolderPicker({
    required this.initial,
    required this.exclude,
    required this.action,
    required this.onNewFolder,
  });

  final List<VaultObject> initial;
  final Set<String> exclude;
  final String action;
  final Future<String?> Function(String? parent) onNewFolder;

  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  late final List<VaultObject> _path = [
    for (final p in widget.initial)
      if (!widget.exclude.contains(p.id)) p,
  ];
  final VaultDao _dao = getIt<AppDatabase>().vaultDao;

  String? get _here => _path.isEmpty ? null : _path.last.id;

  @override
  Widget build(BuildContext context) {
    final muted = AppType.secondary.copyWith(color: context.tokens.text2);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          ['vault.drive'.tr(), for (final p in _path) p.name].join(' / '),
          style: muted,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.42,
          ),
          child: StreamBuilder<List<VaultObject>>(
            stream: _dao.watchChildren(_here),
            builder: (context, snap) {
              final folders = (snap.data ?? const <VaultObject>[])
                  .where(
                    (o) => o.kind == 'dir' && !widget.exclude.contains(o.id),
                  )
                  .toList();
              return ListView(
                shrinkWrap: true,
                children: [
                  if (_path.isNotEmpty)
                    AppSheetAction(
                      icon: AppIcons.chevronLeft,
                      label: _path.length > 1
                          ? _path[_path.length - 2].name
                          : 'vault.top_of_drive'.tr(),
                      onTap: () => setState(_path.removeLast),
                    ),
                  for (final f in folders)
                    AppSheetAction(
                      icon: AppIcons.folder,
                      label: f.name,
                      onTap: () => setState(() => _path.add(f)),
                    ),
                  if (snap.hasData && folders.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        'vault.no_folders_here'.tr(),
                        style: muted,
                        textAlign: TextAlign.center,
                      ),
                    ),
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: AppButton(
                label: 'vault.new_folder'.tr(),
                variant: AppButtonVariant.outline,
                onPressed: () async {
                  final id = await widget.onNewFolder(_here);
                  if (id == null || !mounted) return;
                  final made = await _dao.object(id);
                  if (made != null && mounted) setState(() => _path.add(made));
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: AppButton(
                label: widget.action,
                onPressed: () => Navigator.pop(context, _here ?? ''),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
