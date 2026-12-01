import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'account_pages.dart';
import 'api.dart';
import 'cast_server.dart';
import 'cloud.dart';
import 'common.dart';
import 'dlna.dart';
import 'plan_ui.dart';
import 'platform.dart';
import 'remote_client.dart';
import 'remote_ui.dart';
import 'store.dart';
import 'tokens.dart';
import 'widgets.dart';

/// "Play on TV" (CASTING.md): a phone or PC sends a library film or episode to a TV on the same Wi-Fi. Part of PEK Cloud.
///
///  * **A TV running PEK TV** (paired once as a phone remote): the TV opens the title in its own player, so subtitles, sound
///    settings and Skip Intro all work there. The phone stays the remote and keeps the resume point.
///  * **A DLNA smart TV** (Samsung, LG, Sony ...): the TV's own player opens the link. What it can play depends on the TV.
///  * **Mirror your screen** is Android's own feature; the app only opens its settings, for everyone.
///
/// Either way the file is streamed by the phone ([CastServer]) through a link that only works for this one title.
enum CastKind { pekTv, dlna }

class CastTarget {
  const CastTarget.pek(SavedTv this.tv)
      : kind = CastKind.pekTv,
        renderer = null;
  const CastTarget.dlna(DlnaRenderer this.renderer)
      : kind = CastKind.dlna,
        tv = null;
  final CastKind kind;
  final SavedTv? tv;
  final DlnaRenderer? renderer;

  String get name => tv?.name ?? renderer?.name ?? 'TV';
  String get host => tv?.host ?? renderer?.host ?? '';
}

enum CastState { idle, starting, playing, paused, ended, failed }

/// The one cast going on (a phone sends one title at a time).
class CastSession extends ChangeNotifier {
  CastSession._();
  static final CastSession instance = CastSession._();

  static const _host = MethodChannel('pek/host');

  CastState state = CastState.idle;
  CastTarget? target;
  Progress? item;
  String error = '';
  double position = 0;
  double duration = 0;

  String _token = '';
  Timer? _poll;
  Timer? _save;
  int _gen = 0;
  bool _sawCast = false;

  bool get active => state != CastState.idle && state != CastState.ended && state != CastState.failed;
  bool isCasting(String id) => active && item?.id == id;

  /// Sends [it] to [t], starting at [startSec]. Returns an error to show, or null when the TV took it.
  Future<String?> start(CastTarget t, Progress it, {double startSec = 0}) async {
    if (it.isTorrent) return 'Torrent streams cannot be sent to a TV yet.';
    await stop();
    final gen = ++_gen;
    target = t;
    item = it;
    error = '';
    position = startSec;
    duration = it.duration;
    state = CastState.starting;
    notifyListeners();
    try {
      if (it.kind == 'movie' && await Api.dvdInfo(it.id) != null) throw const _CastFail('DVDs cannot be sent to a TV yet.');
      var ids = [it.id];
      if (it.kind == 'movie') {
        final parts = await Api.parts(it.id);
        if (parts.length > 1) ids = parts;
      }
      final sources = ids.map(Api.streamUrl).toList();
      final mime = await mimeOf(sources.first);
      if (t.kind == CastKind.dlna) sources.removeRange(1, sources.length); // a DLNA TV takes one link: the first part
      _token = await CastServer.instance.share(sources, ext: CastServer.extForMime(mime));
      final me = await CastServer.localAddressFor(t.host);
      if (me.isEmpty) throw const _CastFail('This device is not on a Wi-Fi network.');
      final links = CastServer.instance.linksFor(_token, me);
      if (gen != _gen) return null;

      if (t.kind == CastKind.pekTv) {
        await _startPek(t.tv!, links, it, startSec);
      } else {
        await _startDlna(t.renderer!, links.first, it, startSec, mime);
      }
      if (gen != _gen) return null;
      state = CastState.playing;
      _keepAwake(true);
      _save = Timer.periodic(const Duration(seconds: 10), (_) => _record());
      notifyListeners();
      return null;
    } on _CastFail catch (e) {
      return _fail(gen, e.message);
    } on DlnaError catch (e) {
      return _fail(gen, '$e');
    } catch (e) {
      return _fail(gen, t.kind == CastKind.dlna ? "The TV didn't answer. Is it on, and on the same Wi-Fi?" : "Couldn't start it on the TV: $e");
    }
  }

  String _fail(int gen, String msg) {
    if (gen == _gen) {
      unawaited(_release());
      state = CastState.failed;
      error = msg;
      notifyListeners();
    }
    return msg;
  }

