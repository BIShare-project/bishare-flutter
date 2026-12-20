import 'dart:io';

import 'package:bishare/core/constants/protocol.dart';
import 'package:bishare/core/identity/device_identity.dart';
import 'package:bishare/core/protocol/device_info.dart';
import 'package:bishare/core/server/transfer_server.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart' as shelf;

import 'helpers/rust_test_lib.dart';
import 'helpers/start_server.dart';

class _Identity implements DeviceIdentity {
  @override
  String get fingerprint => 'me';

  @override
  Future<DeviceInfo> makeDeviceInfo() async => const DeviceInfo(
    alias: 'Me',
    version: BIShareConfig.version,
    fingerprint: 'me',
    port: BISharePort.main,
    deviceModel: 'test',
    deviceType: 'desktop',
  );

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// What the always-on server does for saved rooms. Port 58317 must be free.
void main() {
  late Directory dir;
  late TransferServer server;
  final http = Dio(
    BaseOptions(
      baseUrl: 'http://127.0.0.1:${BISharePort.main}',
      validateStatus: (_) => true,
    ),
  );

  setUpAll(() async => initRustForTests());
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bishare-rooms-');
    server = TransferServer(identity: _Identity(), saveDirectory: dir);
    await startServerWhenFree(server);
  });
  tearDown(() async {
    await server.stop();
    await dir.delete(recursive: true);
  });

  const paths = [
    BIShareApi.savedRoomMessage,
    BIShareApi.savedRoomFile,
    BIShareApi.savedRoomJoin,
  ];

  test('hands room requests on, and says "not now" until it can', () async {
    for (final path in paths) {
      expect((await http.post<dynamic>(path)).statusCode, 503);
    }
    final asked = <String>[];
    server.onSavedRoom = (shelf.Request request) async {
      asked.add('/${request.url.path}');
      return shelf.Response.ok('yes');
    };
    for (final path in paths) {
      expect((await http.post<dynamic>(path)).data, 'yes');
    }
    expect(asked, paths);
  });

  group('after the system took the port away', () {
    test('it answers again', () async {
      await server.http!.close(force: true); // what iOS does to a closed app
      await expectLater(
        http.get<dynamic>(BIShareApi.info),
        throwsA(isA<DioException>()),
      );
      await server.revive();
      expect((await http.get<dynamic>(BIShareApi.info)).statusCode, 200);
    });

    test('a server that still answers is left alone', () async {
      final before = server.http;
      await server.revive();
      expect(server.http, same(before));
    });

    test('one the user turned off stays off', () async {
      await server.stop();
      await server.revive();
      expect(server.isRunning, isFalse);
    });
  });
}
