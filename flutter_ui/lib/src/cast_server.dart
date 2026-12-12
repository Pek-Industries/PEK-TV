import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'api.dart';

/// "Play on TV" (cast.dart): hands the phone's library file to a TV on the same Wi-Fi.
///
/// The library server only listens on 127.0.0.1 (or is a paired PEK Server that wants its access key), so a TV cannot open
/// `/api/stream/<id>` itself. This small server on the phone opens a door for exactly one title at a time:
///
///   * Every shared title gets a long random link: `http://<phone>:8768/c/<32 hex>/<n>/video.<ext>`. Nothing else is served,
///     there is no listing, and a wrong link gets 404. Links die when the cast stops (or after [linkLife]).
///   * It only passes bytes through: the request's Range goes to the library server and the answer comes back unchanged, so
///     seeking works on the TV. The phone's own key is added on the way and never leaves the phone.
///   * Requests from a web page (with an Origin header) are refused, the same rule as the phone remote.
///   * DLNA TVs ask for `getcontentFeatures.dlna.org`; they get the headers that say "streamed, seekable by bytes".
///
/// The server runs only while something is shared, and stops with the last link.
class CastServer {
  CastServer._();
  static final CastServer instance = CastServer._();

  static const port = 8768;
  static const linkLife = Duration(hours: 12);

  HttpServer? _http;
  final Map<String, _Share> _shares = {};
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..idleTimeout = const Duration(seconds: 20);

  /// For tests: the port the server really got (0 asks the system for a free one).
  int get boundPort => _http?.port ?? 0;
  bool get running => _http != null;

  /// Opens links for [sources] (one library file, or the parts of a film split over several files, in order) and returns the
  /// token. [ext] ends the path ("mkv", "mp4") because some TVs decide what a link is from its name.
  Future<String> share(List<String> sources, {String ext = 'mkv', int bindPort = port}) async {
    if (sources.isEmpty) throw ArgumentError('nothing to share');
    await _start(bindPort);
    _sweep();
    final token = newToken();
    _shares[token] = _Share(List.unmodifiable(sources), safeExt(ext), DateTime.now().add(linkLife));
    return token;
  }

  /// The links for [token] as the TV must open them, through the phone's own address [host].
  List<String> linksFor(String token, String host) {
    final s = _shares[token];
    if (s == null) return const [];
    final p = boundPort == 0 ? port : boundPort;
    return [for (var i = 0; i < s.sources.length; i++) 'http://$host:$p/c/$token/$i/video.${s.ext}'];
  }

  /// Closes the links of one cast; the server stops when none are left.
  Future<void> unshare(String token) async {
    _shares.remove(token);
    if (_shares.isEmpty) await stop();
  }

  Future<void> stop() async {
    _shares.clear();
    final h = _http;
    _http = null;
    await h?.close(force: true);
  }

  Future<void> _start(int bindPort) async {
    if (_http != null) return;
    final h = await HttpServer.bind(InternetAddress.anyIPv4, bindPort, shared: true);
    h.autoCompress = false; // video: compressing would break Range and waste the phone's battery
    h.idleTimeout = const Duration(seconds: 30);
    _http = h;
    h.listen((req) => unawaited(_serve(req)), onError: (Object _) {});
  }

  void _sweep() {
    final now = DateTime.now();
    _shares.removeWhere((_, s) => s.until.isBefore(now));
  }

  Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    try {
      final m = linkPattern.firstMatch(req.uri.path);
      final share = m == null ? null : _shares[m.group(1)!];
      final index = m == null ? -1 : int.parse(m.group(2)!);
      final okMethod = req.method == 'GET' || req.method == 'HEAD';
      if (req.headers.value('origin') != null || !okMethod || share == null || share.until.isBefore(DateTime.now()) ||
          index < 0 || index >= share.sources.length) {
        res.statusCode = HttpStatus.notFound;
        await res.close();
        return;
      }
      await _proxy(req, share.sources[index]);
    } catch (_) {
      try {
        res.statusCode = HttpStatus.badGateway;
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _proxy(HttpRequest req, String source) async {
    final res = req.response;
    final up = await _client.openUrl(req.method, Uri.parse(source));
    Api.headersFor(source).forEach(up.headers.set);
    final range = req.headers.value(HttpHeaders.rangeHeader);
    if (range != null && rangePattern.hasMatch(range)) up.headers.set(HttpHeaders.rangeHeader, range);
    up.followRedirects = false;
    final answer = await up.close();

    res.statusCode = answer.statusCode;
    for (final h in const [HttpHeaders.contentTypeHeader, HttpHeaders.contentRangeHeader, HttpHeaders.acceptRangesHeader]) {
      final v = answer.headers.value(h);
      if (v != null) res.headers.set(h, v);
    }
    if (answer.contentLength >= 0) res.contentLength = answer.contentLength;
    if (answer.headers.value(HttpHeaders.acceptRangesHeader) == null && answer.statusCode < 300) {
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }
    if (req.headers.value('getcontentFeatures.dlna.org') != null || req.headers.value('transferMode.dlna.org') != null) {
      res.headers.set('contentFeatures.dlna.org', dlnaFeatures);
      res.headers.set('transferMode.dlna.org', 'Streaming');
    }
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

    if (req.method == 'HEAD') {
      await answer.drain<void>();
      await res.close();
      return;
    }
    // A TV that seeks drops the connection; the upstream read stops with it.
    await res.addStream(answer).catchError((Object _) {});
    await res.close().catchError((Object _) {});
  }

  // ------------------------------------------------------------------------------------------------ small pure helpers

  /// `/c/<32 hex>/<n>/<name>`.
  static final RegExp linkPattern = RegExp(r'^/c/([0-9a-f]{32})/(\d{1,3})/[A-Za-z0-9._-]{1,40}$');

  /// One byte range, as players send it ("bytes=100-", "bytes=0-1023"). Anything stranger is not passed on.
  static final RegExp rangePattern = RegExp(r'^bytes=\d{0,19}-\d{0,19}$');

  /// DLNA: no transcoding, seekable by bytes, streaming transfer.
  static const dlnaFeatures = 'DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000';

  static String newToken([Random? rng]) {
    final r = rng ?? Random.secure();
    return [for (var i = 0; i < 16; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
  }

  static String safeExt(String ext) {
    final e = ext.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    return e.isEmpty || e.length > 5 ? 'mkv' : e;
  }

  /// The file type for a MIME type the library server sent ("video/x-matroska" → "mkv").
  static String extForMime(String mime) {
    final m = mime.split(';').first.trim().toLowerCase();
    return const {
          'video/x-matroska': 'mkv',
          'video/mp4': 'mp4',
          'video/quicktime': 'mov',
          'video/x-msvideo': 'avi',
          'video/webm': 'webm',
          'video/mp2t': 'ts',
          'video/x-ms-wmv': 'wmv',
        }[m] ??
        'mkv';
  }

  /// This phone's address on the network [target] is on (same /24 first), for the links the TV is given.
  static Future<String> localAddressFor(String target) async {
    final want = target.split('.');
    String first = '';
    try {
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in i.addresses) {
          if (a.isLoopback || a.address.startsWith('169.254.')) continue;
          final p = a.address.split('.');
          if (want.length == 4 && p.length == 4 && p[0] == want[0] && p[1] == want[1] && p[2] == want[2]) return a.address;
          if (first.isEmpty) first = a.address;
        }
      }
    } catch (_) {}
    return first;
  }
}

class _Share {
  _Share(this.sources, this.ext, this.until);
  final List<String> sources;
  final String ext;
  final DateTime until;
}
