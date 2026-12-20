import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mime/mime.dart';

import '../../../../core/di/locator.dart';
import '../../../../core/identity/device_identity.dart';
import '../../../../core/io/media_picker.dart';
import '../../../../core/io/picked_mtime.dart';
import '../../../../core/ui/app_ui.dart';
import '../../../remote/data/cloud_transfer_service.dart'
    show describeDownloadError;
import '../../data/room_activity.dart';
import '../../domain/room_models.dart';
import '../room_cubit.dart';
import 'room_file_row.dart';

/// Inside a room (redesign-plan.md 7.3): the code to share (copy, and a QR
/// for a room on the internet), whether files are end-to-end encrypted,
/// who is here, adding photos or files, and the shared files. Leaving asks
/// first.
class InRoom extends StatelessWidget {
  const InRoom({super.key, required this.state});
  final RoomState state;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final session = state.session!;
    final me = getIt<DeviceIdentity>().fingerprint;
    final info = <Widget>[
      _CodeCard(session: session, security: state.security),
      if (state.members.isNotEmpty) ...[
        AppSectionHeader('room.members'.tr()),
        RoomPeople(
          people: [
            for (final m in state.members) RoomPerson(m.alias, m.deviceType),
          ],
        ),
      ],
    ];
    final files = <Widget>[
      RoomPickButtons(onPick: (media) => _pick(context, media: media)),
      _Uploads(state: state),
      const SizedBox(height: 8),
      AppSectionHeader('room.shared_files'.tr()),
      if (state.files.isEmpty)
        AppEmptyState(
          icon: AppIcons.folderOpen,
          title: 'room.no_files'.tr(),
          message: 'room.no_files_hint'.tr(),
        )
      else
        ValueListenableBuilder(
          valueListenable: getIt<RoomActivity>().live,
          builder: (context, live, _) => Column(
            children: [
              for (final (i, f) in state.files.indexed) ...[
                if (i > 0) const AppRowDivider(indent: 70),
                RoomFileRow(
                  key: ValueKey(f.id),
                  file: f,
                  isMine: f.ownerFingerprint == me,
                  transfer: live.where((t) => t.fileId == f.id).firstOrNull,
                  onDownload: () => _download(context, f),
                  onOpen: () => _open(context, f),
                ),
              ],
            ],
          ),
        ),
    ];
    return Column(
      children: [
        AppScreenHeader(
          title: 'room.title'.tr(),
          subtitle: [
            session.remote ? 'room.remote'.tr() : 'room.local'.tr(),
            session.isHost ? 'room.host'.tr() : 'room.member'.tr(),
            'room.n_connected'.tr(
              namedArgs: {'count': '${state.members.length}'},
            ),
          ].join(' · '),
          actions: [
            TextButton(
              onPressed: () => _leave(context),
              style: TextButton.styleFrom(foregroundColor: t.danger),
              child: Text('room.leave'.tr()),
            ),
            const SizedBox(width: 6),
          ],
        ),
        if (state.reconnecting) const _ReconnectingLine(),
        Expanded(
          // An open iPhone Duo: the shared files on one side, the code and
          // who is in the room on the other (split at the fold when it is
          // half open). Phones, iPads and computers: one column, as before.
          child: context.isFoldableOpen
              ? FoldSplit(
                  left: ListView(
                    padding: const EdgeInsets.only(bottom: 120),
                    children: files,
                  ),
                  right: _Side(children: info),
                  flat: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.only(bottom: 120),
                          children: files,
                        ),
                      ),
                      SizedBox(width: 320, child: _Side(children: info)),
                    ],
                  ),
                )
              : AppResponsivePane(
                  maxWidth: 640,
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 120),
                    children: [...info, ...files],
                  ),
                ),
        ),
      ],
    );
  }

  Future<void> _leave(BuildContext context) async {
    final cubit = context.read<RoomCubit>();
    final yes = await showAppConfirm(
      context,
      title: 'room.leave_title'.tr(),
      message: 'room.leave_body'.tr(),
      confirmLabel: 'room.leave'.tr(),
    );
    if (yes) await cubit.leave();
  }

  Future<void> _pick(BuildContext context, {required bool media}) async {
    final paths = media ? await pickMediaPaths() : await pickFilePaths();
    if (paths.isNotEmpty && context.mounted) await _add(context, paths);
  }

  /// An encrypted room's files can't be sealed or opened before a member has
  /// handed this device the room key.
  bool _keyPending(BuildContext context, {RoomFile? file}) {
    if (state.security != RoomSecurity.waitingForKey &&
        !(file?.isSealed ?? false)) {
      return false;
    }
    toast(context, 'room.e2e_waiting'.tr());
    return true;
  }

  Future<void> _add(BuildContext context, List<String> paths) async {
    if (_keyPending(context)) return;
    final cubit = context.read<RoomCubit>();
    for (final path in paths) {
      final file = File(path);
      if (!file.existsSync()) continue;
      final name = file.uri.pathSegments.last;
      try {
        await cubit.addFile(
          file,
          name: name,
          mime: lookupMimeType(name) ?? 'application/octet-stream',
        );
      } on Object catch (e) {
        if (context.mounted) {
          toast(
            context,
            'room.failed_to_add'.tr(
              namedArgs: {'name': name, 'error': describeDownloadError(e)},
            ),
            type: ToastType.error,
          );
        }
      }
    }
  }

  Future<void> _download(BuildContext context, RoomFile f) async {
    if (_keyPending(context, file: f)) return;
    final cubit = context.read<RoomCubit>();
    toast(context, 'room.downloading'.tr(namedArgs: {'name': f.fileName}));
    try {
      await cubit.download(f);
      if (context.mounted) {
        toast(
          context,
          'room.saved'.tr(namedArgs: {'name': f.fileName}),
          type: ToastType.success,
        );
      }
    } on Object catch (e) {
      if (context.mounted) {
        toast(context, describeDownloadError(e), type: ToastType.error);
      }
    }
  }

  /// Tap a file: fetch it to a temp path and open the preview.
  Future<void> _open(BuildContext context, RoomFile f) async {
    if (_keyPending(context, file: f)) return;
    final cubit = context.read<RoomCubit>();
    toast(context, 'room.opening'.tr(namedArgs: {'name': f.fileName}));
    try {
      final file = await cubit.downloadTemp(f);
      if (context.mounted) {
        await showFilePreview(
          context,
          path: file.path,
          name: f.fileName,
          mimeType: f.fileType,
          size: f.size,
        );
      }
    } on Object catch (e) {
      if (context.mounted) {
        toast(context, describeDownloadError(e), type: ToastType.error);
      }
    }
  }
}

