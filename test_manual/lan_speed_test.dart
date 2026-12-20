import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bishare/core/constants/protocol.dart';
import 'package:bishare/core/identity/device_identity.dart';
import 'package:bishare/core/protocol/device_info.dart';
import 'package:bishare/core/server/transfer_server.dart';
import 'package:bishare/core/server/transfer_types.dart';
import 'package:bishare/features/discovery/domain/discovered_device.dart';
import 'package:bishare/features/send/data/transfer_client.dart';
import 'package:bishare/features/send/domain/sendable_file.dart';
import 'package:bishare/features/settings/domain/settings.dart';
import 'package:bishare/src/rust/api/crypto.dart' as rc;
import 'package:flutter_test/flutter_test.dart';

import '../test/helpers/rust_test_lib.dart';
import '../test/helpers/start_server.dart';

/// LAN speed on this machine's loopback: the software's own ceiling, with no
/// Wi-Fi in the way. Sender and receiver share one isolate here, so a real
/// pair of devices has about twice the headroom.
///
///   cargo build --release --manifest-path rust/Cargo.toml
///   flutter test test_manual/lan_speed_test.dart

/// A device with a real X25519 key (the Rust engine the app uses), so the
/// transfer is encrypted exactly like one between two phones.
class _KeyedIdentity implements DeviceIdentity {
  _KeyedIdentity(this.fingerprint, this._alias)
    : _engine = rc.EncryptionEngine.generate();

  final rc.EncryptionEngine _engine;
  @override
  final String fingerprint;
  final String _alias;
  @override
  String get alias => _alias;
  @override
  String get deviceType => 'phone';
  @override
  String get publicKeyBase64 => _engine.publicKeyBase64();
  @override
  List<int>? deriveKey(String peerPublicKeyBase64) =>
      _engine.deriveSharedKey(peerPublicKeyBase64: peerPublicKeyBase64);

  @override
  Future<DeviceInfo> makeDeviceInfo() async => DeviceInfo(
    alias: _alias,
    version: BIShareConfig.version,
    fingerprint: fingerprint,
    port: BISharePort.main,
    deviceModel: 'test',
    deviceType: 'phone',
    publicKey: publicKeyBase64,
  );

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

const _mb = 1024 * 1024;

void main() {
  test('LAN speed over loopback', () async {
    if (!await initRustForTests()) {
      markTestSkipped(rustUnavailableReason);
      return;
    }
    final src = await Directory.systemTemp.createTemp('bishare-speed-send-');
    final dst = await Directory.systemTemp.createTemp('bishare-speed-recv-');
    final receiver = _KeyedIdentity('recv-fp', 'Receiver');
    final server = TransferServer(identity: receiver, saveDirectory: dst)
      ..autoAccept = AutoAcceptMode.acceptAll;
    await startServerWhenFree(server);
    addTearDown(() async {
      await server.stop();
      await src.delete(recursive: true);
      await dst.delete(recursive: true);
    });

    final rnd = Random(1);
    final block = Uint8List.fromList(
      List.generate(4 * _mb, (_) => rnd.nextInt(256)),
    );
    File make(String name, int mb) {
      final raf = File('${src.path}/$name').openSync(mode: FileMode.write);
      for (var i = 0; i < mb / 4; i++) {
        raf.writeFromSync(block);
      }
      raf.closeSync();
      return File('${src.path}/$name');
    }

    final big = make('big.bin', 512);
    final many = [for (var i = 0; i < 32; i++) make('m$i.bin', 16)];

    Future<double> run(List<File> files, {required bool encrypted}) async {
      final total = files.fold(0, (s, f) => s + f.lengthSync());
      final client = TransferClient(_KeyedIdentity('send-fp', 'Sender'))
        ..preferredTransport = TransportMode.tcp;
      final watch = Stopwatch()..start();
      await client.send(
        [
          for (final (i, f) in files.indexed)
            SendableFile.fromPath(f.path, id: 'f$i'),
        ],
        DiscoveredDevice(
          fingerprint: 'recv-fp',
          alias: 'Receiver',
          host: '127.0.0.1',
          port: BISharePort.main,
          lastSeen: DateTime.now(),
          firstSeen: DateTime.now(),
          version: BIShareConfig.version,
          publicKey: encrypted ? receiver.publicKeyBase64 : '',
        ),
      );
      return total / 1e6 / (watch.elapsedMicroseconds / 1e6);
    }

    for (final (label, files, encrypted) in [
      ('1 x 512 MB, encrypted', [big], true),
      ('1 x 512 MB, plain', [big], false),
      ('32 x 16 MB, encrypted', many, true),
    ]) {
      final rates = [
        for (var i = 0; i < 3; i++) await run(files, encrypted: encrypted),
      ]..sort();
      // ignore: avoid_print
      print(
        'SPEED $label: ${rates[1].toStringAsFixed(0)} MB/s median '
        '(${rates.first.toStringAsFixed(0)}-${rates.last.toStringAsFixed(0)})',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
