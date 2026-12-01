import 'package:flutter/material.dart';

import 'api.dart';
import 'art_cache.dart';
import 'cast.dart';
import 'dvd.dart';
import 'fix_match.dart';
import 'library_match.dart';
import 'player.dart';
import 'recs.dart' show RecFeed;
import 'ratings.dart';
import 'store.dart';
import 'tokens.dart';
import 'weather.dart' show weatherActions;
import 'torrent.dart';
import 'watched.dart';
import 'widgets.dart';

/// Opens the player. [resume] makes the player record progress for Resume Watching.
///
/// For an episode the player also offers the next one near the end ("Up next"): [nextFor] says which, and when it is left out the
/// show is looked up here from the item's show title.
Future<void> playMedia(BuildContext context, Progress item, {double startSec = 0, Progress? Function(Progress current)? nextFor}) async {
  // A resume point that came from a torrent (here or on another device) starts the same release again.
  if (item.isTorrent) {
    await playTorrent(context, track: item, startSec: startSec);
    return;
  }
  // A DVD (folder or .iso in the library) is opened by libmpv's DVD support, not streamed as one file (dvd.dart).
  if (item.kind == 'movie' && !item.id.startsWith('tor:')) {
    final raw = await Api.dvdInfo(item.id);
    if (raw != null) {
      if (!context.mounted) return;
      await playDvd(context, item, DvdInfo.fromJson(raw), startSec: startSec);
      return;
    }
  }
  // A movie split over several files (Disk1 / Disk2, CD1 / CD2, Part 1 / Part 2) plays as one film: the library lists the first file
  // only, and all of them are opened together.
  var streamUrl = Api.streamUrl(item.id);
  if (item.kind == 'movie' && !item.id.startsWith('tor:')) {
    final ids = await Api.parts(item.id);
    if (ids.length > 1) streamUrl = Api.joinedStreamUrl(ids);
  }
  var resolver = nextFor;
  if (resolver == null && item.kind == 'episode' && item.showTitle.isNotEmpty) {
    try {
      final shows = await Api.shows();
      final show = shows.where((s) => s.title == item.showTitle).firstOrNull;
      if (show != null) resolver = (cur) => nextEpisodeItem(show, cur.id);
    } catch (_) {}
  }
  if (!context.mounted) return;
  await Navigator.push(
    context,
    MaterialPageRoute<void>(builder: (_) => PlayerScreen(url: streamUrl, title: item.title, startSec: startSec, resume: item, nextFor: resolver)),
  );
}

/// Pressing something you stopped partway (Continue Watching, Watch History) opens the same page as holding it
/// ([showResumePreview]): picture, description, Continue / Start over.
Future<void> playResumeOrStart(BuildContext context, Progress item) => showResumePreview(context, item);

/// Press and hold (touch, or the held centre button on a remote) on something you stopped partway: a page with its picture
/// (the still for an episode), its description, and Continue / Start over.
Future<void> showResumePreview(BuildContext context, Progress item) async {
  final from = await Navigator.push<double>(
    context,
    MaterialPageRoute<double>(builder: (_) => ResumePreviewScreen(item: item)),
  );
  if (from == null || !context.mounted) return;
  await playMedia(context, item, startSec: from);
}

/// An in-progress episode (Continue Watching) shows its own picture, the still from that episode, not the show's poster.
bool resumeShowsStill(Progress r) => r.kind == 'episode' && (r.season > 0 && r.episode > 0);

/// The picture for a Continue Watching item: an episode's still when one is known, otherwise the show / movie poster
/// (a stream a plugin started falls back to the picture it brought).
Future<Details> resumeArt(Progress r) async {
  try {
    if (resumeShowsStill(r)) {
      final show = r.showTitle.isNotEmpty ? r.showTitle : r.title.replaceAll(RegExp(r'\s*S\d{1,2}E\d{1,3}\b.*$', caseSensitive: false), '').trim();
      var still = '';
      if (!r.isTorrent && r.id.isNotEmpty) {
        still = (await Api.episodeDetails(show, r.season, r.episode)).still;
      }
      if (still.isEmpty && show.isNotEmpty) {
        still = (await RecFeed.lookupEpisode(show, r.season, r.episode))?.still ?? '';
      }
      if (still.isNotEmpty) return Details(overview: '', poster: still);
    }
  } catch (_) {}
  if (r.isTorrent || r.id.isEmpty) return Details(overview: '', poster: r.image);
  return r.kind == 'movie' ? Api.movieDetails(r.id) : Api.showDetails(r.showTitle);
}

