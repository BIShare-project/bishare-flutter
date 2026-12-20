import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../core/di/locator.dart';
import '../../../core/server/transfer_types.dart';
import '../../receive/presentation/receive_cubit.dart';
import '../../room/data/room_activity.dart';
import '../../vault/presentation/drive/drive_format.dart';
import 'send_cubit.dart';

/// What is being transferred, for the notification: a send, else a receive,
/// else the files of rooms taken together. Null when nothing is on its way.
({String title, int done, int total})? transferNotice(
  SendState send,
  ReceiveProgress? receive,
  List<RoomTransfer> rooms,
) {
  if (send.status == SendStatus.sending) {
    return (
      title: 'transfer_notice.sending'.tr(
        namedArgs: {'device': send.deviceAlias},
      ),
      done: send.sent,
      total: send.total,
    );
  }
  if (receive != null && !receive.isComplete) {
    return (
      title: 'transfer_notice.receiving'.tr(
        namedArgs: {'device': receive.senderAlias},
      ),
      done: receive.bytesReceived,
      total: receive.totalBytes,
    );
  }
  if (rooms.isEmpty) return null;
  return (
    title: 'transfer_notice.room'.tr(),
    done: rooms.fold(0, (sum, t) => sum + t.done),
    total: rooms.fold(0, (sum, t) => sum + t.total),
  );
}

/// Keeps a send or receive on the local network, and the files of rooms, going
/// while the screen is off or BIShare is in the background.
///
/// Android: a foreground service with a progress notification, a wake lock
/// and a Wi-Fi lock (TransferKeepAliveService.kt), held from the first byte
/// to the end of the last transfer.
///
/// iOS has no such service: while a transfer runs the screen does not lock by
/// itself, and a manual lock gets the extra time iOS gives (about 30 s,
/// AppDelegate.swift). After that the transfer pauses and continues from
/// where it stopped (TCP resume) when BIShare is opened again.
class TransferKeepAlive extends StatefulWidget {
  const TransferKeepAlive({super.key, required this.child});

  final Widget child;

  @override
  State<TransferKeepAlive> createState() => _TransferKeepAliveState();
}

class _TransferKeepAliveState extends State<TransferKeepAlive> {
  static const _channel = MethodChannel('app.bishare/transfer_keepalive');
  static const _ios = MethodChannel('app.bishare/background');

  static bool get _android => !kIsWeb && Platform.isAndroid;
  static bool get _iOS => !kIsWeb && Platform.isIOS;
  static bool get _supported => _android || _iOS;

  bool _running = false;
  String _last = '';
  DateTime _postedAt = DateTime(0);

  late final ValueListenable<List<RoomTransfer>> _rooms =
      getIt<RoomActivity>().live;

  @override
  void initState() {
    super.initState();
    if (_supported) _rooms.addListener(_update);
  }

  @override
  void dispose() {
    if (_supported) _rooms.removeListener(_update);
    if (_running) unawaited(_stop());
    super.dispose();
  }

  void _update() {
    if (!_supported || !mounted) return;
    final notice = transferNotice(
      context.read<SendCubit>().state,
      context.read<ReceiveCubit>().state.progress,
      _rooms.value,
    );
    if (notice == null) {
      if (_running) unawaited(_stop());
      return;
    }
    final (:title, :done, :total) = notice;
    final body = total > 0
        ? 'vault.uploads_bytes'.tr(
            namedArgs: {
              'done': decimalBytes(done),
              'total': decimalBytes(total),
            },
          )
        : '';
    final progress = total > 0 ? (done * 1000 ~/ total).clamp(0, 1000) : -1;
    final key = '$title|$progress';
    final now = DateTime.now();
    // At most one notification update a second: progress arrives ~12/s.
    if (_running &&
        (key == _last || now.difference(_postedAt).inMilliseconds < 1000)) {
      return;
    }
    _last = key;
    _postedAt = now;
    final first = !_running;
    _running = true;
    unawaited(_show(title, body, progress, first: first));
  }

  Future<void> _show(
    String title,
    String body,
    int progress, {
    required bool first,
  }) async {
    if (_iOS) {
      if (!first) return;
      try {
        await _ios.invokeMethod<void>('transferStart', {
          'pausedTitle': 'transfer_notice.paused_title'.tr(),
          'pausedBody': 'transfer_notice.paused_body'.tr(),
        });
      } on Object catch (e) {
        debugPrint('[KeepAlive] start: $e');
      }
      return;
    }
    try {
      await _channel.invokeMethod<bool>('show', {
        'channel': 'transfer_notice.channel'.tr(),
        'title': title,
        'body': body,
        'progress': progress,
      });
    } on Object catch (e) {
      debugPrint('[KeepAlive] show: $e');
    }
  }

  Future<void> _stop() async {
    _running = false;
    _last = '';
    try {
      if (_iOS) {
        await _ios.invokeMethod<void>('transferEnd');
      } else {
        await _channel.invokeMethod<void>('stop');
      }
    } on Object catch (e) {
      debugPrint('[KeepAlive] stop: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_supported) return widget.child;
    return MultiBlocListener(
      listeners: [
        BlocListener<SendCubit, SendState>(listener: (_, _) => _update()),
        BlocListener<ReceiveCubit, ReceiveState>(listener: (_, _) => _update()),
      ],
      child: widget.child,
    );
  }
}