  Future<void> _startPek(SavedTv tv, List<String> links, Progress it, double startSec) async {
    final rc = RemoteClient.instance;
    if (!await rc.connectTo(tv)) {
      throw _CastFail(rc.state == RemoteState.needPair
          ? 'This phone is no longer paired with ${tv.name}. Pair it again in Remote.'
          : "Couldn't reach ${tv.name}. Is PEK TV open on it, and on the same Wi-Fi?");
    }
    final before = rc.castOk;
    _sawCast = false;
    rc.cast(links, title: it.title, startSec: startSec, meta: {
      'kind': it.kind,
      'title': it.kind == 'episode' ? it.showTitle : it.title,
      'show': it.showTitle,
      'year': it.year,
      'season': it.season,
      'episode': it.episode,
    });
    final until = DateTime.now().add(const Duration(seconds: 10));
    while (rc.castOk == before && rc.castError.isEmpty && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (rc.castError.isNotEmpty) throw _CastFail(rc.castError);
    if (rc.castOk == before) throw _CastFail("${tv.name} didn't answer. Update PEK TV on the TV to the latest version: older versions can't play films sent from a phone.");
    rc.removeListener(_onRemote);
    rc.addListener(_onRemote);
  }

  void _onRemote() {
    final rc = RemoteClient.instance;
    if (target?.kind != CastKind.pekTv || !active) return;
    if (rc.tvCasting) {
      _sawCast = true;
      position = rc.pos.toDouble();
      if (rc.dur > 0) duration = rc.dur.toDouble();
      state = rc.playing ? CastState.playing : CastState.paused;
    } else if (_sawCast) {
      // The film was closed on the TV (Back, or it ended).
      _finish(ended: rc.tvEnded || (duration > 0 && position >= duration - 30));
      return;
    }
    notifyListeners();
  }

  Future<void> _startDlna(DlnaRenderer r, String link, Progress it, double startSec, String mime) async {
    await Dlna.load(r, link, title: it.title, mime: mime.isEmpty ? 'video/x-matroska' : mime);
    await Dlna.play(r);
    if (startSec > 5) {
      // Most TVs only seek once the file is open.
      unawaited(Future<void>.delayed(const Duration(seconds: 3), () async {
        try {
          await Dlna.seek(r, startSec);
        } catch (_) {}
      }));
    }
    var misses = 0;
    var playedOnce = false;
    _poll = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!active || target?.renderer != r) return;
      try {
        final s = await Dlna.state(r);
        final p = await Dlna.position(r);
        misses = 0;
        if (p.position > 0) position = p.position;
        if (p.duration > 0) duration = p.duration;
        if (s == 'PLAYING') {
          playedOnce = true;
          state = CastState.playing;
        } else if (s == 'PAUSED_PLAYBACK') {
          state = CastState.paused;
        } else if ((s == 'STOPPED' || s == 'NO_MEDIA_PRESENT') && playedOnce) {
          _finish(ended: duration > 0 && position >= duration - 30);
          return;
        }
        notifyListeners();
      } catch (_) {
        if (++misses >= 10) {
          error = 'Lost the connection to ${r.name}.';
          _finish(ended: false);
        }
      }
    });
  }

  // ------------------------------------------------------------------------------------------------ controls

  /// The phone remote connection may have dropped (the phone slept, Wi-Fi changed): connect again before a command.
  Future<bool> _pekReady(CastTarget t) async {
    final rc = RemoteClient.instance;
    if (rc.state == RemoteState.ready) return true;
    final ok = await rc.connectTo(t.tv!);
    if (ok) {
      rc.removeListener(_onRemote);
      rc.addListener(_onRemote);
    }
    return ok;
  }

  Future<void> playPause() async {
    final t = target;
    if (t == null || !active) return;
    if (t.kind == CastKind.pekTv) {
      if (await _pekReady(t)) RemoteClient.instance.playPause();
      return;
    }
    try {
      if (state == CastState.playing) {
        await Dlna.pause(t.renderer!);
        state = CastState.paused;
      } else {
        await Dlna.play(t.renderer!);
        state = CastState.playing;
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> seekBy(double d) async {
    var to = position + d;
    if (to < 0) to = 0;
    if (duration > 0 && to > duration - 1) to = duration - 1;
    await seekTo(to);
  }

  Future<void> seekTo(double to) async {
    final t = target;
    if (t == null || !active) return;
    if (t.kind == CastKind.pekTv) {
      if (await _pekReady(t)) RemoteClient.instance.seek(to - position);
    } else {
      try {
        await Dlna.seek(t.renderer!, to);
      } catch (_) {}
    }
    position = to;
    notifyListeners();
  }

  void volume(int dir) {
    if (target?.kind == CastKind.pekTv) RemoteClient.instance.volume(dir);
  }

  /// Stops playing on the TV and closes the link.
  Future<void> stop() async {
    _gen++;
    final t = target;
    if (t != null && active) {
      _record();
      if (t.kind == CastKind.pekTv) {
        if (await _pekReady(t)) RemoteClient.instance.castStop();
      } else {
        try {
          await Dlna.stop(t.renderer!);
        } catch (_) {}
      }
    }
    await _release();
    if (state != CastState.idle) {
      state = CastState.idle;
      notifyListeners();
    }
  }

  void _finish({required bool ended}) {
    _record(finished: ended);
    unawaited(_release());
    state = ended ? CastState.ended : CastState.idle;
    notifyListeners();
  }

  Future<void> _release() async {
    _poll?.cancel();
    _poll = null;
    _save?.cancel();
    _save = null;
    RemoteClient.instance.removeListener(_onRemote);
    _keepAwake(false);
    final tok = _token;
    _token = '';
    if (tok.isNotEmpty) await CastServer.instance.unshare(tok);
  }

  /// The resume point stays on this device, as if it had been watched here.
  void _record({bool finished = false}) {
    final it = item;
    if (it == null || it.id.isEmpty) return;
    final dur = duration > 0 ? duration : it.duration;
    final pos = finished ? dur : position;
    if (pos <= 0 && dur <= 0) return;
    Store.saveProgress(it.at(pos, dur), notify: true);
  }

  /// Android: a notification and Wi-Fi / CPU locks, so the stream keeps going with the phone's screen off.
  void _keepAwake(bool on) {
    if (!PekPlatform.isAndroid) return;
    _host.invokeMethod<void>('castService', {'on': on, 'title': item?.title ?? '', 'device': target?.name ?? ''}).catchError((Object _) {});
  }

  /// The file's type, asked from the library server with a one-byte read.
  static Future<String> mimeOf(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await c.getUrl(Uri.parse(url));
      Api.headersFor(url).forEach(req.headers.set);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final res = await req.close().timeout(const Duration(seconds: 8));
      await res.drain<void>();
      if (res.statusCode == 404) throw const _CastFail('The file is missing from the library.');
      if (res.statusCode >= 400) throw _CastFail("The library couldn't open the file (error ${res.statusCode}).");
      return res.headers.contentType?.mimeType ?? '';
    } finally {
      c.close(force: true);
    }
  }
}

class _CastFail implements Exception {
  const _CastFail(this.message);
  final String message;
}

// ==================================================================================================== screens

/// Whether "Play on TV" is offered on this device: not on a TV itself.
bool castOffered(BuildContext context) => !context.pek.tvDevice;

/// The "Play on TV" button for a detail page. It turns into "Playing on <TV>" while this title is on a TV.
class CastButton extends StatelessWidget {
  const CastButton({super.key, required this.item, this.startSec = 0});
  final Progress item;
  final double startSec;

  @override
  Widget build(BuildContext context) {
    if (!castOffered(context)) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: CastSession.instance,
      builder: (context, _) {
        final s = CastSession.instance;
        final on = s.isCasting(item.id);
        return PekButton(
          label: on ? 'Playing on ${s.target?.name ?? 'TV'}' : 'Play on TV',
          leading: Icon(on ? Icons.cast_connected : Icons.cast, size: 18),
          onTap: () => on ? openCastControls(context) : showCastPicker(context, item, startSec: startSec),
        );
      },
    );
  }
}