final Map<String, Future<Details>> _resumeArtCache = {};

/// [resumeArt] as the same future every time the screen is built (so a card does not flash and ask again), and the library's
/// own lookup untouched for anything that is not an episode.
Future<Details> resumeArtFor(Progress r) {
  if (!resumeShowsStill(r)) {
    if (r.isTorrent || r.id.isEmpty) return Future.value(Details(overview: '', poster: r.image));
    return r.kind == 'movie' ? Api.movieDetails(r.id) : Api.showDetails(r.showTitle);
  }
  final k = '${r.id}|${r.showTitle}|${r.season}|${r.episode}|${r.image}';
  return _resumeArtCache.putIfAbsent(k, () {
    final f = resumeArt(r);
    f.then((d) {
      if (d.poster.isEmpty) _resumeArtCache.remove(k); // nothing found (offline?): ask again next time
    }, onError: (_) => _resumeArtCache.remove(k));
    return f;
  });
}

/// The library item a Watch History entry stands for (something finished), or null when it is not in the library
/// (a plugin or Trakt watch). Titles are lined up the same way Trakt imports are ([LibraryMatch]).
Future<Progress?> libraryItemForHistory(HistoryEntry e) async {
  try {
    if (e.kind == 'movie') {
      final m = await LibraryMatch.movieFor(e.title, e.year);
      return m == null ? null : movieItem(m);
    }
    final name = await LibraryMatch.showFor(e.title);
    if (name == null) return null;
    final shows = await Api.shows();
    for (final s in shows) {
      if (s.title != name) continue;
      for (final se in s.seasons) {
        for (final ep in se.episodes) {
          if (ep.season == e.season && ep.episode == e.episode) return episodeItem(s, ep);
        }
      }
    }
  } catch (_) {}
  return null;
}

/// Pressing something in Watch History's Finished list: the same page as Continue Watching (picture, description), with Play.
/// Something that is not in the library shows the same page without the Play button.
Future<void> showFinishedPreview(BuildContext context, HistoryEntry e) async {
  final lib = await libraryItemForHistory(e);
  if (!context.mounted) return;
  final item = lib ??
      Progress(
        id: '',
        title: e.kind == 'episode' ? e.label.replaceFirst(' \u00b7 ', ' ') : e.title,
        kind: e.kind,
        position: 0,
        duration: 0,
        updated: 0,
        showTitle: e.kind == 'episode' ? e.title : '',
        year: e.year,
        season: e.season,
        episode: e.episode,
      );
  final from = await Navigator.push<double>(
    context,
    MaterialPageRoute<double>(builder: (_) => ResumePreviewScreen(item: item, canPlay: lib != null)),
  );
  if (from == null || lib == null || !context.mounted) return;
  await playMedia(context, lib, startSec: from);
}

/// The poster for a Finished row: the library's artwork when the title is in the library, else TMDb by name.
Future<Details> finishedArt(HistoryEntry e) async {
  const none = Details(overview: '', poster: '');
  try {
    if (e.kind == 'movie') {
      final m = await LibraryMatch.movieFor(e.title, e.year);
      if (m != null) {
        final d = await Api.movieDetails(m.id);
        if (d.poster.isNotEmpty) return d;
      }
      return await RecFeed.lookup(e.title, year: e.year) ?? none;
    }
    final name = await LibraryMatch.showFor(e.title);
    if (name != null) {
      final d = await Api.showDetails(name);
      if (d.poster.isNotEmpty) return d;
    }
    return await RecFeed.lookup(e.title, tv: true) ?? none;
  } catch (_) {
    return none;
  }
}

