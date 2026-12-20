import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../../core/ui/app_ui.dart';
import '../../data/saved_room_pairing.dart';
import '../../domain/saved_room.dart';
import '../saved_rooms_cubit.dart';
import 'pairing_number.dart';

/// When a room deletes itself, in the user's words: the time alone today, with
/// the date on another day.
String roomExpiryText(BuildContext context, DateTime at) {
  final locale = Localizations.localeOf(context).toLanguageTag();
  final now = DateTime.now();
  final today =
      at.year == now.year && at.month == now.month && at.day == now.day;
  return 'room.auto_delete_at'.tr(
    namedArgs: {
      'when': today
          ? DateFormat.jm(locale).format(at)
          : DateFormat.MMMd(locale).add_jm().format(at),
    },
  );
}

/// Where a saved room stands: who is here, or that it waits.
String savedRoomStatus(SavedRoomView room) => room.active
    ? [
        'room.saved_active'.tr(),
        for (final m in room.members)
          if (m.present) m.alias,
      ].join(' · ')
    : room.members.isEmpty
    ? 'room.saved_alone'.tr()
    : 'room.saved_waiting'.tr();

/// Asks for the name of a new room and whether it deletes itself. Returns the
/// new room's tag, or null when cancelled.
Future<String?> showNewSavedRoom(BuildContext context) {
  final cubit = context.read<SavedRoomsCubit>();
  final name = TextEditingController();
  return showAppSheet<String>(
    context,
    title: 'room.saved_new'.tr(),
    subtitle: 'room.saved_desc'.tr(),
    builder: (ctx) => _NewRoom(name: name, cubit: cubit),
  ).whenComplete(() => disposeAfterSheet(name));
}

class _NewRoom extends StatefulWidget {
  const _NewRoom({required this.name, required this.cubit});
  final TextEditingController name;
  final SavedRoomsCubit cubit;

  @override
  State<_NewRoom> createState() => _NewRoomState();
}

class _NewRoomState extends State<_NewRoom> {
  DateTime? _expires;
  bool _busy = false;

  Future<void> _create() async {
    if (_busy || widget.name.text.trim().isEmpty) return;
    setState(() => _busy = true);
    try {
      final tag = await widget.cubit.create(
        widget.name.text,
        expiresAt: _expires,
      );
      if (mounted) Navigator.pop(context, tag);
    } on Object {
      if (!mounted) return;
      setState(() => _busy = false);
      toast(context, 'room.error_create'.tr(), type: ToastType.error);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      AppTextField(
        controller: widget.name,
        hint: 'room.saved_name_hint'.tr(),
        autofocus: true,
        maxLength: 40,
        textCapitalization: TextCapitalization.sentences,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _create(),
      ),
      const SizedBox(height: 4),
      AppSheetAction(
        icon: AppIcons.expiryTimer,
        label: 'room.auto_delete'.tr(),
        subtitle: _expires == null
            ? 'room.auto_delete_never'.tr()
            : roomExpiryText(context, _expires!),
        onTap: () async {
          final picked = await showRoomExpiry(context, _expires);
          if (picked != null && mounted) setState(() => _expires = picked.at);
        },
      ),
      const SizedBox(height: 14),
      ListenableBuilder(
        listenable: widget.name,
        builder: (context, _) => AppButton(
          label: 'room.saved_create'.tr(),
          size: AppButtonSize.large,
          fullWidth: true,
          loading: _busy,
          disabled: widget.name.text.trim().isEmpty,
          onPressed: _create,
        ),
      ),
    ],
  );
}

/// Asks when a room deletes itself. Null when cancelled; `at` is null for
/// never.
Future<({DateTime? at})?> showRoomExpiry(
  BuildContext context,
  DateTime? current,
) => showAppSheet<({DateTime? at})>(
  context,
  title: 'room.auto_delete'.tr(),
  subtitle: 'room.auto_delete_note'.tr(),
  builder: (ctx) {
    void choose(DateTime? at) => Navigator.pop(ctx, (at: at));
    final now = DateTime.now();
    return AppSheetGroup(
      first: true,
      indent: 4,
      children: [
        AppSheetAction(
          label: 'room.auto_delete_never'.tr(),
          selected: current == null,
          onTap: () => choose(null),
        ),
        AppSheetAction(
          label: 'room.auto_delete_1h'.tr(),
          onTap: () => choose(now.add(const Duration(hours: 1))),
        ),
        AppSheetAction(
          label: 'room.auto_delete_4h'.tr(),
          onTap: () => choose(now.add(const Duration(hours: 4))),
        ),
        AppSheetAction(
          label: 'room.auto_delete_today'.tr(),
          onTap: () => choose(DateTime(now.year, now.month, now.day + 1)),
        ),
        AppSheetAction(
          label: 'room.auto_delete_pick'.tr(),
          subtitle: current == null ? null : roomExpiryText(ctx, current),
          selected: current != null,
          onTap: () async {
            final at = await _pickTime(ctx, current);
            if (at != null && ctx.mounted) choose(at);
          },
        ),
      ],
    );
  },
);

