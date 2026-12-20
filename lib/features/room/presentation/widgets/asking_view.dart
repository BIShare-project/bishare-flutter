import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../../../core/ui/app_ui.dart';
import '../../data/saved_room_pairing.dart';
import 'pairing_number.dart';

/// Waiting to be let into a saved room: the number that the other device shows
/// too, so the person there knows it is this one asking.
class AskingView extends StatelessWidget {
  const AskingView({super.key, required this.asking, required this.onCancel});

  final PendingJoin asking;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final device = {'device': asking.alias};
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'room.asking_title'.tr(namedArgs: device),
                textAlign: TextAlign.center,
                style: AppType.sheetTitle.copyWith(color: t.text),
              ),
              const SizedBox(height: 18),
              PairingNumber(asking.number, large: true),
              const SizedBox(height: 18),
              Text(
                'room.asking_body'.tr(namedArgs: device),
                textAlign: TextAlign.center,
                style: AppType.body.copyWith(color: t.text2),
              ),
              const SizedBox(height: 24),
              SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  color: t.accent,
                ),
              ),
              const SizedBox(height: 24),
              AppButton(
                label: 'common.cancel'.tr(),
                variant: AppButtonVariant.secondary,
                onPressed: onCancel,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
