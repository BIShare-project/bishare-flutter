import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../../../core/ui/app_ui.dart';
import '../../data/room_activity.dart';
import '../../domain/room_models.dart';

/// A shared file of the room, a flat row like the Inbox's: its picture or
/// kind, name, size and who shared it; Download, or a check on one's own.
/// While it is on its way: how far, and Stop where it can be stopped.
class RoomFileRow extends StatelessWidget {
  const RoomFileRow({
    super.key,
    required this.file,
    required this.isMine,
    required this.onDownload,
    required this.onOpen,
    this.transfer,
    this.onStop,
    this.onMore,
    this.away = false,
  });

  final RoomFile file;
  final bool isMine;
  final VoidCallback onDownload;

  /// Tap the row to preview the file.
  final VoidCallback onOpen;

  /// The file on its way right now.
  final RoomTransfer? transfer;
  final VoidCallback? onStop;

  /// What can be done with one's own file, behind a menu button.
  final VoidCallback? onMore;

  /// Its device is not here, so it cannot be fetched.
  final bool away;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final thumb = file.thumbnailBytes;
    final moving = transfer;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        // Already on its way here: one fetch is enough.
        onTap: moving != null && !isMine
            ? null
            : () {
                tapHaptic();
                onOpen();
              },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 64),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 4, 8),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(11),
                  child: thumb != null
                      ? Image.memory(
                          thumb,
                          width: 44,
                          height: 44,
                          fit: BoxFit.cover,
                        )
                      : Container(
                          width: 44,
                          height: 44,
                          alignment: Alignment.center,
                          color: t.sunken,
                          child: AppSvgIcon(
                            fileIcon(file.fileType),
                            size: 22,
                            color: t.text2,
                          ),
                        ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        // Encrypted and not opened yet: the wire name is a
                        // placeholder.
                        file.isSealed
                            ? 'room.encrypted_file'.tr()
                            : file.fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.row.copyWith(color: t.text),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        moving != null
                            ? 'vault.uploads_bytes'.tr(
                                namedArgs: {
                                  'done': formatBytes(moving.done),
                                  'total': formatBytes(moving.total),
                                },
                              )
                            : away
                            ? 'room.saved_file_away'.tr(
                                namedArgs: {'device': file.ownerAlias},
                              )
                            : '${formatBytes(file.size)} · ${file.ownerAlias}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.secondary.copyWith(
                          color: t.text2,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      if (moving != null) ...[
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: LinearProgressIndicator(
                            value: moving.total == 0
                                ? null
                                : moving.done / moving.total,
                            minHeight: 3,
                            backgroundColor: t.line,
                            color: t.accent,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (moving != null && !isMine)
                  onStop == null
                      ? const SizedBox(width: 12)
                      : AppIconButton(
                          icon: AppIcons.close,
                          tooltip: 'room.saved_stop'.tr(),
                          onPressed: onStop!,
                        )
                else if (isMine && onMore != null)
                  AppIconButton(
                    icon: AppIcons.moreMenu,
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).moreButtonTooltip,
                    onPressed: onMore!,
                  )
                else if (isMine)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Semantics(
                      label: 'room.yours'.tr(),
                      child: AppSvgIcon(AppIcons.check, size: 20, color: t.ok),
                    ),
                  )
                else
                  AppIconButton(
                    icon: AppIcons.downloadFile,
                    tooltip: 'vault.download'.tr(),
                    color: away ? t.text3 : null,
                    onPressed: onDownload,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