class _Preview {
  const _Preview({this.heading = '', this.overview = '', this.image = '', this.wide = false});
  final String heading; // an episode's own title
  final String overview;
  final String image;
  final bool wide; // a 16:9 still (episode) rather than a poster
}

class ResumePreviewScreen extends StatelessWidget {
  const ResumePreviewScreen({super.key, required this.item, this.canPlay = true});
  final Progress item;

  /// false = the title is not in the library (a plugin or Trakt watch): the page only shows what it is.
  final bool canPlay;

  Future<_Preview> _load() async {
    var found = _Preview(image: item.image);
    try {
      if (!item.isTorrent && item.id.isNotEmpty) {
        if (item.kind == 'episode' && item.showTitle.isNotEmpty && item.season > 0 && item.episode > 0) {
          final e = await Api.episodeDetails(item.showTitle, item.season, item.episode);
          found = _Preview(heading: e.name, overview: e.overview, image: e.still.isNotEmpty ? e.still : item.image, wide: e.still.isNotEmpty);
        } else if (item.kind == 'movie') {
          final d = await Api.movieDetails(item.id);
          found = _Preview(overview: d.overview, image: d.poster.isNotEmpty ? d.poster : item.image);
        } else if (item.showTitle.isNotEmpty) {
          final d = await Api.showDetails(item.showTitle);
          found = _Preview(overview: d.overview, image: d.poster.isNotEmpty ? d.poster : item.image);
        }
      }
    } catch (_) {}
    if (found.overview.isNotEmpty) return found;
    // Nothing from the library: a stream a plugin or torrent started (or a Trakt watch) has no entry in it, and a library
    // title can come back without a synopsis. Ask TMDb by name instead.
    try {
      final isEpisode = item.kind == 'episode';
      final raw = isEpisode
          ? (item.showTitle.isNotEmpty ? item.showTitle : item.title.replaceAll(RegExp(r'\s*S\d{1,2}E\d{1,3}\b.*$', caseSensitive: false), ''))
          : ('${item.torrent?['title'] ?? ''}'.trim().isNotEmpty ? '${item.torrent!['title']}' : item.title);
      final yearTag = RegExp(r'\s*\((\d{4})\)\s*$').firstMatch(raw);
      final name = yearTag == null ? raw.trim() : raw.substring(0, yearTag.start).trim();
      final year = item.year > 0 ? item.year : (yearTag == null ? 0 : int.parse(yearTag.group(1)!));
      if (name.isEmpty) return found;
      if (isEpisode && item.season > 0 && item.episode > 0) {
        final e = await RecFeed.lookupEpisode(name, item.season, item.episode);
        if (e != null && e.overview.isNotEmpty) {
          final still = found.image.isEmpty && e.still.isNotEmpty;
          return _Preview(heading: found.heading.isNotEmpty ? found.heading : e.name, overview: e.overview, image: still ? e.still : found.image, wide: found.wide || still);
        }
      }
      final d = await RecFeed.lookup(name, year: year, tv: isEpisode);
      if (d != null) {
        return _Preview(heading: found.heading, overview: d.overview, image: found.image.isNotEmpty ? found.image : d.poster, wide: found.wide);
      }
    } catch (_) {}
    return found;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final canResume = item.position >= 15;
    final frac = item.duration > 0 ? (item.position / item.duration).clamp(0.0, 1.0) : 0.0;
    final load = _load();
    Widget noPicture() => Center(child: Icon(Icons.movie_outlined, color: t.textMuted, size: 2.5 * rem));
    Widget picture(_Preview? d) {
      final url = d?.image ?? '';
      final wide = d?.wide ?? (item.kind == 'episode');
      final art = ColoredBox(
        color: t.surface,
        child: url.startsWith('http')
            ? ArtImage(url, fit: BoxFit.cover, cacheWidth: 800, errorBuilder: (_, __, ___) => noPicture())
            : noPicture(),
      );
      return ClipRRect(
        borderRadius: BorderRadius.circular(t.radius),
        child: Stack(children: [
          AspectRatio(aspectRatio: wide ? 16 / 9 : 2 / 3, child: art),
          if (frac > 0)
            Positioned(left: 0, right: 0, bottom: 0, child: LinearProgressIndicator(value: frac, minHeight: 5, color: t.accent, backgroundColor: Colors.black54)),
        ]),
      );
    }

    final body = FutureBuilder<_Preview>(
      future: load,
      builder: (_, snap) {
        final d = snap.data;
        final done = snap.connectionState == ConnectionState.done;
        final overview = d?.overview ?? '';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(item.title, style: TextStyle(fontSize: 1.5 * rem, fontWeight: FontWeight.w800, height: 1.15)),
            if ((d?.heading ?? '').isNotEmpty) ...[
              SizedBox(height: 0.25 * rem),
              Text(d!.heading, style: TextStyle(color: t.accent, fontWeight: FontWeight.w700)),
            ],
            SizedBox(height: 0.4 * rem),
            if (item.position > 0 || item.duration > 0) ...[
              Text(
                item.duration > 0 ? '${_fmt(item.position)} of ${_fmt(item.duration)} watched' : 'Stopped at ${_fmt(item.position)}',
                style: TextStyle(color: t.textMuted, fontSize: 0.9 * rem),
              ),
              SizedBox(height: 0.75 * rem),
            ] else
              SizedBox(height: 0.35 * rem),
            // The whole description: no line limit here.
            Text(overview.isNotEmpty ? overview : (done ? 'No description available.' : 'Loading...'), style: TextStyle(color: t.textMuted, height: 1.4)),
            SizedBox(height: 1.25 * rem),
            if (canPlay)
              Wrap(spacing: 0.75 * rem, runSpacing: 0.75 * rem, children: [
                PekButton(label: canResume ? 'Continue from ${_fmt(item.position)}' : 'Play', primary: true, autofocus: true, onTap: () => Navigator.pop(context, canResume ? item.position : 0.0)),
                if (canResume) PekButton(label: 'Start over', onTap: () => Navigator.pop(context, 0.0)),
              ])
            else
              Text('This one is not in your library, so there is nothing to play here.', style: TextStyle(color: t.textMuted, fontSize: 0.9 * rem)),
          ],
        );
      },
    );
    final pic = FutureBuilder<_Preview>(future: load, builder: (_, snap) => picture(snap.data));
    final portrait = item.kind != 'episode' || item.isTorrent;
    return Scaffold(
      backgroundColor: t.bg,
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, foregroundColor: t.text, title: Text(item.showTitle.isNotEmpty ? item.showTitle : item.title), actions: weatherActions(context)),
      body: p.narrow
          ? SingleChildScrollView(
              padding: EdgeInsets.all(rem),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (portrait) Center(child: SizedBox(width: p.size.width * 0.5, child: pic)) else pic,
                SizedBox(height: rem),
                body,
              ]),
            )
          : Padding(
              padding: EdgeInsets.fromLTRB(2 * rem + p.safeX, rem, 2 * rem + p.safeX, rem),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: (portrait ? 14 : 26) * rem, child: pic),
                SizedBox(width: 2 * rem),
                Expanded(child: SingleChildScrollView(child: body)),
              ]),
            ),
    );
  }
}