/// PEK Cloud check: true when Play on TV may be used, otherwise explains why (sign in, or upgrade) and returns false.
Future<bool> castAllowed(BuildContext context) async {
  if (Cloud.entitled) return true;
  if (!Cloud.linked) {
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Play on TV'),
        content: const Text('Play on TV is part of PEK Cloud. Sign in to your PEK account first.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Not now')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Sign in')),
        ],
      ),
    );
    if (go == true && context.mounted) {
      await Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => const AccountScreen(mode: AccountMode.signIn)));
    }
    return Cloud.entitled;
  }
  if (await Cloud.refreshPlan()) return true;
  if (!context.mounted) return false;
  await showUpgradeDialog(context, why: 'Play on TV (send films and episodes from this device to your TV) is part of PEK Cloud.');
  return Cloud.entitled;
}

/// Opens Android's own screen mirroring ("Cast screen" / "Smart View"). Free: it is the phone's feature, not the app's.
Future<void> openScreenMirroring(BuildContext context) async {
  bool ok = false;
  try {
    ok = await const MethodChannel('pek/host').invokeMethod<bool>('openCastSettings') ?? false;
  } catch (_) {}
  if (!ok && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
      content: Text('Open your phone\'s quick settings and tap "Cast", "Screen cast" or "Smart View" to mirror your screen.'),
    ));
  }
}