/// The code others type to join, big and spaced, with Copy and (for a room
/// on the internet, which a browser can join) a QR; under it, whether the
/// files are end-to-end encrypted.
class _CodeCard extends StatelessWidget {
  const _CodeCard({required this.session, required this.security});

  final RoomSession session;
  final RoomSecurity security;

  /// The browser page that joins this room; only internet rooms have one.
  String? get _webLink =>
      session.remote ? 'https://bishare.app/rooms?code=${session.code}' : null;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final link = _webLink;
    return AppCard(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'room.code_label'.tr(),
            style: AppType.secondary.copyWith(color: t.text2),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: SelectableText(
                  session.code,
                  style: AppType.title.copyWith(
                    color: t.text,
                    letterSpacing: 6,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              AppIconButton(
                icon: AppIcons.copyDuplicate,
                tooltip: 'common.copy'.tr(),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: session.code));
                  if (context.mounted) {
                    toast(
                      context,
                      'room.code_copied'.tr(),
                      type: ToastType.success,
                    );
                  }
                },
              ),
              if (link != null)
                AppIconButton(
                  icon: AppIcons.qrShare,
                  tooltip: 'room.show_qr'.tr(),
                  onPressed: () => showAppSheet<void>(
                    context,
                    icon: AppIcons.qrShare,
                    title: session.code,
                    subtitle: 'room.qr_hint'.tr(),
                    builder: (_) => Center(child: BiShareQr(data: link)),
                  ),
                ),
            ],
          ),
          if (security != RoomSecurity.unknown) ...[
            const SizedBox(height: 10),
            _SecurityLine(security: security),
          ],
        ],
      ),
    );
  }
}

