import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/ui/app_showcase.dart';
import '../../../../core/ui/app_ui.dart';
import '../../domain/saved_room.dart';
import '../room_cubit.dart';
import '../saved_rooms_cubit.dart';
import 'how_it_works.dart';
import 'saved_room_sheets.dart';

/// Opens the page of a saved room.
void openSavedRoom(BuildContext context, String tag) =>
    unawaited(context.push('/room/$tag'));

/// The Rooms lobby (redesign-plan.md 7.1): start a room over the internet
/// or on this Wi-Fi, or join one by typing its four-letter code right here.
/// Rooms the user keeps come first, with who is in them now.
/// "How it works" opens in a sheet; a failed create or join says so above
/// the choices.
class Lobby extends StatefulWidget {
  const Lobby({super.key, required this.state});
  final RoomState state;

  @override
  State<Lobby> createState() => _LobbyState();
}

class _LobbyState extends State<Lobby> {
  final TextEditingController _code = TextEditingController();

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  void _join(String code) {
    if (code.trim().length < 4) return;
    FocusScope.of(context).unfocus();
    context.read<RoomCubit>().joinRoom(code);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final cubit = context.read<RoomCubit>();
    final failed =
        widget.state.status == RoomStatus.error &&
        widget.state.error.isNotEmpty;
    final start = <Widget>[
      if (failed)
        Container(
          margin: const EdgeInsets.fromLTRB(14, 4, 14, 8),
          padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: t.danger.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              AppSvgIcon(AppIcons.circleAlert, size: 18, color: t.danger),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  widget.state.error,
                  style: AppType.secondary.copyWith(color: t.danger),
                ),
              ),
            ],
          ),
        ),
      BlocBuilder<SavedRoomsCubit, List<SavedRoomView>>(
        builder: (context, rooms) => rooms.isEmpty
            ? const SizedBox.shrink()
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AppSectionHeader('room.saved_rooms'.tr()),
                  for (final (i, room) in rooms.indexed) ...[
                    if (i > 0) const AppRowDivider(indent: 70),
                    AppChoiceRow(
                      icon: AppIcons.teamGroup,
                      title: room.name,
                      subtitle: [
                        savedRoomStatus(room),
                        if (room.expiresAt case final at?)
                          roomExpiryText(context, at),
                      ].join(' · '),
                      subtitleColor: room.active ? t.ok : null,
                      onTap: () => openSavedRoom(context, room.tag),
                    ),
                  ],
                  const SizedBox(height: 12),
                ],
              ),
      ),
      AppSectionHeader('room.start_room'.tr()),
      AppShowcase(
        showcaseKey: ShowcaseKeys.roomCreate,
        title: 'showcase.room_create_title'.tr(),
        description: 'showcase.room_create_body'.tr(),
        targetRadius: 16,
        child: Column(
          children: [
            AppChoiceRow(
              icon: AppIcons.globePublic,
              title: 'room.remote_room'.tr(),
              subtitle: 'room.remote_desc'.tr(),
              onTap: () => cubit.createRoom(local: false),
            ),
            const AppRowDivider(indent: 70),
            AppChoiceRow(
              icon: AppIcons.wifi,
              title: 'room.local_room'.tr(),
              subtitle: 'room.local_desc'.tr(),
              onTap: () => cubit.createRoom(local: true),
            ),
            const AppRowDivider(indent: 70),
            AppChoiceRow(
              icon: AppIcons.starFavorite,
              title: 'room.saved_room'.tr(),
              subtitle: 'room.saved_desc'.tr(),
              onTap: () async {
                final tag = await showNewSavedRoom(context);
                if (tag != null && context.mounted) openSavedRoom(context, tag);
              },
            ),
          ],
        ),
      ),
    ];
    final join = <Widget>[
      AppSectionHeader('room.join_with_code'.tr()),
      AppShowcase(
        showcaseKey: ShowcaseKeys.roomJoin,
        title: 'showcase.room_join_title'.tr(),
        description: 'showcase.room_join_body'.tr(),
        targetRadius: 14,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 14, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppCodeBoxes(
                controller: _code,
                length: 4,
                onComplete: _join,
                // The page of the room just joined opens over the lobby: no
                // keyboard there.
                autofocus: widget.state.joined == null,
              ),
              const SizedBox(height: 12),
              ListenableBuilder(
                listenable: _code,
                builder: (context, _) => AppButton(
                  label: 'room.join_room'.tr(),
                  icon: AppIcons.logIn,
                  size: AppButtonSize.large,
                  fullWidth: true,
                  disabled: _code.text.trim().length < 4,
                  onPressed: () => _join(_code.text),
                ),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 20),
      AppValueRow(
        icon: AppIcons.teamGroup,
        title: 'room.how_it_works'.tr(),
        onTap: () => showHowItWorks(context),
      ),
    ];
    return Column(
      children: [
        AppScreenHeader(
          title: 'room.title'.tr(),
          subtitle: 'room.subtitle'.tr(),
        ),
        Expanded(
          // An open iPhone Duo: starting a room on one side, joining one on
          // the other (split at the fold when half open). Elsewhere one
          // column, as before.
          child: context.isFoldableOpen
              ? FoldSplit(
                  left: ListView(
                    padding: const EdgeInsets.only(bottom: 24),
                    children: start,
                  ),
                  right: ListView(
                    padding: const EdgeInsets.only(bottom: 24),
                    children: join,
                  ),
                  flat: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.only(bottom: 24),
                          children: start,
                        ),
                      ),
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.only(bottom: 24),
                          children: join,
                        ),
                      ),
                    ],
                  ),
                )
              : AppResponsivePane(
                  maxWidth: 560,
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 120),
                    children: [...start, const SizedBox(height: 12), ...join],
                  ),
                ),
        ),
      ],
    );
  }
}