/// The list of TVs to send [item] to.
Future<void> showCastPicker(BuildContext context, Progress item, {double startSec = 0}) async {
  await RemoteClient.instance.load();
  if (!context.mounted) return;
  final picked = await showModalBottomSheet<CastTarget>(
    context: context,
    isScrollControlled: true,
    backgroundColor: context.pek.tokens.glassStrong,
    builder: (_) => _CastPicker(item: item),
  );
  if (picked == null || !context.mounted) return;
  if (!await castAllowed(context) || !context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  unawaited(openCastControls(context));
  final err = await CastSession.instance.start(picked, item, startSec: startSec);
  if (err != null) messenger?.showSnackBar(SnackBar(content: Text(err)));
}

Future<void> openCastControls(BuildContext context) =>
    Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => const CastControlScreen()));

class _CastPicker extends StatefulWidget {
  const _CastPicker({required this.item});
  final Progress item;

  @override
  State<_CastPicker> createState() => _CastPickerState();
}

class _CastPickerState extends State<_CastPicker> {
  List<DlnaRenderer> _dlna = const [];
  bool _searching = false;

  @override
  void initState() {
    super.initState();
    unawaited(_search());
  }

  Future<void> _search() async {
    setState(() => _searching = true);
    final found = await Dlna.discover();
    if (!mounted) return;
    setState(() {
      _dlna = found;
      _searching = false;
    });
  }

