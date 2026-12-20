import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../core/di/locator.dart';
import '../../../core/io/media_picker.dart';
import '../../../core/io/picked_mtime.dart';
import '../../../core/ui/app_ui.dart';
import '../data/room_activity.dart';
import '../data/saved_room_transfers.dart';
import '../domain/room_models.dart';
import '../domain/saved_room.dart';
import 'saved_rooms_cubit.dart';
import 'widgets/in_room.dart' show RoomPeople, RoomPerson, RoomPickButtons;
import 'widgets/room_file_row.dart';
import 'widgets/saved_room_sheets.dart';

/// A room the user keeps: its devices (those here in colour), adding photos or
/// files, and what everyone shares. It can be opened whether or not another
/// device is here; leaving the page leaves nothing.
class SavedRoomPage extends StatefulWidget {
  const SavedRoomPage({super.key, required this.tag});
  final String tag;

  @override
  State<SavedRoomPage> createState() => _SavedRoomPageState();
}

class _SavedRoomPageState extends State<SavedRoomPage> {
  /// The user deleted it here, so there is nothing to explain.
  bool _deleting = false;

  SavedRoomsCubit get _cubit => context.read<SavedRoomsCubit>();

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Scaffold(
      backgroundColor: t.bg,
      body: SafeArea(
        child: BlocConsumer<SavedRoomsCubit, List<SavedRoomView>>(
          listenWhen: (_, _) => _cubit.byTag(widget.tag) == null,
          listener: (context, _) {
            if (!_deleting) toast(context, 'room.saved_gone'.tr());
            Navigator.of(context).popUntil((r) => r.isFirst);
          },
          builder: (context, _) {
            final room = _cubit.byTag(widget.tag);
            return room == null ? const SizedBox.shrink() : _body(room);
          },
        ),
      ),
    );
  }

  Widget _body(SavedRoomView room) {
    final t = context.tokens;
    final expires = room.expiresAt;
    final info = <Widget>[
      if (expires != null)
        _Line(
          icon: AppIcons.expiryTimer,
          text: roomExpiryText(context, expires),
          onTap: () => _expiry(room),
        ),
      _Line(icon: AppIcons.passwordLock, text: 'room.e2e_on'.tr(), color: t.ok),
      AppSectionHeader('room.saved_devices'.tr()),
      RoomPeople(
        people: [
          for (final m in room.members)
            RoomPerson(m.alias, m.deviceType, here: m.present),
        ],
        onAdd: () => showAddDevices(context, room.tag),
      ),
      if (!room.active && room.members.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Text(
            'room.saved_waiting_hint'.tr(),
            style: AppType.secondary.copyWith(color: t.text2),
          ),
        ),
    ];
    final files = <Widget>[
      RoomPickButtons(onPick: (media) => _pick(room, media: media)),
      const SizedBox(height: 8),
      AppSectionHeader('room.shared_files'.tr()),
      if (room.files.isEmpty)
        AppEmptyState(
          icon: AppIcons.folderOpen,
          title: 'room.no_files'.tr(),
          message: 'room.saved_no_files_hint'.tr(),
        )
      else
        ValueListenableBuilder(
          valueListenable: getIt<RoomActivity>().live,
          builder: (context, live, _) => Column(
            children: [
              for (final (i, item) in room.files.indexed) ...[
                if (i > 0) const AppRowDivider(indent: 70),
                _row(room, item, live),
              ],
            ],
          ),
        ),
    ];
    return Column(
      children: [
        AppScreenHeader(
          title: room.name,
          subtitle: savedRoomStatus(room),
          onBack: () => Navigator.of(context).maybePop(),
          actions: [
            AppIconButton(
              icon: AppIcons.inviteUser,
              tooltip: 'room.add_devices'.tr(),
              onPressed: () => showAddDevices(context, room.tag),
            ),
            AppIconButton(
              icon: AppIcons.moreMenu,
              tooltip: MaterialLocalizations.of(context).moreButtonTooltip,
              onPressed: () => _menu(room),
            ),
          ],
        ),
        Expanded(
          child: context.isFoldableOpen
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _list(files)),
                    SizedBox(width: 320, child: _list(info)),
                  ],
                )
              : AppResponsivePane(
                  maxWidth: 640,
                  child: _list([...info, ...files]),
                ),
        ),
      ],
    );
  }

  static Widget _list(List<Widget> children) =>
      ListView(padding: const EdgeInsets.only(bottom: 48), children: children);

  Widget _row(SavedRoomView room, SavedRoomItem item, List<RoomTransfer> live) {
    final file = item.file;
    return RoomFileRow(
      key: ValueKey(file.id),
      file: file,
      isMine: item.mine,
      away: !item.available,
      transfer: live.where((t) => t.fileId == file.id).firstOrNull,
      onStop: () => _cubit.stop(file.id),
      onMore: () => _ownFile(room, file),
      onDownload: () => _download(room, item),
      onOpen: () => _open(room, item),
    );
  }

  // ---- Files ----

  Future<void> _pick(SavedRoomView room, {required bool media}) async {
    final paths = media ? await pickMediaPaths() : await pickFilePaths();
    for (final path in paths) {
      if (!File(path).existsSync()) continue;
      try {
        await _cubit.addFile(room.tag, path);
      } on Object catch (e) {
        if (!mounted) return;
        toast(
          context,
          'room.failed_to_add'.tr(
            namedArgs: {
              'name': File(path).uri.pathSegments.last,
              'error': '$e',
            },
          ),
          type: ToastType.error,
        );
      }
    }
  }

  Future<void> _download(SavedRoomView room, SavedRoomItem item) =>
      _fetching(item, () async {
        await _cubit.download(room.tag, item);
        if (!mounted) return;
        toast(
          context,
          'room.saved'.tr(namedArgs: {'name': item.file.fileName}),
          type: ToastType.success,
        );
      });

  Future<void> _open(SavedRoomView room, SavedRoomItem item) =>
      _fetching(item, () async {
        final file = await _cubit.open(room.tag, item);
        if (!mounted) return;
        if (file == null) {
          toast(context, 'room.saved_err_lost'.tr(), type: ToastType.error);
          return;
        }
        await showFilePreview(
          context,
          path: file.path,
          name: item.file.fileName,
          mimeType: item.file.fileType,
          size: item.file.size,
        );
      });

  Future<void> _fetching(
    SavedRoomItem item,
    Future<void> Function() work,
  ) async {
    try {
      if (!item.mine && !item.available) {
        throw const SavedRoomFileException(SavedRoomFileProblem.away);
      }
      await work();
    } on SavedRoomFileException catch (e) {
      final key = switch (e.reason) {
        SavedRoomFileProblem.stopped => null,
        SavedRoomFileProblem.away => 'room.saved_err_away',
        SavedRoomFileProblem.gone => 'room.saved_err_gone',
        SavedRoomFileProblem.storage => 'room.saved_err_storage',
      };
      if (key == null || !mounted) return;
      toast(
        context,
        key.tr(namedArgs: {'device': item.file.ownerAlias}),
        type: ToastType.error,
      );
    }
  }

  Future<void> _ownFile(SavedRoomView room, RoomFile file) => showAppSheet(
    context,
    title: file.fileName,
    subtitle: 'room.saved_remove_note'.tr(),
    builder: (ctx) => AppSheetAction(
      icon: AppIcons.trashDelete,
      label: 'room.saved_remove_file'.tr(),
      destructive: true,
      onTap: () {
        Navigator.pop(ctx);
        unawaited(_cubit.removeFile(room.tag, file.id));
      },
    ),
  );

  // ---- The room ----

  Future<void> _expiry(SavedRoomView room) async {
    final picked = await showRoomExpiry(context, room.expiresAt);
    if (picked != null && mounted) await _cubit.setExpiry(room.tag, picked.at);
  }

  Future<void> _menu(SavedRoomView room) => showAppSheet<void>(
    context,
    title: room.name,
    builder: (ctx) {
      void then(Future<void> Function() act) {
        Navigator.pop(ctx);
        unawaited(act());
      }

      final expires = room.expiresAt;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetGroup(
            first: true,
            children: [
              AppSheetAction(
                icon: AppIcons.renameEdit,
                label: 'room.saved_rename'.tr(),
                onTap: () => then(() => showRenameRoom(context, room)),
              ),
              AppSheetAction(
                icon: AppIcons.expiryTimer,
                label: 'room.auto_delete'.tr(),
                subtitle: expires == null
                    ? 'room.auto_delete_never'.tr()
                    : roomExpiryText(context, expires),
                onTap: () => then(() => _expiry(room)),
              ),
            ],
          ),
          AppSheetGroup(
            children: [
              AppSheetAction(
                icon: AppIcons.trashDelete,
                label: 'room.saved_delete'.tr(),
                destructive: true,
                onTap: () => then(() => _delete(room)),
              ),
            ],
          ),
        ],
      );
    },
  );

  Future<void> _delete(SavedRoomView room) async {
    final yes = await showAppConfirm(
      context,
      title: 'room.saved_delete_title'.tr(namedArgs: {'name': room.name}),
      message: 'room.saved_delete_body'.tr(),
      confirmLabel: 'room.saved_delete'.tr(),
    );
    if (!yes || !mounted) return;
    _deleting = true;
    await _cubit.delete(room.tag);
  }
}

/// A fact about the room in one quiet line: encrypted, deletes itself.
class _Line extends StatelessWidget {
  const _Line({required this.icon, required this.text, this.color, this.onTap});

  final String icon;
  final String text;
  final Color? color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = color ?? context.tokens.text2;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: Row(
            children: [
              AppSvgIcon(icon, size: 15, color: c),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: AppType.secondary.copyWith(
                    color: c,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