/// The episode after [currentId] in [show]: the rest of the season, then the next season. Specials never come "next".
Progress? nextEpisodeItem(Show show, String currentId) {
  final flat = <Episode>[
    for (final s in show.seasons)
      if (s.number > 0) ...s.episodes,
  ]..sort((a, b) => a.season != b.season ? a.season - b.season : a.episode - b.episode);
  final i = flat.indexWhere((e) => e.id == currentId);
  if (i < 0 || i + 1 >= flat.length) return null;
  return episodeItem(show, flat[i + 1]);
}

Progress movieItem(Movie m) => Progress(id: m.id, title: m.title, kind: 'movie', position: 0, duration: 0, updated: 0, year: m.year);

Progress episodeItem(Show s, Episode e) {
  final label = 'S${e.season.toString().padLeft(2, '0')}E${e.episode.toString().padLeft(2, '0')}';
  return Progress(id: e.id, title: '${s.title} $label', kind: 'episode', position: 0, duration: 0, updated: 0, showTitle: s.title, season: e.season, episode: e.episode);
}

/// Is this episode in Watch History?
bool episodeWatched(Show s, Episode e) => Store.isWatched(kind: 'episode', showTitle: s.title, season: e.season, episode: e.episode);

bool movieWatched(Movie m) => Store.isWatched(kind: 'movie', title: m.title, year: m.year);

