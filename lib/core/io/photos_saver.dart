import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';

/// Saving to the iPhone/iPad Photos library, the same way for every part of
/// the app (received files in the Inbox, files from the Drive), so a photo
/// comes back exactly as it left:
///
/// - the file itself, untouched (EXIF, GPS, camera data inside it);
/// - its own file name in Photos ("IMG_4821.HEIC"), not one Photos makes up;
/// - a Live Photo's photo and motion as ONE Live Photo, with motion and sound;
/// - for formats that carry no capture date (screenshots as PNG, GIF, WebP,
///   BMP), the file's own date, instead of the moment it was saved.
///
/// Android does not come here: the gallery indexes the file where it lies
/// (`AndroidDownloadsPath.scanMedia`), which keeps name and date as they are.
abstract final class PhotosSaver {
  /// Image formats with no capture date inside: Photos would date them "now"
  /// without one given. Everything else (JPEG, HEIC, camera RAW, videos)
  /// carries its own, which Photos reads and which must win.
  static const _undated = {'png', 'gif', 'webp', 'bmp'};

  /// The date to hand Photos for [name] with modification time [mtimeMs]:
  /// null when the file carries its own.
  @visibleForTesting
  static DateTime? creationDateFor(String name, int? mtimeMs) {
    if (mtimeMs == null || mtimeMs <= 0) return null;
    final ext = p.extension(name).replaceFirst('.', '').toLowerCase();
    if (!_undated.contains(ext)) return null;
    return DateTime.fromMillisecondsSinceEpoch(mtimeMs);
  }

  /// [file] into Photos under [name]. Throws when Photos refuses it.
  static Future<void> save(
    File file, {
    required String name,
    required bool video,
    int? mtimeMs,
  }) async {
    final date = creationDateFor(name, mtimeMs);
    try {
      if (video) {
        await PhotoManager.editor.saveVideo(
          file,
          title: name,
          creationDate: date,
        );
      } else {
        await PhotoManager.editor.saveImageWithPath(
          file.path,
          title: name,
          creationDate: date,
        );
      }
    } on PlatformException {
      rethrow;
    } on ArgumentError {
      rethrow;
    } on Object catch (e) {
      // Saved, but with add-only access the new asset cannot be read back.
      debugPrint('[photos] saved $name (no read-back: $e)');
    }
  }

  /// [image] and [video] as one Live Photo. False when Photos refused the
  /// pair (the caller then saves the photo alone).
  static Future<bool> saveLive({
    required File image,
    required File video,
    required String name,
  }) async {
    try {
      await PhotoManager.editor.darwin.saveLivePhoto(
        imageFile: image,
        videoFile: video,
        // Without the extension, as photo_manager asks: Photos adds each
        // resource's own (IMG_4821.HEIC + IMG_4821.MOV).
        title: p.basenameWithoutExtension(name),
      );
      debugPrint('[photos] Live Photo saved: $name');
      return true;
    } on PlatformException catch (e) {
      debugPrint('[photos] Live Photo save failed: ${e.code} ${e.message}');
      return false;
    } on ArgumentError catch (e) {
      debugPrint('[photos] Live Photo save failed: $e');
      return false;
    } on Object catch (e) {
      // Saved, but with add-only access the new asset cannot be read back.
      debugPrint('[photos] Live Photo saved (no read-back: $e)');
      return true;
    }
  }
}
