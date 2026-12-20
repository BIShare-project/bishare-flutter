import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

/// A file of a room on its way, in either direction.
@immutable
class RoomTransfer {
  const RoomTransfer({
    required this.fileId,
    required this.name,
    required this.alias,
    required this.sending,
    required this.done,
    required this.total,
  });

  final String fileId;
  final String name;

  /// The other device; empty when it is not known.
  final String alias;
  final bool sending;
  final int done;
  final int total;

  RoomTransfer at(int done) => RoomTransfer(
    fileId: fileId,
    name: name,
    alias: alias,
    sending: sending,
    done: done,
    total: total,
  );
}

/// Everything on its way in rooms of any kind: what the room screen shows, and
/// what keeps the app awake until it is done.
class RoomActivity {
  final ValueNotifier<List<RoomTransfer>> live = ValueNotifier(const []);
  final Map<Object, RoomTransfer> _byTicket = {};
  DateTime _shownAt = DateTime(0);

  /// [transfer] has reached [done] bytes. [ticket] tells two transfers of the
  /// same file apart.
  void note(Object ticket, RoomTransfer transfer, int done) {
    final first = !_byTicket.containsKey(ticket);
    _byTicket[ticket] = transfer.at(done);
    final now = DateTime.now();
    if (!first && now.difference(_shownAt).inMilliseconds < 100) return;
    _shownAt = now;
    live.value = List.unmodifiable(_byTicket.values);
  }

  void end(Object ticket) {
    if (_byTicket.remove(ticket) == null) return;
    live.value = List.unmodifiable(_byTicket.values);
  }

  /// [transfer] is on its way for as long as [work] takes.
  Future<T> during<T>(
    RoomTransfer transfer,
    Future<T> Function(void Function(int done, int total) onProgress) work,
  ) async {
    final ticket = Object();
    note(ticket, transfer, 0);
    try {
      // What is counted may be a sealed form, a little larger than the file.
      return await work(
        (done, _) => note(ticket, transfer, min(done, transfer.total)),
      );
    } finally {
      end(ticket);
    }
  }

  /// [bytes] as they are, counted while they leave.
  Stream<List<int>> counted(
    Stream<List<int>> bytes,
    RoomTransfer transfer,
  ) async* {
    final ticket = Object();
    var done = transfer.done;
    try {
      note(ticket, transfer, done);
      await for (final part in bytes) {
        yield part;
        done = min(done + part.length, transfer.total);
        note(ticket, transfer, done);
      }
    } finally {
      end(ticket);
    }
  }
}