/// Every episode of [seasons] is watched (and there is at least one): the web UI's `allSeen`.
bool seasonsWatched(Show s, Iterable<Season> seasons) {
  var any = false;
  for (final se in seasons) {
    for (final e in se.episodes) {
      any = true;
      if (!episodeWatched(s, e)) return false;
    }
  }
  return any;
}

class MovieScreen extends StatelessWidget {
  const MovieScreen({super.key, required this.movie});
  final Movie movie;

  // Fix match (or a rescan) can change this movie's poster and synopsis: the page reads them again when the server says so.
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(valueListenable: Api.artRevision, builder: (context, _, __) => _page(context));

  Widget _page(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final details = Api.movieDetails(movie.id);
    final title = movie.year > 0 ? '${movie.title} (${movie.year})' : movie.title;
    final poster = SizedBox(
      width: p.narrow ? p.size.width * 0.5 : 14 * rem,
      child: AspectRatio(aspectRatio: 2 / 3, child: ClipRRect(borderRadius: BorderRadius.circular(t.radius), child: PosterImage(poster: details, title: movie.title, width: 480))),
    );
    final info = ValueListenableBuilder<int>(
      valueListenable: Store.changed,
      builder: (context, _, __) {
        final saved = Store.progressFor(movie.id);
        final fav = Store.isFavorite('m:${movie.id}');
        final seen = movieWatched(movie);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: TextStyle(fontSize: (p.narrow ? 1.7 : 2.3) * rem, fontWeight: FontWeight.w800, height: 1.15)),
            if (Ratings.of(movie.title, movie.year) > 0) ...[
              SizedBox(height: 0.35 * rem),
              StarDisplay(value: Ratings.of(movie.title, movie.year)),
            ],
            SizedBox(height: 0.75 * rem),
            FutureBuilder<Details>(future: details, builder: (_, snap) => Text(snap.data?.overview ?? '', style: TextStyle(color: t.textMuted, height: 1.4))),
            SizedBox(height: 1.25 * rem),
            Wrap(spacing: 0.75 * rem, runSpacing: 0.75 * rem, children: [
              if (saved != null) ...[
                PekButton(label: 'Continue ${_fmt(saved.position)}', primary: true, autofocus: true, onTap: () => playMedia(context, movieItem(movie), startSec: saved.position)),
                PekButton(label: 'Start over', onTap: () => playMedia(context, movieItem(movie))),
              ] else
                PekButton(label: 'Play', primary: true, autofocus: true, onTap: () => playMedia(context, movieItem(movie))),
              CastButton(item: movieItem(movie), startSec: saved?.position ?? 0),
              PekButton(label: fav ? '\u2665 Favorited' : '\u2661 Favorite', onTap: () => Store.toggleFavorite(Favorite.movie(movie.id, movie.title, movie.year))),
              PekButton(label: seen ? '\u2713 Watched \u00b7 mark as unwatched' : 'Mark as watched', onTap: () => Watched.set([movieItem(movie)], !seen)),
              PekButton(label: 'Fix match', onTap: () => openFixMatch(context, movie: true, key: movie.id, title: movie.title, year: movie.year)),
            ]),
            SizedBox(height: 1.25 * rem),
            RatingPanel(title: movie.title, year: movie.year),
          ],
        );
      },
    );
    final top = kToolbarHeight + MediaQuery.paddingOf(context).top; // wide screens: the page runs up behind the app bar
    return Scaffold(
      backgroundColor: t.bg,
      extendBodyBehindAppBar: !p.narrow,
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, foregroundColor: t.text, actions: weatherActions(context)),
      body: p.narrow
          ? SingleChildScrollView(padding: EdgeInsets.all(rem), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Center(child: poster), SizedBox(height: rem), info]))
          : BackdropHeader(
              details: details,
              child: Padding(
                padding: EdgeInsets.fromLTRB(2 * rem + p.safeX, top + 0.5 * rem, 2 * rem + p.safeX, rem),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [poster, SizedBox(width: 2 * rem), Expanded(child: SingleChildScrollView(child: info))]),
              ),
            ),
    );
  }
}

