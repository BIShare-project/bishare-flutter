import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/ui/app_ui.dart';
import 'room_cubit.dart';
import 'widgets/asking_view.dart';
import 'widgets/connecting_view.dart';
import 'widgets/in_room.dart';
import 'widgets/lobby.dart';

/// Transfer Rooms — a shared space where everyone can drop files and download
/// each other's. Ports the native `RoomView`: a lobby to create/join, then an
/// in-room view with live members + a shared-files list.
class RoomPage extends StatelessWidget {
  const RoomPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.tokens.bg,
      body: SafeArea(
        child: BlocConsumer<RoomCubit, RoomState>(
          // The code is a browser-hosted (WebRTC) room the app can't join
          // without a TURN relay — explain it in a sheet rather than fail.
          listenWhen: (prev, curr) =>
              curr.webRoomHint && !prev.webRoomHint || curr.joined != null,
          listener: (context, state) {
            if (state.joined case final tag?) {
              openSavedRoom(context, tag);
              return;
            }
            final cubit = context.read<RoomCubit>();
            showAppSheet<void>(
              context,
              title: 'room.web_room_title'.tr(),
              subtitle: 'room.web_room_body'.tr(),
              builder: (ctx) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AppButton(
                    label: 'room.web_room_open'.tr(),
                    icon: AppIcons.externalLink,
                    size: AppButtonSize.large,
                    onPressed: () {
                      final code = state.webRoomCode ?? '';
                      launchUrl(
                        Uri.parse(
                          'https://bishare.app/rooms?code=$code&mode=local',
                        ),
                        mode: LaunchMode.externalApplication,
                      );
                      Navigator.pop(ctx);
                    },
                  ),
                  const SizedBox(height: 8),
                  AppButton(
                    label: 'room.web_room_ok'.tr(),
                    variant: AppButtonVariant.secondary,
                    size: AppButtonSize.large,
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ).then((_) => cubit.dismissWebRoomHint());
          },
          builder: (context, state) => switch (state.status) {
            RoomStatus.inRoom => InRoom(state: state),
            RoomStatus.connecting => ConnectingView(
              label: state.connectingLabel,
            ),
            RoomStatus.asking => AskingView(
              asking: state.asking!,
              onCancel: context.read<RoomCubit>().stopAsking,
            ),
            RoomStatus.lobby || RoomStatus.error => Lobby(state: state),
          },
        ),
      ),
    );
  }
}
