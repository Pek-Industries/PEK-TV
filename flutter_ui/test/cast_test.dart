import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pek_tv_ui/src/cast_server.dart';
import 'package:pek_tv_ui/src/dlna.dart';
import 'package:pek_tv_ui/src/remote_host.dart';
import 'package:pek_tv_ui/src/remote_pairing.dart';

const _tok = '0123456789abcdef0123456789abcdef';

void main() {
  group('cast links a paired phone may send (TV side)', () {
    const phone = '192.168.1.40';
    String link([String host = phone, int port = 8768, String path = '/c/$_tok/0/video.mkv']) => 'http://$host:$port$path';

    test('accepts links to the phone\'s own cast server', () {
      expect(RemoteProtocol.castUrls([link()], phone), [link()]);
      expect(RemoteProtocol.castUrls([link(), link(phone, 8768, '/c/$_tok/1/video.mkv')], phone)?.length, 2);
    });

    test('refuses any other host, port, scheme or path', () {
      expect(RemoteProtocol.castUrls([link('192.168.1.41')], phone), isNull);
      expect(RemoteProtocol.castUrls([link(phone, 8080)], phone), isNull);
      expect(RemoteProtocol.castUrls(['https://$phone:8768/c/$_tok/0/video.mkv'], phone), isNull);
      expect(RemoteProtocol.castUrls([link(phone, 8768, '/api/stream/abc')], phone), isNull);
      expect(RemoteProtocol.castUrls([link(phone, 8768, '/c/$_tok/0/../../etc')], phone), isNull);
      expect(RemoteProtocol.castUrls(['${link()}?x=1'], phone), isNull);
      expect(RemoteProtocol.castUrls(['file:///sdcard/a.mkv'], phone), isNull);
      expect(RemoteProtocol.castUrls([link()], ''), isNull);
      expect(RemoteProtocol.castUrls(link(), phone), isNull); // not a list
      expect(RemoteProtocol.castUrls([], phone), isNull);
      expect(RemoteProtocol.castUrls(List.filled(9, link()), phone), isNull);
    });

    test('what the phone says the film is', () {
      final m = RemoteHost.castAbout({'kind': 'episode', 'title': 'Show', 'show': 'Show', 'season': 2, 'episode': 5}, 'Show S02E05')!;
      expect(m.kind, 'episode');
      expect(m.showTitle, 'Show');
      expect((m.season, m.episode), (2, 5));
      expect(m.id, '');
      expect(RemoteHost.castAbout({'kind': 'movie', 'year': 1999}, 'A Film')!.title, 'A Film');
      expect(RemoteHost.castAbout({'kind': 'other'}, 'x'), isNull);
      expect(RemoteHost.castAbout('nope', 'x'), isNull);
    });
  });

  group('DLNA helpers', () {
    const desc = '''<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
 <device>
  <friendlyName>[TV] Living room &amp; den</friendlyName>
  <modelName>QE55</modelName>
  <UDN>uuid:abc-123</UDN>
  <serviceList>
   <service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType><controlURL>/rc</controlURL></service>
   <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>upnp/control/AVTransport1</controlURL></service>
  </serviceList>
 </device>
</root>''';

    test('reads a renderer description', () {
      final r = Dlna.parseDescription(desc, Uri.parse('http://192.168.1.50:9197/dmr'))!;
      expect(r.name, '[TV] Living room & den');
      expect(r.model, 'QE55');
      expect(r.id, 'uuid:abc-123');
      expect(r.host, '192.168.1.50');
      expect(r.control.toString(), 'http://192.168.1.50:9197/upnp/control/AVTransport1');
    });

    test('URLBase and namespace prefixes', () {
      final x = desc.replaceAll('<serviceType>', '<u:serviceType>').replaceAll('</serviceType>', '</u:serviceType>')
          .replaceFirst('<device>', '<URLBase>http://192.168.1.50:7676/</URLBase><device>');
      expect(Dlna.parseDescription(x, Uri.parse('http://192.168.1.50:9197/dmr'))!.control.toString(), 'http://192.168.1.50:7676/upnp/control/AVTransport1');
    });

    test('a device with no AVTransport is not a renderer', () {
      expect(Dlna.parseDescription(desc.replaceAll('AVTransport', 'ContentDirectory'), Uri.parse('http://h/')), isNull);
    });

    test('SSDP answer headers', () {
      const answer = 'HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nLocation: http://192.168.1.50:9197/dmr\r\nST: x\r\n\r\n';
      expect(Dlna.headerOf(answer, 'location'), 'http://192.168.1.50:9197/dmr');
      expect(Dlna.headerOf(answer, 'usn'), isNull);
      expect(Dlna.searchMessage(Dlna.avTransport), contains('ST: urn:schemas-upnp-org:service:AVTransport:1'));
    });

    test('times', () {
      expect(Dlna.hms(3725.4), '01:02:05');
      expect(Dlna.hms(-1), '00:00:00');
      expect(Dlna.parseHms('1:02:05.500'), 3725.5);
      expect(Dlna.parseHms('00:00:09'), 9);
      expect(Dlna.parseHms('NOT_IMPLEMENTED'), 0);
    });

    test('SOAP and DIDL-Lite escape what they carry', () {
      final didl = Dlna.didl(url: 'http://p:8768/c/$_tok/0/video.mkv', title: 'Tom & Jerry <2>', mime: 'video/x-matroska');
      expect(didl, contains('Tom &amp; Jerry &lt;2&gt;'));
      expect(didl, contains('http-get:*:video/x-matroska:'));
      final env = Dlna.soapEnvelope('SetAVTransportURI', {'CurrentURI': 'http://a/b?c=1&d=2', 'CurrentURIMetaData': didl});
      expect(env, contains('<CurrentURI>http://a/b?c=1&amp;d=2</CurrentURI>'));
      expect(env, contains('&lt;DIDL-Lite'));
      expect(Dlna.tag(env, 'CurrentURI'), 'http://a/b?c=1&d=2');
      expect(Dlna.tag('<s:Body><CurrentTransportState>PLAYING</CurrentTransportState>', 'CurrentTransportState'), 'PLAYING');
    });
  });

  test('drives a renderer: load, play, state, position, seek, stop', () async {
    final actions = <String>[];
    String lastUri = '';
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    tv.listen((req) async {
      final action = (req.headers.value('soapaction') ?? '').replaceAll('"', '').split('#').last;
      final text = await utf8.decodeStream(req);
      actions.add(action);
      if (action == 'SetAVTransportURI') lastUri = Dlna.tag(text, 'CurrentURI') ?? '';
      if (action == 'Seek') actions.add('to ${Dlna.tag(text, 'Target')}');
      final reply = switch (action) {
        'GetTransportInfo' => '<CurrentTransportState>PLAYING</CurrentTransportState>',
        'GetPositionInfo' => '<TrackDuration>01:30:00</TrackDuration><RelTime>00:10:05</RelTime>',
        _ => '',
      };
      req.response.headers.contentType = ContentType('text', 'xml');
      req.response.write('<s:Envelope><s:Body><u:${action}Response>$reply</u:${action}Response></s:Body></s:Envelope>');
      await req.response.close();
    });
    final r = DlnaRenderer(id: 'x', name: 'TV', host: '127.0.0.1', control: Uri.parse('http://127.0.0.1:${tv.port}/ctl'));
    await Dlna.load(r, 'http://p:8768/c/$_tok/0/video.mkv', title: 'Film', mime: 'video/mp4');
    await Dlna.play(r);
    expect(await Dlna.state(r), 'PLAYING');
    final pos = await Dlna.position(r);
    expect((pos.position, pos.duration), (605.0, 5400.0));
    await Dlna.seek(r, 61);
    await Dlna.stop(r);
    expect(actions, ['Stop', 'SetAVTransportURI', 'Play', 'GetTransportInfo', 'GetPositionInfo', 'Seek', 'to 00:01:01', 'Stop']);
    expect(lastUri, 'http://p:8768/c/$_tok/0/video.mkv');
    await tv.close(force: true);
  });

  test('a refused command reports the TV\'s reason', () async {
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    tv.listen((req) async {
      await req.drain<void>();
      req.response.statusCode = 500;
      req.response.write('<s:Fault><detail><UPnPError><errorCode>714</errorCode><errorDescription>Illegal MIME-type</errorDescription></UPnPError></detail></s:Fault>');
      await req.response.close();
    });
    final r = DlnaRenderer(id: 'x', name: 'TV', host: '127.0.0.1', control: Uri.parse('http://127.0.0.1:${tv.port}/ctl'));
    await expectLater(Dlna.play(r), throwsA(isA<DlnaError>().having((e) => e.toString(), 'text', contains('Illegal MIME-type'))));
    await tv.close(force: true);
  });

  group('cast server (phone side)', () {
    late HttpServer library;
    final file = Uint8List.fromList(List.generate(1000, (i) => i % 256));
    final cs = CastServer.instance;

    setUp(() async {
      // A stand-in library server: serves 1000 bytes with Range support, like /api/stream/<id>.
      library = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      library.listen((req) async {
        final res = req.response;
        res.headers.contentType = ContentType('video', 'x-matroska');
        res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        final range = req.headers.value(HttpHeaders.rangeHeader);
        var body = file;
        if (range != null) {
          final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range)!;
          final a = int.parse(m.group(1)!);
          final b = m.group(2)!.isEmpty ? file.length - 1 : int.parse(m.group(2)!);
          body = Uint8List.sublistView(file, a, b + 1);
          res.statusCode = HttpStatus.partialContent;
          res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $a-$b/${file.length}');
        }
        res.contentLength = body.length;
        if (req.method != 'HEAD') res.add(body);
        await res.close();
      });
    });

    tearDown(() async {
      await cs.stop();
      await library.close(force: true);
    });

    Future<HttpClientResponse> get(String url, {Map<String, String> headers = const {}, String method = 'GET'}) async {
      final c = HttpClient();
      final req = await c.openUrl(method, Uri.parse(url));
      headers.forEach(req.headers.set);
      return req.close();
    }

    Future<List<int>> body(HttpClientResponse r) async => (await r.toList()).expand((e) => e).toList();

    test('serves the shared file, with ranges, and nothing else', () async {
      final tok = await cs.share(['http://127.0.0.1:${library.port}/api/stream/abc'], ext: 'mkv', bindPort: 0);
      final link = cs.linksFor(tok, '127.0.0.1').single;
      expect(link, matches(RegExp(r'^http://127\.0\.0\.1:\d+/c/[0-9a-f]{32}/0/video\.mkv$')));

      final all = await get(link);
      expect(all.statusCode, 200);
      expect(all.headers.contentType?.mimeType, 'video/x-matroska');
      expect(await body(all), file);

      final part = await get(link, headers: {'Range': 'bytes=10-19'});
      expect(part.statusCode, 206);
      expect(part.headers.value('content-range'), 'bytes 10-19/1000');
      expect(await body(part), file.sublist(10, 20));

      final base = link.substring(0, link.indexOf('/c/'));
      for (final bad in ['$base/c/${'f' * 32}/0/video.mkv', '$base/c/$tok/1/video.mkv', '$base/api/stream/abc', '$base/']) {
        final r = await get(bad);
        expect(r.statusCode, 404, reason: bad);
        await r.drain<void>();
      }
      final fromPage = await get(link, headers: {'Origin': 'http://evil.example'});
      expect(fromPage.statusCode, 404);
      await fromPage.drain<void>();
    });

    test('DLNA headers and HEAD', () async {
      final tok = await cs.share(['http://127.0.0.1:${library.port}/api/stream/abc'], ext: 'mkv', bindPort: 0);
      final link = cs.linksFor(tok, '127.0.0.1').single;
      final r = await get(link, method: 'HEAD', headers: {'getcontentFeatures.dlna.org': '1'});
      expect(r.statusCode, 200);
      expect(r.headers.value('contentFeatures.dlna.org'), CastServer.dlnaFeatures);
      expect(r.headers.value('transferMode.dlna.org'), 'Streaming');
      expect(r.headers.contentLength, 1000);
      expect(await body(r), isEmpty);
    });

    test('links stop working when the cast ends', () async {
      final tok = await cs.share(['http://127.0.0.1:${library.port}/api/stream/abc'], bindPort: 0);
      final link = cs.linksFor(tok, '127.0.0.1').single;
      await cs.unshare(tok);
      expect(cs.running, false);
      expect(cs.linksFor(tok, '127.0.0.1'), isEmpty);
      await expectLater(get(link), throwsA(isA<SocketException>()));
    });

    test('helpers', () {
      expect(CastServer.newToken(), matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(CastServer.extForMime('video/mp4; charset=x'), 'mp4');
      expect(CastServer.extForMime('application/octet-stream'), 'mkv');
      expect(CastServer.safeExt('../MKV'), 'mkv');
      expect(CastServer.rangePattern.hasMatch('bytes=0-'), true);
      expect(CastServer.rangePattern.hasMatch('bytes=0-1,5-9'), false);
      expect(utf8.decode(utf8.encode(CastServer.dlnaFeatures)), startsWith('DLNA.ORG_OP=01'));
    });
  });
}
