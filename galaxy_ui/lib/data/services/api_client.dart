import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Error thrown on non-2xx API responses or transport failures.
class ApiException implements Exception {
  final int status;
  final String code;
  final String message;

  const ApiException({required this.status, required this.code, required this.message});

  @override
  String toString() => message.isEmpty ? 'HTTP $status ($code)' : message;
}

/// Thin HTTP client over the Galaxy standalone gateway's same-origin proxy.
///
/// Services:
/// - `hub`      -> <gateway>/gateway/hub/<path>   (C++ Hub)
/// - `phone`    -> <gateway>/gateway/phone/<path> (Phone Runtime)
/// - `qq`       -> <gateway>/gateway/qq/<path>    (QQ Bridge)
/// - `gateway`  -> <gateway>/<path>               (standalone gateway itself)
///
/// The server-side proxy injects admin headers and enforces loopback targets,
/// so the UI never embeds admin credentials in client code.
class ApiClient {
  final http.Client client;
  final String gatewayOrigin;

  static const String _envOrigin = String.fromEnvironment('GATEWAY_ORIGIN');

  ApiClient({http.Client? client, String? gatewayOrigin})
      : client = client ?? http.Client(),
        gatewayOrigin = gatewayOrigin ?? _resolveOrigin();

  static String _resolveOrigin() {
    if (_envOrigin.trim().isNotEmpty) return _envOrigin.trim().replaceAll(RegExp(r'/+$'), '');
    if (kIsWeb) {
      final base = Uri.base;
      final portPart = base.hasPort ? ':${base.port}' : '';
      return '${base.scheme}://${base.host}$portPart';
    }
    return 'http://127.0.0.1:18096';
  }

  Uri uriFor(String service, String path, [Map<String, String>? query]) {
    final clean = path.startsWith('/') ? path : '/$path';
    String prefix;
    switch (service) {
      case 'hub':
        prefix = '/gateway/hub';
        break;
      case 'phone':
        prefix = '/gateway/phone';
        break;
      case 'qq':
        prefix = '/gateway/qq';
        break;
      default:
        prefix = '';
    }
    final base = Uri.parse('$gatewayOrigin$prefix$clean');
    if (query == null || query.isEmpty) return base;
    final qp = <String, String>{...base.queryParameters};
    for (final entry in query.entries) {
      if (entry.value.isNotEmpty) qp[entry.key] = entry.value;
    }
    return base.replace(queryParameters: qp);
  }

  Future<Map<String, dynamic>> getMap(
    String service,
    String path, {
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    return _decode(await _guard(() => client.get(uriFor(service, path, query), headers: _headers()).timeout(timeout)));
  }

  Future<Map<String, dynamic>> postMap(
    String service,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    return _decode(await _guard(() => client
        .post(uriFor(service, path), headers: _headers(), body: jsonEncode(body ?? const <String, dynamic>{}))
        .timeout(timeout)));
  }

  Future<List<int>> getBytes(
    String service,
    String path, {
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final res = await _guard(() => client.get(uriFor(service, path, query), headers: _headers()).timeout(timeout));
    if (res.statusCode < 200 || res.statusCode >= 300) throw _exceptionFrom(res);
    return res.bodyBytes;
  }

  Map<String, String> _headers() => const {
        'Accept': 'application/json',
        'Content-Type': 'application/json; charset=utf-8',
      };

  Future<http.Response> _guard(Future<http.Response> Function() fn) async {
    try {
      return await fn();
    } on TimeoutException {
      throw const ApiException(status: 504, code: 'timeout', message: '请求超时：后端服务未在限定时间内响应');
    } catch (e) {
      if (e is ApiException) rethrow;
      throw ApiException(status: 0, code: 'network', message: '无法连接到 Galaxy 后端（${e.runtimeType}）');
    }
  }

  Map<String, dynamic> _decode(http.Response res) {
    if (res.statusCode < 200 || res.statusCode >= 300) throw _exceptionFrom(res);
    if (res.bodyBytes.isEmpty) return <String, dynamic>{'ok': true};
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return <String, dynamic>{'ok': true, 'data': decoded};
  }

  ApiException _exceptionFrom(http.Response res) {
    String code = 'http_${res.statusCode}';
    String msg = '请求失败（HTTP ${res.statusCode}）';
    try {
      final j = jsonDecode(utf8.decode(res.bodyBytes));
      if (j is Map) {
        if (j['code'] is String) code = j['code'] as String;
        if (j['error'] is String) msg = j['error'] as String;
        if (j['message'] is String && j['error'] == null) msg = j['message'] as String;
      }
    } catch (_) {
      // non-JSON body
    }
    return ApiException(status: res.statusCode, code: code, message: msg);
  }

  void dispose() => client.close();
}
