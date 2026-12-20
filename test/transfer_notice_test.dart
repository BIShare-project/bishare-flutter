import 'package:bishare/core/server/transfer_types.dart';
import 'package:bishare/features/room/data/room_activity.dart';
import 'package:bishare/features/send/presentation/send_cubit.dart';
import 'package:bishare/features/send/presentation/transfer_keep_alive.dart';
import 'package:flutter_test/flutter_test.dart';

/// What keeps BIShare awake and what its notification says. Without the
/// translations loaded, tr() answers with the key.
void main() {
  const sending = SendState(
    status: SendStatus.sending,
    deviceAlias: 'TV',
    sent: 1,
    total: 4,
  );
  ReceiveProgress receiving({bool complete = false}) => ReceiveProgress(
    sessionId: 's',
    senderAlias: 'Mac',
    totalFiles: 1,
    completedFiles: 0,
    currentFileName: 'a',
    bytesReceived: 2,
    totalBytes: 8,
    isComplete: complete,
  );
  RoomTransfer room(int done, int total) => RoomTransfer(
    fileId: 'f',
    name: 'a',
    alias: '',
    sending: false,
    done: done,
    total: total,
  );

  test('nothing on its way: nothing to keep awake for', () {
    expect(transferNotice(const SendState(), null, const []), isNull);
    expect(
      transferNotice(const SendState(), receiving(complete: true), const []),
      isNull,
    );
  });

  test('a send, then a receive, then rooms', () {
    final all = transferNotice(sending, receiving(), [room(1, 2)])!;
    expect(all.title, 'transfer_notice.sending');
    expect((all.done, all.total), (1, 4));
    final two = transferNotice(const SendState(), receiving(), [room(1, 2)])!;
    expect(two.title, 'transfer_notice.receiving');
    expect((two.done, two.total), (2, 8));
  });

  test('files of rooms count together', () {
    final n = transferNotice(const SendState(), null, [
      room(1, 10),
      room(5, 20),
    ])!;
    expect(n.title, 'transfer_notice.room');
    expect((n.done, n.total), (6, 30));
  });
}
