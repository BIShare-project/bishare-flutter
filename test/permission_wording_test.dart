import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// App Review guideline 5.1.1(iv): a screen shown before a system permission
/// prompt may explain, but its button must not say "Allow" ("Continue" or
/// "Next" instead), and the screen must not push the user to allow. Apple
/// rejected 2.10.0 (300) for the "Allow access" button over the photo grid.
void main() {
  final files = Directory('assets/translations')
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.json'))
      .toList();

  Map<String, dynamic> read(File f) =>
      jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;

  test('the buttons before a permission prompt say Continue, in every '
      'language', () {
    expect(files, hasLength(13));
    for (final f in files) {
      final d = read(f);
      final cont = (d['onboarding'] as Map)['perm_continue'];
      expect((d['compose'] as Map)['allow'], cont, reason: f.path);
      expect((d['vault'] as Map)['backup_allow'], cont, reason: f.path);
    }
  });

  test('the text before the photo prompt explains, it does not tell the '
      'user to allow', () {
    final en = read(File('assets/translations/en.json'));
    final compose = en['compose'] as Map;
    final vault = en['vault'] as Map;
    for (final s in [
      compose['access_title'],
      compose['access_body_photo'],
      compose['access_body_video'],
      vault['backup_access_title'],
    ]) {
      expect(s, isNot(contains('Allow')));
    }
  });
}
