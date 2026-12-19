import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'bigo_hls_protection.dart';

/// Bigo 本地 HLS 还原代理。
///
/// Bigo 的 TS 分片被 xorshift 打乱前 2 个包，播放器直接播放会黑屏转圈。
/// 这里启动仅监听 127.0.0.1 的 HTTP 服务：
///
///   GET /m3u8?url=<hls_src>      拉上游 playlist，提取 SEED，
///                                 把每个分片改写成代理地址后返回
///   GET /segment?url=<分片>&seed=<seed>
///                                 拉原始分片，还原前 376 字节后返回
class BigoProxy {
  BigoProxy._();

  static final BigoProxy instance = BigoProxy._();

  HttpServer? _server;
  int? _port;
  Future<int>? _starting;
  HttpClient? _httpClient;
  final Set<String> _allowedUrls = {};
  final Set<String> _allowedHosts = {};

  static const int _maxAllowedEntries = 256;

  static const String _browserUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36';

  bool get isRunning => _server != null;
  int? get port => _port;

  void _allowUri(Uri uri) {
    final host = uri.host.toLowerCase();
    if (host.isEmpty || _isDisallowedHost(host)) return;
    if (_allowedHosts.length >= _maxAllowedEntries) {
      _allowedHosts.clear();
    }
    _allowedHosts.add(host);
    final url = uri.toString();
    if (_allowedUrls.length >= _maxAllowedEntries) {
      _allowedUrls.clear();
    }
    _allowedUrls.add(url);
  }

  bool _isAllowedTarget(Uri uri) {
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty || _isDisallowedHost(host)) return false;
    return _allowedUrls.contains(uri.toString()) || _allowedHosts.contains(host);
  }

  bool _isDisallowedHost(String host) {
    if (host == 'localhost' || host.endsWith('.localhost')) return true;
    final ip = InternetAddress.tryParse(host);
    if (ip == null) return false;
    if (ip.isLoopback || ip.isLinkLocal || ip.isMulticast) return true;
    if (ip.type == InternetAddressType.IPv4) {
      final b = ip.rawAddress;
      if (b[0] == 10 || b[0] == 127 || b[0] == 0) return true;
      if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
      if (b[0] == 192 && b[1] == 168) return true;
      if (b[0] == 169 && b[1] == 254) return true;
    } else if (ip.type == InternetAddressType.IPv6) {
      final b = ip.rawAddress;
      // fc00::/7 (unique local)
      if ((b[0] & 0xfe) == 0xfc) return true;
    }
    return false;
  }

  Future<int> ensureStarted() {
    final existing = _port;
    if (existing != null && _server != null) return Future.value(existing);
    final pending = _starting;
    if (pending != null) return pending;
    _starting = _start();
    return _starting!;
  }

  Future<int> _start() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      _port = server.port;
      server.listen(_handleRequest);
      return server.port;
    } finally {
      _starting = null;
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      switch (request.uri.path) {
        case '/m3u8':
          await _servePlaylist(request, response);
          break;
        case '/segment':
          await _serveSegment(request, response);
          break;
        default:
          response.statusCode = HttpStatus.notFound;
          response.write('Not Found');
          await response.close();
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
        response.write('Proxy error');
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _servePlaylist(HttpRequest request, HttpResponse response) async {
    final target = request.uri.queryParameters['url'] ?? '';
    final source = Uri.tryParse(target);
    if (source == null || !_isAllowedTarget(source)) {
      response.statusCode = HttpStatus.badRequest;
      response.write('Invalid target');
      await response.close();
      return;
    }

    final fetched = await _fetchBytes(target, referer: 'https://www.bigo.tv/');
    if (fetched == null || fetched.statusCode != 200) {
      response.statusCode = HttpStatus.badGateway;
      response.write('Upstream error');
      await response.close();
      return;
    }

    final playlist = utf8.decode(fetched.body, allowMalformed: true);
    final seed = BigoHlsProtection.seed(playlist);
    final rewritten = _rewritePlaylist(playlist, source, seed);

    response.statusCode = HttpStatus.ok;
    response.headers.set(HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.write(rewritten);
    await response.close();
  }

  /// 把 playlist 中的分片行改写成代理地址。
  String _rewritePlaylist(String playlist, Uri source, int? seed) {
    final buffer = StringBuffer();
    for (final line in playlist.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) {
        buffer.writeln(line);
        continue;
      }
      // 分片行（相对或绝对 URL）
      final segmentUri = source.resolve(trimmed);
      if (segmentUri.scheme != 'http' && segmentUri.scheme != 'https') {
        buffer.writeln(line);
        continue;
      }
      _allowUri(segmentUri);
      final proxy = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: _port,
        path: '/segment',
        queryParameters: {
          'url': segmentUri.toString(),
          if (seed != null) 'seed': seed.toString(),
        },
      );
      buffer.writeln(proxy.toString());
    }
    return buffer.toString();
  }

  Future<void> _serveSegment(HttpRequest request, HttpResponse response) async {
    final target = request.uri.queryParameters['url'] ?? '';
    final seed = int.tryParse(request.uri.queryParameters['seed'] ?? '');
    final source = Uri.tryParse(target);
    if (source == null || !_isAllowedTarget(source)) {
      response.statusCode = HttpStatus.badRequest;
      response.write('Invalid target');
      await response.close();
      return;
    }

    final fetched = await _fetchBytes(target, referer: 'https://www.bigo.tv/');
    if (fetched == null || fetched.statusCode != 200) {
      response.statusCode = HttpStatus.badGateway;
      response.write('Upstream error');
      await response.close();
      return;
    }

    var bytes = fetched.body;
    if (seed != null && bytes.length >= BigoHlsProtection.prefixBytes) {
      try {
        bytes = BigoHlsProtection.transform(bytes, seed);
      } catch (_) {}
    }

    response.statusCode = HttpStatus.ok;
    response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.add(bytes);
    await response.close();
  }

  HttpClient _getClient() {
    return _httpClient ??= (HttpClient()
      ..connectionTimeout = const Duration(seconds: 10));
  }

  Future<_Fetched?> _fetchBytes(String url, {String? referer}) async {
    try {
      final client = _getClient();
      final req = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      req.headers.set(HttpHeaders.userAgentHeader, _browserUa);
      if (referer != null) req.headers.set(HttpHeaders.refererHeader, referer);
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(const Duration(seconds: 15))) {
        builder.add(chunk);
      }
      return _Fetched(resp.statusCode, builder.takeBytes());
    } catch (_) {
      return null;
    }
  }

  /// 生成代理 URL 交给播放器。
  Future<String> proxyUrlFor(String target) async {
    final uri = Uri.tryParse(target);
    if (uri != null) {
      _allowUri(uri);
    }
    final p = await ensureStarted();
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: p,
      path: '/m3u8',
      queryParameters: {'url': target},
    ).toString();
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _port = null;
    _httpClient?.close(force: true);
    _httpClient = null;
    _allowedUrls.clear();
    _allowedHosts.clear();
  }
}

class _Fetched {
  final int statusCode;
  final Uint8List body;

  _Fetched(this.statusCode, this.body);
}