String _fmt(double s) {
  final t = s.floor();
  final h = t ~/ 3600, m = (t % 3600) ~/ 60, sec = t % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '${two(m)}:${two(sec)}';
}

class ShowScreen extends StatefulWidget {
  const ShowScreen({super.key, required this.show});
  final Show show;
  @override
  State<ShowScreen> createState() => _ShowScreenState();
}

class _ShowScreenState extends State<ShowScreen> {
  int _season = 0;

  // Fix match (or a rescan) can change this show's poster and synopsis: the page reads them again when the server says so.
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(valueListenable: Api.artRevision, builder: (context, _, __) => _page(context));

  Widget _page(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final show = widget.show;
    final details = Api.showDetails(show.title);
    final seasons = show.seasons;
    final episodes = seasons.isEmpty ? const <Episode>[] : seasons[_season].episodes;
    final wide = !p.narrow;
    final top = kToolbarHeight + MediaQuery.paddingOf(context).top; // wide screens: the page runs up behind the app bar
    return Scaffold(
      backgroundColor: t.bg,
      extendBodyBehindAppBar: wide,
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, foregroundColor: t.text, title: wide ? null : Text(show.title), actions: weatherActions(context)),
      body: ValueListenableBuilder<int>(
        valueListenable: Store.changed,
        builder: (context, _, __) {
          final fav = Store.isFavorite('s:${show.title}');
          final allSeen = seasonsWatched(show, seasons);
          final seasonSeen = seasons.isNotEmpty && seasonsWatched(show, [seasons[_season]]);
          final overview = FutureBuilder<Details>(future: details, builder: (_, snap) => ExpandableText(snap.data?.overview ?? '', maxLines: 4));
          final actions = Wrap(spacing: 0.75 * rem, runSpacing: 0.5 * rem, children: [
            PekButton(compact: true, label: fav ? '\u2665 Favorited' : '\u2661 Favorite', onTap: () => Store.toggleFavorite(Favorite.show(show.title))),
            PekButton(
              compact: true,
              label: allSeen ? 'Mark show as unwatched' : 'Mark show as watched',
              onTap: () => Watched.set([for (final se in seasons) for (final e in se.episodes) episodeItem(show, e)], !allSeen),
            ),
            if (seasons.isNotEmpty)
              PekButton(
                compact: true,
                label: seasonSeen ? 'Mark season as unwatched' : 'Mark season as watched',
                onTap: () => Watched.set([for (final e in episodes) episodeItem(show, e)], !seasonSeen),
              ),
            PekButton(compact: true, label: 'Fix match', onTap: () => openFixMatch(context, movie: false, key: show.title, title: show.title)),
          ]);
          // Wide screens (TV): poster, big title, synopsis and buttons side by side. Phones keep the plain list.
          final header = wide
              ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(
                    width: 12 * rem,
                    child: AspectRatio(aspectRatio: 2 / 3, child: ClipRRect(borderRadius: BorderRadius.circular(t.radius), child: PosterImage(poster: details, title: show.title, width: 480))),
                  ),
                  SizedBox(width: 2 * rem),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(show.title, style: TextStyle(fontSize: 2.3 * rem, fontWeight: FontWeight.w800, height: 1.15)),
                      SizedBox(height: 0.75 * rem),
                      overview,
                      SizedBox(height: 1 * rem),
                      actions,
                    ]),
                  ),
                ])
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [overview, SizedBox(height: 0.75 * rem), actions]);
          final list = ListView(
            padding: EdgeInsets.fromLTRB(wide ? 2 * rem + p.safeX : rem + p.safeX, wide ? top + 0.5 * rem : 0, wide ? 2 * rem + p.safeX : rem + p.safeX, rem),
            children: [
              header,
              SizedBox(height: 0.75 * rem),
              RatingPanel(title: show.title, kind: 'show'),
              SizedBox(height: 0.75 * rem),
              SizedBox(
                height: 2.75 * rem,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: seasons.length,
                  separatorBuilder: (_, __) => SizedBox(width: 0.5 * rem),
                  itemBuilder: (_, i) => PekButton(
                    compact: true,
                    primary: i == _season,
                    autofocus: i == 0,
                    label: (seasons[i].number == 0 ? 'Specials' : 'Season ${seasons[i].number}') + (seasonsWatched(show, [seasons[i]]) ? ' \u2713' : ''),
                    onTap: () => setState(() => _season = i),
                  ),
                ),
              ),
              SizedBox(height: 0.75 * rem),
              for (final e in episodes) _episodeRow(context, show, e),
            ],
          );
          return wide ? BackdropHeader(details: details, child: list) : list;
        },
      ),
    );
  }

  Widget _episodeRow(BuildContext context, Show show, Episode e) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final label = 'S${e.season.toString().padLeft(2, '0')}E${e.episode.toString().padLeft(2, '0')}';
    final saved = Store.progressFor(e.id);
    final seen = episodeWatched(show, e);
    return Padding(
      padding: EdgeInsets.only(bottom: 0.5 * rem),
      child: PekFocusable(
        radius: 12,
        background: t.surface,
        borderColor: t.border,
        padding: EdgeInsets.symmetric(horizontal: rem, vertical: 0.7 * rem),
        // Opens the episode page (picture, full synopsis, Play / Continue); Play is on that page.
        onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => EpisodeScreen(show: show, episode: e))),
        // Press and hold: mark this one episode watched / unwatched (the season and show buttons above do many at once).
        onLongPress: () => Watched.set([episodeItem(show, e)], !seen),
        child: Row(children: [
          Icon(Icons.play_circle_outline, color: t.accent, size: 1.5 * rem),
          SizedBox(width: 0.75 * rem),
          Expanded(child: Text('$label  ${e.filename}', maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (saved != null) Text(_fmt(saved.position), style: TextStyle(color: t.textMuted, fontSize: 0.85 * rem)),
          if (seen) Padding(padding: EdgeInsets.only(left: 0.5 * rem), child: Icon(Icons.check_circle, color: t.accent, size: 1.25 * rem)),
        ]),
      ),
    );
  }
}

