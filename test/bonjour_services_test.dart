import 'dart:io';

import 'package:bishare/core/constants/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

/// Apple systems refuse to announce or look for a Bonjour service that the
/// app's Info.plist does not name (error -65555, NoAuth). Nothing crashes: a
/// room on the Wi-Fi is simply never found.
void main() {
  for (final platform in ['ios', 'macos']) {
    test('$platform names every Bonjour service the app uses', () {
      final plist = File('$platform/Runner/Info.plist').readAsStringSync();
      final list = RegExp(
        r'<key>NSBonjourServices</key>\s*<array>(.*?)</array>',
        dotAll: true,
      ).firstMatch(plist)!.group(1)!;
      expect(list, contains('<string>${BIShareService.discovery}</string>'));
      expect(list, contains('<string>${BIShareService.room}</string>'));
    });
  }
}
