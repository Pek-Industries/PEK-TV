import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

/// A smart TV (or other DLNA / UPnP "media renderer") that can be told to play a link: Samsung, LG, Sony, Philips, many
/// soundbars and set-top boxes. Used by "Play on TV" (cast.dart); the link itself comes from the phone's [CastServer].
class DlnaRenderer {
  const DlnaRenderer({required this.id, required this.name, required this.host, required this.control, this.model = ''});

  /// The device's UDN ("uuid:..."), or its description address when it has none.
  final String id;
  final String name;
  final String model;

  /// The TV's IP address (the cast links are made for the phone address on the same network).
  final String host;

  /// The AVTransport control address (where the SOAP commands go).
  final Uri control;
}

/// Where the TV is in the film, as AVTransport reports it.
class DlnaPosition {
  const DlnaPosition(this.position, this.duration);
  final double position;
  final double duration;
}

/// Finds DLNA renderers (SSDP) and drives one with AVTransport: SetAVTransportURI, Play, Pause, Seek, Stop, and the position.
///
/// Plain UPnP over HTTP, no library: the descriptions are small and the few fields needed are read with patterns, which also
/// copes with the namespace prefixes different makers use.
class Dlna {
  Dlna._();

  static const _group = '239.255.255.250';
  static const _ssdpPort = 1900;
  static const avTransport = 'urn:schemas-upnp-org:service:AVTransport:1';
  static final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 4);

  /// Asks the network for renderers for [wait] and returns those whose description could be read.
  static Future<List<DlnaRenderer>> discover({Duration wait = const Duration(seconds: 3)}) async {
    final locations = <String>{};
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.multicastHops = 4;
      sock.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        final d = sock?.receive();
        if (d == null) return;
        final loc = headerOf(utf8.decode(d.data, allowMalformed: true), 'location');
        if (loc != null && loc.startsWith('http://')) locations.add(loc);
      });
      final search = utf8.encode(searchMessage(avTransport));
      for (var round = 0; round < 3; round++) {
        try {
          sock.send(search, InternetAddress(_group), _ssdpPort);
        } catch (_) {}
        await Future<void>.delayed(wait ~/ 3);
      }
    } catch (_) {
      // no network: nothing found
    } finally {
      sock?.close();
    }
    final found = await Future.wait(locations.take(24).map(describe));
    final byId = <String, DlnaRenderer>{};
    for (final r in found) {
      if (r != null) byId[r.id] = r;
    }
    final list = byId.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  /// Reads a device description and returns the renderer, or null when it has no AVTransport.
  static Future<DlnaRenderer?> describe(String location) async {
    try {
      final uri = Uri.parse(location);
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 4));
      final res = await req.close().timeout(const Duration(seconds: 4));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      final xml = await _readCapped(res, 256 * 1024);
      return parseDescription(xml, uri);
    } catch (_) {
      return null;
    }
  }

  static Future<String> _readCapped(HttpClientResponse res, int max) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in res) {
      b.add(chunk);
      if (b.length > max) break;
    }
    return utf8.decode(b.takeBytes(), allowMalformed: true);
  }

  // ------------------------------------------------------------------------------------------------ commands

  static Future<void> load(DlnaRenderer r, String url, {required String title, required String mime}) async {
    // Some TVs refuse a new link while one is playing.
    try {
      await stop(r);
    } catch (_) {}
    await _soap(r, 'SetAVTransportURI', {'CurrentURI': url, 'CurrentURIMetaData': didl(url: url, title: title, mime: mime)});
  }

  static Future<void> play(DlnaRenderer r) => _soap(r, 'Play', {'Speed': '1'});
  static Future<void> pause(DlnaRenderer r) => _soap(r, 'Pause', const {});
  static Future<void> stop(DlnaRenderer r) => _soap(r, 'Stop', const {});
  static Future<void> seek(DlnaRenderer r, double sec) => _soap(r, 'Seek', {'Unit': 'REL_TIME', 'Target': hms(sec)});

  /// 'PLAYING', 'PAUSED_PLAYBACK', 'STOPPED', 'TRANSITIONING', 'NO_MEDIA_PRESENT' ...
  static Future<String> state(DlnaRenderer r) async {
    final x = await _soap(r, 'GetTransportInfo', const {});
    return tag(x, 'CurrentTransportState') ?? '';
  }

  static Future<DlnaPosition> position(DlnaRenderer r) async {
    final x = await _soap(r, 'GetPositionInfo', const {});
    return DlnaPosition(parseHms(tag(x, 'RelTime') ?? ''), parseHms(tag(x, 'TrackDuration') ?? ''));
  }

  static Future<String> _soap(DlnaRenderer r, String action, Map<String, String> args) async {
    final body = utf8.encode(soapEnvelope(action, args));
    final req = await _client.postUrl(r.control).timeout(const Duration(seconds: 5));
    req.headers.set(HttpHeaders.contentTypeHeader, 'text/xml; charset="utf-8"');
    req.headers.set('SOAPACTION', '"$avTransport#$action"');
    req.contentLength = body.length;
    req.add(body);
    final res = await req.close().timeout(const Duration(seconds: 8));
    final text = await _readCapped(res, 64 * 1024);
    if (res.statusCode != 200) throw DlnaError(action, tag(text, 'errorDescription') ?? 'HTTP ${res.statusCode}');
    return text;
  }

  // ------------------------------------------------------------------------------------------------ pure helpers (tested)

  static String searchMessage(String st) => 'M-SEARCH * HTTP/1.1\r\n'
      'HOST: $_group:$_ssdpPort\r\n'
      'MAN: "ssdp:discover"\r\n'
      'MX: 2\r\n'
      'ST: $st\r\n\r\n';

  /// One header of an SSDP answer, by name in any case.
  static String? headerOf(String message, String name) {
    for (final line in const LineSplitter().convert(message)) {
      final i = line.indexOf(':');
      if (i > 0 && line.substring(0, i).trim().toLowerCase() == name) return line.substring(i + 1).trim();
    }
    return null;
  }

  /// The text of the first `<name>` element (any namespace prefix), with XML entities decoded.
  static String? tag(String xml, String name) {
    final m = RegExp('<(?:[A-Za-z0-9_]+:)?$name(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[A-Za-z0-9_]+:)?$name>').firstMatch(xml);
    return m == null ? null : unescape(m.group(1)!.trim());
  }

  static DlnaRenderer? parseDescription(String xml, Uri location) {
    String? control;
    for (final m in RegExp(r'<(?:\w+:)?service>([\s\S]*?)</(?:\w+:)?service>').allMatches(xml)) {
      final s = m.group(1)!;
      if ((tag(s, 'serviceType') ?? '').startsWith('urn:schemas-upnp-org:service:AVTransport:')) {
        control = tag(s, 'controlURL');
        break;
      }
    }
    if (control == null || control.isEmpty) return null;
    final base = tag(xml, 'URLBase');
    final root = (base != null && base.startsWith('http')) ? Uri.parse(base) : location;
    final controlUri = root.resolve(control);
    final name = tag(xml, 'friendlyName') ?? '';
    final udn = tag(xml, 'UDN') ?? '';
    return DlnaRenderer(
      id: udn.isNotEmpty ? udn : location.toString(),
      name: name.isEmpty ? (location.host) : name,
      model: tag(xml, 'modelName') ?? '',
      host: location.host,
      control: controlUri,
    );
  }

  static String soapEnvelope(String action, Map<String, String> args) {
    final b = StringBuffer()
      ..write('<?xml version="1.0" encoding="utf-8"?>')
      ..write('<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">')
      ..write('<s:Body><u:$action xmlns:u="$avTransport"><InstanceID>0</InstanceID>');
    args.forEach((k, v) => b.write('<$k>${escape(v)}</$k>'));
    b.write('</u:$action></s:Body></s:Envelope>');
    return b.toString();
  }

  /// The description TVs show while loading (title) and use to pick a player (the MIME type in protocolInfo).
  static String didl({required String url, required String title, required String mime}) =>
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="pek0" parentID="0" restricted="1">'
      '<dc:title>${escape(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:${escape(mime)}:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000">${escape(url)}</res>'
      '</item></DIDL-Lite>';

  static String escape(String s) =>
      s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&apos;');

  static String unescape(String s) => s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');

  /// 3725.4 → "01:02:05".
  static String hms(double sec) {
    final s = sec.isFinite && sec > 0 ? sec.floor() : 0;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(s ~/ 3600)}:${two(s % 3600 ~/ 60)}:${two(s % 60)}';
  }

  /// "1:02:05.500" → 3725.5; "NOT_IMPLEMENTED" and other junk → 0.
  static double parseHms(String v) {
    final m = RegExp(r'^(\d+):(\d{1,2}):(\d{1,2})(\.\d+)?').firstMatch(v.trim());
    if (m == null) return 0;
    return int.parse(m.group(1)!) * 3600 + int.parse(m.group(2)!) * 60 + int.parse(m.group(3)!) + (double.tryParse('0${m.group(4) ?? ''}') ?? 0);
  }
}

class DlnaError implements Exception {
  const DlnaError(this.action, this.message);
  final String action;
  final String message;
  @override
  String toString() => 'The TV refused $action: $message';
}