/// A synopsis cut to [maxLines] with a "Show more" / "Show less" switch (shown only when the text really is cut).
class ExpandableText extends StatefulWidget {
  const ExpandableText(this.text, {super.key, this.maxLines = 4});
  final String text;
  final int maxLines;

  @override
  State<ExpandableText> createState() => _ExpandableTextState();
}

class _ExpandableTextState extends State<ExpandableText> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    if (widget.text.isEmpty) return const SizedBox.shrink();
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final style = TextStyle(color: t.textMuted, height: 1.4);
    return LayoutBuilder(builder: (context, c) {
      final painter = TextPainter(
        text: TextSpan(text: widget.text, style: DefaultTextStyle.of(context).style.merge(style)),
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: widget.maxLines,
      )..layout(maxWidth: c.maxWidth);
      final cut = painter.didExceedMaxLines;
      painter.dispose();
      if (!cut) return Text(widget.text, style: style);
      return PekFocusable(
        radius: 8,
        padding: EdgeInsets.symmetric(vertical: 0.25 * rem),
        onTap: () => setState(() => _open = !_open),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.text, maxLines: _open ? null : widget.maxLines, overflow: _open ? TextOverflow.visible : TextOverflow.ellipsis, style: style),
          SizedBox(height: 0.25 * rem),
          Text(_open ? 'Show less' : 'Show more', style: TextStyle(color: t.accent, fontWeight: FontWeight.w600)),
        ]),
      );
    });
  }
}

