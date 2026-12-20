import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Where the keys of saved rooms are kept, by room tag: never in the database.
abstract interface class SavedRoomKeyStore {
  Future<Uint8List?> read(String tag);
  Future<void> write(String tag, Uint8List key);
  Future<void> delete(String tag);
}

/// The system's keychain or keystore. Where there is none (a Linux desktop
/// without a keyring, an ad-hoc signed macOS build) the app's preferences, as
/// `DeviceIdentity` does with its own key.
class SecureSavedRoomKeyStore implements SavedRoomKeyStore {
  SecureSavedRoomKeyStore(this._secure, this._prefs);

  final FlutterSecureStorage _secure;
  final SharedPreferences _prefs;

  static String _name(String tag) => 'savedRoomKey.$tag';

  @override
  Future<Uint8List?> read(String tag) async {
    String? stored;
    try {
      stored = await _secure.read(key: _name(tag));
    } on Object {
      // No keychain: the preferences below.
    }
    stored ??= _prefs.getString(_name(tag));
    if (stored == null) return null;
    try {
      final key = base64.decode(stored);
      return key.length == 32 ? key : null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> write(String tag, Uint8List key) async {
    final encoded = base64.encode(key);
    try {
      await _secure.write(key: _name(tag), value: encoded);
    } on Object {
      await _prefs.setString(_name(tag), encoded);
    }
  }

  @override
  Future<void> delete(String tag) async {
    try {
      await _secure.delete(key: _name(tag));
    } on Object {
      // It was never there.
    }
    await _prefs.remove(_name(tag));
  }
}
