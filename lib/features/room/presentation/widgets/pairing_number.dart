import 'package:flutter/material.dart';

import '../../../../core/ui/app_ui.dart';

/// The six digits two devices show to prove they talk to each other, in two
/// groups of three. Read digit by digit by screen readers, and never reversed
/// in a right-to-left language.
class PairingNumber extends StatelessWidget {
  const PairingNumber(this.number, {super.key, this.large = false});

  final String number;
  final bool large;

  @override
  Widget build(BuildContext context) => Text(
    '${number.substring(0, 3)} ${number.substring(3)}',
    semanticsLabel: number.split('').join(' '),
    textDirection: TextDirection.ltr,
    style: (large ? AppType.title : AppType.rowStrong).copyWith(
      fontSize: large ? 40 : 20,
      color: context.tokens.text,
      letterSpacing: large ? 3 : 1.5,
      fontFeatures: const [FontFeature.tabularFigures()],
    ),
  );
}
