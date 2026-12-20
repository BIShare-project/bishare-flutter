import 'dart:io';
import 'dart:typed_data';

import '../constants/protocol.dart';
import '../rust/rust_facade.dart';

/// A file on the wire as a run of AES-256-GCM frames, the framing of a direct
/// send: `u32 length ‖ nonce(12) ‖ ciphertext ‖ tag(16)`, one frame per 1 MB,
/// where the nonce is a random base XOR the frame's index. Frames cannot be
/// reordered, dropped or repeated unnoticed. Frame 0 is a head of the
/// caller's; a head that says how much follows also exposes a cut end.
abstract final class SealedFrames {
  static const block = 1024 * 1024;
  static const _overhead = 4 + BIShareCrypto.gcmOverheadPerChunk;

  /// The bytes [seal] produces for a head of [head] and [rest] bytes of file.
  static int lengthOf(int head, int rest) =>
      _overhead + head + rest + (rest + block - 1) ~/ block * _overhead;

  /// [head], then [file] from [start] to [end]. The next frame is read and
  /// sealed while the last one is being sent.
  static Stream<List<int>> seal({
    required Uint8List key,
    required Uint8List head,
    required File file,
    required int start,
    required int end,
  }) async* {
    final nonce = Rust.generateBaseNonce();
    final raf = await file.open();
    Future<Uint8List?>? next;
    try {
      await raf.setPosition(start);
      yield await _frame(head, key, 0, nonce);
      var at = start;
      Future<Uint8List?> produce(int index) async {
        if (at >= end) return null;
        final want = end - at < block ? end - at : block;
        final plain = Uint8List(want);
        var have = 0;
        while (have < want) {
          final n = await raf.readInto(plain, have);
          if (n == 0) throw const FileSystemException('the file got shorter');
          have += n;
        }
        at += want;
        return _frame(plain, key, index, nonce);
      }

      var index = 1;
      next = produce(index);
      while (true) {
        final frame = await next;
        if (frame == null) break;
        next = produce(++index)..ignore();
        yield frame;
      }
    } finally {
      // The reader may have left in the middle: no read may be under way
      // when the file is closed.
      try {
        await next;
      } on Object {
        // reported above, or nobody is left to hear it
      }
      await raf.close();
    }
  }

  static Future<Uint8List> _frame(
    Uint8List plain,
    Uint8List key,
    int index,
    List<int> nonce,
  ) async {
    final sealed = await Rust.encryptChunk(plain, key, index, nonce);
    if (sealed == null) throw const FormatException('sealing failed');
    final out = Uint8List(4 + sealed.length);
    ByteData.sublistView(out).setUint32(0, sealed.length);
    out.setRange(4, out.length, sealed);
    return out;
  }

  /// The plain frames of [body], in order. A [FormatException] when one was
  /// not sealed with [key], was changed, or is out of its place.
  static Stream<Uint8List> open(Stream<List<int>> body, Uint8List key) async* {
    const most = block + BIShareCrypto.gcmOverheadPerChunk;
    var buffer = Uint8List(2 * (4 + most));
    var from = 0;
    var to = 0;
    var index = 0;
    Uint8List? nonce;
    await for (final part in body) {
      if (to + part.length > buffer.length) {
        final held = to - from;
        final target = held + part.length > buffer.length
            ? Uint8List(held + part.length)
            : buffer;
        target.setRange(0, held, buffer, from);
        buffer = target;
        from = 0;
        to = held;
      }
      buffer.setRange(to, to + part.length, part);
      to += part.length;
      while (to - from >= 4) {
        final length = ByteData.sublistView(buffer, from).getUint32(0);
        if (length < BIShareCrypto.gcmOverheadPerChunk || length > most) {
          throw const FormatException('not a frame');
        }
        if (to - from - 4 < length) break;
        final sealed = Uint8List.sublistView(
          buffer,
          from + 4,
          from + 4 + length,
        );
        nonce ??= Uint8List.fromList(
          sealed.sublist(0, BIShareCrypto.gcmNonceSize),
        );
        final plain = await Rust.decryptChunk(sealed, key, index, nonce);
        if (plain == null) throw const FormatException('a frame does not open');
        from += 4 + length;
        index++;
        yield plain;
      }
    }
    if (from != to) throw const FormatException('cut inside a frame');
  }
}