Future<DateTime?> _pickTime(BuildContext context, DateTime? current) async {
  final now = DateTime.now();
  final start = current ?? now.add(const Duration(hours: 2));
  final day = await showDatePicker(
    context: context,
    initialDate: start,
    firstDate: now,
    lastDate: now.add(const Duration(days: 365)),
  );
  if (day == null || !context.mounted) return null;
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay.fromDateTime(start),
  );
  if (time == null) return null;
  final at = DateTime(day.year, day.month, day.day, time.hour, time.minute);
  if (at.isAfter(DateTime.now())) return at;
  if (context.mounted) {
    toast(context, 'room.auto_delete_past'.tr(), type: ToastType.error);
  }
  return null;
}

/// Asks for a new name.
Future<void> showRenameRoom(BuildContext context, SavedRoomView room) async {
  final cubit = context.read<SavedRoomsCubit>();
  final name = TextEditingController(text: room.name)
    ..selection = TextSelection(baseOffset: 0, extentOffset: room.name.length);
  final done = await showAppSheet<String>(
    context,
    title: 'room.saved_rename'.tr(),
    builder: (ctx) {
      void save() {
        if (name.text.trim().isNotEmpty) Navigator.pop(ctx, name.text);
      }

      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppTextField(
            controller: name,
            autofocus: true,
            maxLength: 40,
            textCapitalization: TextCapitalization.sentences,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => save(),
          ),
          const SizedBox(height: 12),
          AppButton(
            label: 'room.saved_rename'.tr(),
            size: AppButtonSize.large,
            onPressed: save,
          ),
        ],
      );
    },
  ).whenComplete(() => disposeAfterSheet(name));
  if (done != null) await cubit.rename(room.tag, done);
}

/// Shows the code another device types to ask for this room, and the devices
/// asking. The code works only while this is open.
Future<void> showAddDevices(BuildContext context, String tag) async {
  final cubit = context.read<SavedRoomsCubit>();
  final before = {
    for (final m in cubit.byTag(tag)?.members ?? const <SavedRoomDevice>[])
      m.fingerprint,
  };
  final code = cubit.openForJoining(tag);
  try {
    await showAppSheet<void>(
      context,
      title: 'room.add_devices'.tr(),
      subtitle: 'room.add_devices_body'.tr(),
      builder: (_) => BlocBuilder<SavedRoomsCubit, List<SavedRoomView>>(
        bloc: cubit,
        builder: (_, _) => AddDevices(
          code: code,
          requests: cubit.requests,
          joined: [
            for (final m
                in cubit.byTag(tag)?.members ?? const <SavedRoomDevice>[])
              if (!before.contains(m.fingerprint)) m.alias,
          ],
        ),
      ),
    );
  } finally {
    cubit.closeForJoining();
  }
}

class AddDevices extends StatelessWidget {
  const AddDevices({
    super.key,
    required this.code,
    required this.requests,
    this.joined = const [],
  });

  final String code;
  final ValueListenable<List<JoinRequest>> requests;

  /// The names of those who came in since this was opened.
  final List<String> joined;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          code,
          semanticsLabel: code.split('').join(' '),
          textAlign: TextAlign.center,
          textDirection: TextDirection.ltr,
          style: AppType.title.copyWith(
            fontSize: 44,
            color: t.text,
            letterSpacing: 10,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 14),
        for (final alias in joined)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                AppSvgIcon(AppIcons.check, size: 18, color: t.ok),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'room.add_devices_joined'.tr(namedArgs: {'device': alias}),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.row.copyWith(color: t.text),
                  ),
                ),
              ],
            ),
          ),
        ValueListenableBuilder(
          valueListenable: requests,
          builder: (context, asking, _) => asking.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: t.accent,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          'room.add_devices_wait'.tr(),
                          style: AppType.secondary.copyWith(color: t.text2),
                        ),
                      ),
                    ],
                  ),
                )
              : Column(children: [for (final r in asking) _Asking(request: r)]),
        ),
      ],
    );
  }
}

/// One device asking: who, its number, and the decision.
class _Asking extends StatelessWidget {
  const _Asking({required this.request});
  final JoinRequest request;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(height: 25, thickness: 1, color: t.line),
        Row(
          children: [
            AppSvgIcon(
              iconForDevice(request.deviceType),
              size: 22,
              color: t.text2,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                request.alias,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.rowStrong.copyWith(color: t.text),
              ),
            ),
            const SizedBox(width: 12),
            PairingNumber(request.number),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'room.add_devices_ask'.tr(namedArgs: {'device': request.alias}),
          style: AppType.secondary.copyWith(color: t.text2),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: AppButton(
                label: 'room.deny'.tr(),
                variant: AppButtonVariant.secondary,
                onPressed: request.deny,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: AppButton(
                label: 'room.allow'.tr(),
                onPressed: request.allow,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