  Future<void> _pairTv() async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (c) => Scaffold(
          appBar: AppBar(title: const Text('Pair a TV')),
          body: RemotePage(padding: EdgeInsets.all(c.pek.rem)),
        ),
      ),
    );
    await RemoteClient.instance.load();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final saved = RemoteClient.instance.saved;
    final locked = !Cloud.entitled;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: p.size.height * 0.8),
        child: ListView(
          shrinkWrap: true,
          padding: EdgeInsets.all(rem),
          children: [
            Text('Play on TV', style: TextStyle(fontSize: 1.25 * rem, fontWeight: FontWeight.w700)),
            SizedBox(height: 0.25 * rem),
            Text(widget.item.title, style: TextStyle(color: t.textMuted), maxLines: 1, overflow: TextOverflow.ellipsis),
            if (locked)
              Padding(
                padding: EdgeInsets.only(top: 0.5 * rem),
                child: Text('Part of PEK Cloud.', style: TextStyle(color: t.accent, fontWeight: FontWeight.w600)),
              ),
            SizedBox(height: 0.75 * rem),
            Section(
              title: 'TVs with PEK TV',
              hint: 'Paired with this phone in Remote. Subtitles and sound settings work as usual.',
              children: [
                for (final tv in saved)
                  ListRow(
                    leading: const Icon(Icons.tv),
                    title: tv.name,
                    subtitle: tv.host,
                    onTap: () => Navigator.pop(context, CastTarget.pek(tv)),
                  ),
                ListRow(leading: const Icon(Icons.add), title: saved.isEmpty ? 'Pair a TV' : 'Pair another TV', subtitle: 'Open PEK TV on the TV, then Remote > Pair a phone', onTap: _pairTv),
              ],
            ),
            SizedBox(height: 0.75 * rem),
            Section(
              title: 'Smart TVs (DLNA)',
              hint: "The TV's own player plays the file. Not every TV can play every file type.",
              children: [
                for (final r in _dlna)
                  ListRow(
                    leading: const Icon(Icons.connected_tv),
                    title: r.name,
                    subtitle: r.model.isEmpty ? r.host : '${r.model} · ${r.host}',
                    onTap: () => Navigator.pop(context, CastTarget.dlna(r)),
                  ),
                if (_searching)
                  const ListRow(leading: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)), title: 'Looking for TVs…')
                else
                  ListRow(
                    leading: const Icon(Icons.refresh),
                    title: _dlna.isEmpty ? 'No smart TVs found · search again' : 'Search again',
                    subtitle: _dlna.isEmpty ? 'Turn the TV on and check it is on the same Wi-Fi.' : '',
                    onTap: _search,
                  ),
              ],
            ),
            if (PekPlatform.isAndroid) ...[
              SizedBox(height: 0.75 * rem),
              Section(
                title: 'Mirror your screen',
                hint: "Android's own screen casting shows everything on the phone's screen on the TV.",
                children: [
                  ListRow(leading: const Icon(Icons.screen_share), title: 'Open screen casting', onTap: () => openScreenMirroring(context)),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The phone as the remote for what is playing on the TV.
class CastControlScreen extends StatelessWidget {
  const CastControlScreen({super.key});

  static String _fmt(double s) {
    final v = s.isFinite && s > 0 ? s.floor() : 0;
    final h = v ~/ 3600, m = v % 3600 ~/ 60, sec = v % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(sec)}' : '$m:${two(sec)}';
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    return Scaffold(
      backgroundColor: t.bg,
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, foregroundColor: t.text, title: const Text('Play on TV')),
      body: ListenableBuilder(
        listenable: CastSession.instance,
        builder: (context, _) {
          final s = CastSession.instance;
          final name = s.target?.name ?? 'TV';
          final status = switch (s.state) {
            CastState.starting => 'Starting on $name…',
            CastState.playing => 'Playing on $name',
            CastState.paused => 'Paused on $name',
            CastState.ended => 'Finished on $name',
            CastState.failed => s.error,
            CastState.idle => s.error.isNotEmpty ? s.error : 'Not playing on a TV.',
          };
          final canControl = s.state == CastState.playing || s.state == CastState.paused;
          final dur = s.duration > 0 ? s.duration : 0.0;
          return SingleChildScrollView(
            padding: EdgeInsets.all(1.5 * rem),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Icon(s.target?.kind == CastKind.dlna ? Icons.connected_tv : Icons.cast_connected, size: 5 * rem, color: t.accent),
              SizedBox(height: rem),
              Text(s.item?.title ?? '', textAlign: TextAlign.center, style: TextStyle(fontSize: 1.4 * rem, fontWeight: FontWeight.w800)),
              SizedBox(height: 0.4 * rem),
              Text(status, textAlign: TextAlign.center, style: TextStyle(color: t.textMuted)),
              if (s.state == CastState.starting)
                Padding(padding: EdgeInsets.only(top: rem), child: const Center(child: CircularProgressIndicator())),
              SizedBox(height: 1.5 * rem),
              if (dur > 0) ...[
                Slider(
                  value: s.position.clamp(0.0, dur),
                  max: dur,
                  onChanged: canControl ? (_) {} : null,
                  onChangeEnd: canControl ? (v) => s.seekTo(v) : null,
                ),
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                  Text(_fmt(s.position), style: TextStyle(color: t.textMuted)),
                  Text(_fmt(dur), style: TextStyle(color: t.textMuted)),
                ]),
              ],
              SizedBox(height: rem),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(iconSize: 2.4 * rem, tooltip: 'Back 10 seconds', onPressed: canControl ? () => s.seekBy(-10) : null, icon: const Icon(Icons.replay_10)),
                SizedBox(width: rem),
                IconButton.filled(
                  iconSize: 3.2 * rem,
                  tooltip: s.state == CastState.playing ? 'Pause' : 'Play',
                  onPressed: canControl ? s.playPause : null,
                  icon: Icon(s.state == CastState.playing ? Icons.pause : Icons.play_arrow),
                ),
                SizedBox(width: rem),
                IconButton(iconSize: 2.4 * rem, tooltip: 'Forward 30 seconds', onPressed: canControl ? () => s.seekBy(30) : null, icon: const Icon(Icons.forward_30)),
              ]),
              if (s.target?.kind == CastKind.pekTv) ...[
                SizedBox(height: 0.5 * rem),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  IconButton(tooltip: 'Quieter', onPressed: canControl ? () => s.volume(-1) : null, icon: const Icon(Icons.volume_down)),
                  IconButton(tooltip: 'Mute', onPressed: canControl ? () => s.volume(0) : null, icon: const Icon(Icons.volume_off)),
                  IconButton(tooltip: 'Louder', onPressed: canControl ? () => s.volume(1) : null, icon: const Icon(Icons.volume_up)),
                ]),
              ],
              SizedBox(height: 1.5 * rem),
              if (s.active)
                PekButton(label: 'Stop playing on TV', primary: true, onTap: () async {
                  await s.stop();
                  if (context.mounted) Navigator.maybePop(context);
                })
              else
                PekButton(label: 'Close', onTap: () => Navigator.maybePop(context)),
              if (s.target?.kind == CastKind.dlna) ...[
                SizedBox(height: rem),
                Text('Keep PEK TV running on this device while you watch: the film is streamed from here.',
                    textAlign: TextAlign.center, style: TextStyle(color: t.textMuted, fontSize: 0.85 * rem)),
              ],
            ]),
          );
        },
      ),
    );
  }
}
