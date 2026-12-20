import 'dart:io';

import 'package:flutter/services.dart';

/// Reading a file the user chose, also after BIShare was closed and opened
/// again. Only the macOS sandbox stands in the way of that: there a bookmark
/// made while the file is open gives access back, even when the file was
/// moved or renamed.
class FileAccess {
  const FileAccess();

  static const _channel = MethodChannel('app.bishare/folder');

  /// What to keep for [reopen]; null where the path alone is enough.
  Future<String?> remember(String path) => _call('bookmark', {'path': path});

  /// The path of the file now, readable until the app closes. Null when it is
  /// gone or access was taken away.
  Future<String?> reopen(String bookmark) =>
      _call('openBookmark', {'bookmark': bookmark});

  static Future<String?> _call(String method, Map<String, String> args) async {
    if (!Platform.isMacOS) return null;
    try {
      return await _channel.invokeMethod<String>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
