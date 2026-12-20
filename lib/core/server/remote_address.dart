import 'dart:io';

import 'package:shelf/shelf.dart';

/// The IPv4 address [request] came from. On the dual-stack socket an IPv4
/// caller arrives as `::ffff:a.b.c.d`; a real IPv6 caller gives null.
String? remoteIPv4Of(Request request) {
  final info = request.context['shelf.io.connection_info'];
  if (info is! HttpConnectionInfo) return null;
  final address = info.remoteAddress;
  if (address.type == InternetAddressType.IPv4) return address.address;
  const mapped = '::ffff:';
  final raw = address.address.toLowerCase();
  return raw.startsWith(mapped) && raw.contains('.')
      ? raw.substring(mapped.length)
      : null;
}