/// One episode: its still picture, title, the whole synopsis, and Play / Continue / Mark as watched.
class EpisodeScreen extends StatelessWidget {
  const EpisodeScreen({super.key, required this.show, required this.episode});
  final Show show;
  final Episode episode;

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final e = episode;
    final label = 'S${e.season.toString().padLeft(2, '0')}E${e.episode.toString().padLeft(2, '0')}';
    final info = Api.episodeDetails(show.title, e.season, e.episode);
    Widget noPicture() => Center(child: Icon(Icons.movie_outlined, color: t.textMuted, size: 2.5 * rem));
    final still = ClipRRect(
      borderRadius: BorderRadius.circular(t.radius),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: ColoredBox(
          color: t.surface,
          child: FutureBuilder<EpisodeInfo>(
            future: info,
            builder: (_, snap) {
              final url = snap.data?.still ?? '';
              if (url.isEmpty) return noPicture();
              return ArtImage(url, fit: BoxFit.cover, cacheWidth: 800, errorBuilder: (_, __, ___) => noPicture());
            },
          ),
        ),
      ),
    );
    final body = ValueListenableBuilder<int>(
      valueListenable: Store.changed,
      builder: (context, _, __) {
        final saved = Store.progressFor(e.id);
        final seen = episodeWatched(show, e);
        final item = episodeItem(show, e);
        void play(double start) => playMedia(context, item, startSec: start, nextFor: (cur) => nextEpisodeItem(show, cur.id));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            FutureBuilder<EpisodeInfo>(
              future: info,
              builder: (_, snap) {
                final done = snap.connectionState == ConnectionState.done;
                final name = snap.data?.name ?? '';
                final overview = snap.data?.overview ?? '';
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: TextStyle(color: t.accent, fontWeight: FontWeight.w700)),
                    SizedBox(height: 0.25 * rem),
                    Text(name.isEmpty ? e.filename : name, style: TextStyle(fontSize: 1.5 * rem, fontWeight: FontWeight.w800)),
                    SizedBox(height: 0.75 * rem),
                    // The whole synopsis: no line limit here.
                    Text(overview.isNotEmpty ? overview : (done ? 'No description available.' : 'Loading...'), style: TextStyle(color: t.textMuted, height: 1.4)),
                  ],
                );
              },
            ),
            SizedBox(height: 1.25 * rem),
            Wrap(spacing: 0.75 * rem, runSpacing: 0.75 * rem, children: [
              if (saved != null) ...[
                PekButton(label: 'Continue ${_fmt(saved.position)}', primary: true, autofocus: true, onTap: () => play(saved.position)),
                PekButton(label: 'Start over', onTap: () => play(0)),
              ] else
                PekButton(label: 'Play', primary: true, autofocus: true, onTap: () => play(0)),
              CastButton(item: item, startSec: saved?.position ?? 0),
              PekButton(label: seen ? '\u2713 Watched \u00b7 mark as unwatched' : 'Mark as watched', onTap: () => Watched.set([item], !seen)),
            ]),
            SizedBox(height: 1.25 * rem),
            RatingPanel(title: show.title, kind: 'episode', season: e.season, episode: e.episode),
          ],
        );
      },
    );
    return Scaffold(
      backgroundColor: t.bg,
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, foregroundColor: t.text, title: Text(show.title), actions: weatherActions(context)),
      body: p.narrow
          ? SingleChildScrollView(padding: EdgeInsets.all(rem), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [still, SizedBox(height: rem), body]))
          : Padding(
              padding: EdgeInsets.fromLTRB(2 * rem + p.safeX, rem, 2 * rem + p.safeX, rem),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [SizedBox(width: 26 * rem, child: still), SizedBox(width: 2 * rem), Expanded(child: SingleChildScrollView(child: body))]),
            ),
    );
  }
}