/// Whether the room's files are end-to-end encrypted on this device.
class _SecurityLine extends StatelessWidget {
  const _SecurityLine({required this.security});
  final RoomSecurity security;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final (Widget icon, String text, Color color) = switch (security) {
      RoomSecurity.encrypted => (
        AppSvgIcon(AppIcons.passwordLock, size: 15, color: t.ok),
        'room.e2e_on'.tr(),
        t.ok,
      ),
      RoomSecurity.waitingForKey => (
        SizedBox.square(
          dimension: 13,
          child: CircularProgressIndicator(strokeWidth: 1.8, color: t.text2),
        ),
        'room.e2e_waiting'.tr(),
        t.text2,
      ),
      _ => (
        AppSvgIcon(AppIcons.circleAlert, size: 15, color: t.warn),
        'room.e2e_off'.tr(),
        t.warn,
      ),
    };
    return Row(
      children: [
        icon,
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AppType.secondary.copyWith(
              color: color,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

/// The room can't be reached right now (its host is asleep, or the network
/// is gone); it stays open while the app keeps trying.
class _ReconnectingLine extends StatelessWidget {
  const _ReconnectingLine();

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 13,
            child: CircularProgressIndicator(strokeWidth: 1.8, color: t.warn),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'room.reconnecting'.tr(),
              style: AppType.secondary.copyWith(
                color: t.warn,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Someone in a room, as [RoomPeople] shows them.
class RoomPerson {
  const RoomPerson(this.alias, this.deviceType, {this.here = true});
  final String alias;
  final String deviceType;

  /// A device of a saved room that is away is drawn pale.
  final bool here;
}

/// Who is in the room: a round device icon and the name, side by side, and a
/// plus at the end where more can be added.
class RoomPeople extends StatelessWidget {
  const RoomPeople({super.key, required this.people, this.onAdd});
  final List<RoomPerson> people;
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final add = onAdd;
    return SizedBox(
      height: 76,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        itemCount: people.length + (add == null ? 0 : 1),
        separatorBuilder: (_, _) => const SizedBox(width: 12),
        itemBuilder: (context, i) {
          if (i == people.length) {
            return _circle(
              context,
              icon: AppIcons.inviteUser,
              label: 'room.add_short'.tr(),
              glyph: t.text2,
              fill: t.sunken,
              onTap: add,
            );
          }
          final p = people[i];
          return Semantics(
            // Said, not only shown by the colour.
            value: p.here ? null : 'room.saved_away'.tr(),
            child: _circle(
              context,
              icon: iconForDevice(p.deviceType),
              label: p.alias,
              glyph: p.here ? t.accent : t.text3,
              fill: p.here ? t.accentSoft : t.sunken,
            ),
          );
        },
      ),
    );
  }

  static Widget _circle(
    BuildContext context, {
    required String icon,
    required String label,
    required Color glyph,
    required Color fill,
    VoidCallback? onTap,
  }) {
    final item = SizedBox(
      width: 64,
      child: Column(
        children: [
          Material(
            color: fill,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: SizedBox.square(
                dimension: 48,
                child: Center(child: AppSvgIcon(icon, size: 21, color: glyph)),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: AppType.small.copyWith(color: context.tokens.text),
          ),
        ],
      ),
    );
    if (onTap == null) return item;
    // The word under the circle is part of the button.
    return MergeSemantics(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: onTap,
        child: item,
      ),
    );
  }
}

/// Adding photos, or any files.
class RoomPickButtons extends StatelessWidget {
  const RoomPickButtons({super.key, required this.onPick});
  final void Function(bool media) onPick;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
    child: Row(
      children: [
        Expanded(
          child: AppButton(
            label: 'room.photos'.tr(),
            icon: AppIcons.image,
            variant: AppButtonVariant.secondary,
            onPressed: () => onPick(true),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: AppButton(
            label: 'room.files'.tr(),
            icon: AppIcons.folder,
            variant: AppButtonVariant.secondary,
            onPressed: () => onPick(false),
          ),
        ),
      ],
    ),
  );
}

/// What is being added to the room: our own files with how far they are, or
/// what another member is adding.
class _Uploads extends StatelessWidget {
  const _Uploads({required this.state});
  final RoomState state;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: getIt<RoomActivity>().live,
    builder: (context, live, _) {
      final listed = {for (final f in state.files) f.id};
      final other = state.uploadingLabel;
      return Column(
        children: [
          for (final t in live)
            // On its way into the room; a listed file shows it in its row.
            if (t.sending && t.alias.isEmpty && !listed.contains(t.fileId))
              _line(
                context,
                t.name,
                value: t.total == 0 ? null : t.done / t.total,
              ),
          if (other != null) _line(context, other),
        ],
      );
    },
  );

  static Widget _line(BuildContext context, String label, {double? value}) {
    final t = context.tokens;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(
              value: value,
              strokeWidth: 2,
              color: t.accent,
              backgroundColor: value == null ? null : t.line,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'room.uploading'.tr(namedArgs: {'label': label}),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.secondary.copyWith(color: t.text2),
            ),
          ),
        ],
      ),
    );
  }
}

/// The room's side on an open iPhone Duo: the code and the members.
class _Side extends StatelessWidget {
  const _Side({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.surface,
        border: BorderDirectional(start: BorderSide(color: t.line)),
      ),
      child: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: children,
      ),
    );
  }
}
