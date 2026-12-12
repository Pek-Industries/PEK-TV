import 'dart:async';

import 'package:flutter/material.dart';

import 'problem_report.dart';
import 'platform.dart';
import 'account_pages.dart';
import 'activity.dart';
import 'all_files_access.dart';
import 'a11y.dart';
import 'audio_fx.dart';
import 'backups_manager.dart';
import 'l10n.dart';
import 'l10n_ui.dart';
import 'layouts.dart';
import 'api.dart';
import 'common.dart';
import 'detail.dart';
import 'fav_menu.dart';
import 'discord_ui.dart';
import 'fields.dart' show PekField;
import 'mpv.dart';
import 'net_folders.dart';
import 'news.dart';
import 'open_source.dart';
import 'server_connect.dart' show LibraryServerSection;
import 'server_target.dart' show ServerTarget;
import 'music_mode.dart';
import 'plugin_backup.dart';
import 'plugin_backup_ui.dart';
import 'plugin_host.dart' show PluginHost;
import 'plugin_install_ui.dart';
import 'plugin_store.dart' show PluginInstaller;
import 'plugin_store_ui.dart';
import 'store_browser.dart' show openPluginStore;
import 'plugin_pins.dart';
import 'plugin_updates.dart';
import 'plugin_ui.dart';
import 'remote_ui.dart';
import 'settings_extra.dart';
import 'simple_settings.dart';
import 'store.dart';
import 'tv_mode.dart';
import 'tokens.dart';
import 'widgets.dart';
import 'art_cache.dart';
import 'dev_console.dart';

// ====================================================================== Favorites

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, required this.padding});
  final EdgeInsets padding;
  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  late final Future<(List<Movie>, List<Show>)> _lib = _load();

  Future<(List<Movie>, List<Show>)> _load() async {
    final m = await Api.movies().catchError((_) => <Movie>[]);
    final s = await Api.shows().catchError((_) => <Show>[]);
    return (m, s);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final rem = p.rem;
    return ValueListenableBuilder<int>(
      valueListenable: Store.changed,
      builder: (context, _, __) {
        final favs = Store.favorites();
        return ListView(padding: widget.padding, children: [
          const Heading('Favorites', weather: true),
          if (favs.isEmpty && Store.pluginFavorites().isEmpty)
            const PekCard(title: 'No favorites yet', subtitle: 'Open a movie or show and tap \u2661 Favorite. It will show up here.')
          else if (favs.isNotEmpty)
            FutureBuilder<(List<Movie>, List<Show>)>(
              future: _lib,
              builder: (context, snap) {
                if (!snap.hasData) return Text('Loading\u2026', style: TextStyle(color: p.tokens.textMuted));
                final (movies, shows) = snap.data!;
                final cells = <Widget>[];
                for (final f in favs) {
                  if (f.kind == 'movie') {
                    final m = movies.where((e) => e.id == f.ref).firstOrNull;
                    cells.add(PosterCard(
                      title: f.title,
                      subtitle: f.year > 0 ? '${f.year}' : '',
                      poster: m == null ? Future.value(const Details(overview: '', poster: '')) : Api.movieDetails(m.id),
                      onTap: m == null ? () => _gone(context) : () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => MovieScreen(movie: m))),
                      onLongPress: () => _menu(context, f, tv: false),
                      holdSelect: true, // a remote's held OK opens the same menu as a long press on a touch screen
                    ));
                  } else {
                    final s = shows.where((e) => e.title == f.ref).firstOrNull;
                    cells.add(PosterCard(
                      title: f.title,
                      subtitle: s == null ? '' : '${s.episodeCount} episodes',
                      poster: s == null ? Future.value(const Details(overview: '', poster: '')) : Api.showDetails(s.title),
                      onTap: s == null ? () => _gone(context) : () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ShowScreen(show: s))),
                      onLongPress: () => _menu(context, f, tv: true),
                      holdSelect: true, // a remote's held OK opens the same menu as a long press on a touch screen
                    ));
                  }
                }
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  CustomScrollView(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    slivers: [PekGridSliver(count: cells.length, minWidth: p.compact ? 110 : 200, gap: p.compact ? 0.6 * rem : rem, builder: (_, i) => cells[i])],
                  ),
                  SizedBox(height: 0.5 * rem),
                  Text('Long-press a poster for options (on a remote, hold OK).', style: TextStyle(color: p.tokens.textMuted, fontSize: 0.8 * rem)),
                ]);
              },
            ),
          // Titles saved from plugin screens (and Trakt favorites) live here too; before, a page with only those showed nothing.
          const PluginFavoritesSection(),
        ]);
      },
    );
  }

  /// Long press / held OK on a library favorite: remove it (after a confirmation; the grid redraws through Store.changed) or
  /// open it in a plugin that can play or list it.
  Future<void> _menu(BuildContext context, Favorite f, {required bool tv}) => showFavoriteMenu(
        context,
        title: f.title,
        // toggleFavorite flips the state, so only call it while the title is still a favorite (a sync may have removed it meanwhile).
        onRemove: () async {
          if (Store.isFavorite(f.key)) await Store.toggleFavorite(f);
        },
        onOpen: () => PluginFavoritesSection.openInPlugin(context, tv: tv, tmdb: f.tmdb, title: f.title, year: f.year),
      );

  void _gone(BuildContext c) => ScaffoldMessenger.maybeOf(c)?.showSnackBar(const SnackBar(content: Text('That title is no longer in your library.')));
}

// ====================================================================== Duplicates / Unknown

/// The full file name and path of one row. The rows of Duplicates / Unknown used to do nothing when pressed, so a remote's
/// D-pad had nothing to land on and the lists could not be scrolled on a TV box or an Nvidia Shield (a D-pad scrolls a list
/// by moving the focus down it). Giving each row an action makes it focusable; this is what OK does: it shows the whole path
/// (the row cuts long ones after two lines) and the size.
Future<void> _showFileInfo(BuildContext context, FileRow f, {String? note}) {
  final p = context.pek;
  final t = p.tokens;
  final rem = p.rem;
  return showDialog<void>(
    context: context,
    barrierColor: t.overlay,
    builder: (c) => Dialog(
      backgroundColor: t.glassStrong,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(t.radius), side: BorderSide(color: t.border)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 36 * rem),
        child: Padding(
          padding: EdgeInsets.all(1.5 * rem),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(f.filename, maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 1.15 * rem, fontWeight: FontWeight.w700)),
              SizedBox(height: 0.6 * rem),
              Text(f.path, style: TextStyle(color: t.textMuted, fontSize: 0.9 * rem)),
              if (f.size > 0) Padding(padding: EdgeInsets.only(top: 0.4 * rem), child: Text(formatBytes(f.size), style: TextStyle(color: t.textMuted, fontSize: 0.9 * rem))),
              if (note != null) Padding(padding: EdgeInsets.only(top: 0.6 * rem), child: Text(note, style: TextStyle(fontSize: 0.9 * rem))),
              SizedBox(height: 1.25 * rem),
              PekButton(label: 'Close', primary: true, autofocus: true, onTap: () => Navigator.pop(c)),
            ],
          ),
        ),
      ),
    ),
  );
}

/// The page shell shared by Duplicates and Unknown: a heading with the same Refresh button as Movies / TV Shows. After files
/// are renamed or moved (in a file manager), Refresh asks the server to scan the media folders again (POST /api/rescan, then
/// /api/scan-status until it is done, like LibraryPage._rescan) and reads the list again, so what was sorted drops off it.
class _RescanListPage<T> extends StatefulWidget {
  const _RescanListPage({required this.title, required this.padding, required this.load, required this.builder});
  final String title;
  final EdgeInsets padding;
  final Future<T> Function() load;
  final Widget Function(BuildContext, T) builder;

  @override
  State<_RescanListPage<T>> createState() => _RescanListPageState<T>();
}

class _RescanListPageState<T> extends State<_RescanListPage<T>> {
  late Future<T> _data = widget.load();
  bool _refreshing = false;
  int _cooldown = 0;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startCooldown(int seconds) {
    _timer?.cancel();
    setState(() => _cooldown = seconds);
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return t.cancel();
      setState(() => _cooldown = _cooldown - 1);
      if (_cooldown <= 0) t.cancel();
    });
  }

  Future<void> _rescan() async {
    if (_refreshing || _cooldown > 0) return;
    _startCooldown(10);
    setState(() => _refreshing = true);
    Activity.begin('scan', 'Scanning your media folders\u2026');
    try {
      final wait = await Api.rescan();
      if (wait != null) {
        _startCooldown(wait); // the server asked to wait a little before the next scan
      } else {
        for (var i = 0; i < 60; i++) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (!await Api.scanning()) break;
        }
      }
    } catch (_) {}
    Activity.end('scan', 'Scan finished');
    if (!mounted) return;
    Api.forgetLibrary();
    setState(() {
      _refreshing = false;
      _data = widget.load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final blocked = _refreshing || _cooldown > 0;
    final label = _refreshing ? 'Scanning\u2026' : (_cooldown > 0 ? 'Refresh ($_cooldown' 's)' : 'Refresh');
    final refresh = PekButton(
      compact: true,
      label: label,
      onTap: blocked ? null : _rescan,
      leading: Spin(spinning: _refreshing, child: Text('\u21bb', style: TextStyle(fontSize: 1.1 * rem, height: 1, color: t.accent))),
    );
    return ListView(padding: widget.padding, children: [
      Heading(widget.title, trailing: refresh, weather: true),
      if (_refreshing) const ScanLine(label: 'Scanning your library\u2026'),
      Async<T>(future: _data, builder: widget.builder),
    ]);
  }
}

class DuplicatesPage extends StatelessWidget {
  const DuplicatesPage({super.key, required this.padding});
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final rem = context.pek.rem;
    const kind = {'movie': 'Same movie', 'episode': 'Same episode', 'size': 'Same size, different names'};
    String plural(int n, String w) => '$n $w${n == 1 ? '' : 's'}';
    return _RescanListPage<DuplicatesResult>(
      title: 'Duplicates',
      padding: padding,
      load: Api.duplicates,
      builder: (context, d) {
        if (d.groups.isEmpty) return const PekCard(title: 'No duplicates found', subtitle: 'Every movie and episode in your library appears only once.');
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          PekCard(title: '${plural(d.groups.length, 'duplicate group')} found', subtitle: 'Keep one of each to free up to ${formatBytes(d.wastedTotal)}. PEK TV only lists them: delete files in your file manager.'),
          SizedBox(height: 1.25 * rem),
          for (final g in d.groups)
            Section(
              title: g.kind == 'size' && g.files.isNotEmpty ? '${g.label}: ${formatBytes(g.files.first.size)}' : g.label,
              hint: '${kind[g.kind] ?? 'Duplicate'} \u00b7 ${plural(g.files.length, 'copy')} \u00b7 up to ${formatBytes(g.wasted)} to free',
              children: [for (final f in g.files) ListRow(title: f.filename, subtitle: '${formatBytes(f.size)} \u00b7 ${f.path}', onTap: () => _showFileInfo(context, f, note: 'PEK TV only lists duplicates: delete the copy you do not want in your file manager.'))],
            ),
        ]);
      },
    );
  }
}

class UnknownPage extends StatelessWidget {
  const UnknownPage({super.key, required this.padding});
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return _RescanListPage<List<FileRow>>(
      title: 'Unknown',
      padding: padding,
      load: Api.unknown,
      builder: (context, files) {
        if (files.isEmpty) return const PekCard(title: 'Nothing here', subtitle: 'Every scanned file was classified as a movie or TV episode.');
        return Column(children: [for (final f in files) ListRow(title: f.filename, subtitle: f.path, onTap: () => _showFileInfo(context, f))]);
      },
    );
  }
}

// ====================================================================== Plugins

/// Lists the installed plugins, opens the ones that have a Python screen for this UI (plugin.json "flutter") and
/// removes them.
class PluginsPage extends StatefulWidget {
  const PluginsPage({super.key, required this.padding});
  final EdgeInsets padding;
  @override
  State<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends State<PluginsPage> {
  late Future<List<PluginInfo>> _list = Api.plugins();

  @override
  void initState() {
    super.initState();
    PluginHost.changed.addListener(_reload); // the store installed, updated or removed something
    PluginUpdates.github.addListener(_rebuild);
    PluginPins.changed.addListener(_rebuild);
    unawaited(PluginUpdates.check()); // also whenever this page opens, not only at start
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    PluginHost.changed.removeListener(_reload);
    PluginUpdates.github.removeListener(_rebuild);
    PluginPins.changed.removeListener(_rebuild);
    super.dispose();
  }

  void _reload() {
    if (mounted) setState(() {
        _list = Api.plugins();
      });
  }

  Future<void> _togglePin(PluginInfo pl) async {
    final wasPinned = PluginPins.isPinned(pl.folder);
    final ok = await PluginPins.toggle(pl.folder);
    if (!mounted) return;
    final name = pl.navTab.isEmpty ? pl.name : pl.navTab;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(!ok ? 'You can pin up to ${PluginPins.max} plugins. Unpin one first.' : wasPinned ? 'Unpinned $name' : 'Pinned $name to More')));
  }

  Future<void> _remove(PluginInfo pl) async {
    if (pl.builtin || PluginInstaller.stockIds.contains(pl.folder)) return; // built-in plugins cannot be removed
    final p = context.pek;
    final yes = await showDialog<bool>(
      context: context,
      barrierColor: p.tokens.overlay,
      builder: (c) => AlertDialog(
        backgroundColor: p.tokens.glassStrong,
        title: Text('Remove \u201c${pl.name}\u201d?'),
        content: const Text('Its files are deleted from this device. You can install it again later.'),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(c, false), child: const Text('Keep')),
          TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Remove')),
        ],
      ),
    );
    if (yes != true) return;
    final ok = await Api.uninstallPlugin(pl.folder).catchError((_) => false);
    if (ok) {
      await PluginInstaller.forgetSource(pl.folder);
      unawaited(PluginPins.forget(pl.folder));
      unawaited(PluginBackup.forget(pl.folder)); // other devices stop offering it; nothing is deleted from them
      await PluginInstaller.changed(pl.folder); // closes its open screen and reloads the menu
    }
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(ok ? 'Removed ${pl.name}' : 'Could not remove ${pl.name}')));
    setState(() {
        _list = Api.plugins();
      });
  }

  @override
  Widget build(BuildContext context) {
    final rem = context.pek.rem;
    return ListView(padding: widget.padding, children: [
      const Heading('Plugins', weather: true),
      Wrap(spacing: 0.6 * rem, runSpacing: 0.6 * rem, children: [
        PekButton(label: 'Plugin store', primary: true, onTap: () => openPluginStore(context)),
        PekButton(label: 'Install from .PEK', onTap: () => openZipInstall(context)),
        PekButton(label: 'Install from GitHub', onTap: () => openGithubInstall(context)),
      ]),
      SizedBox(height: rem),
      const PluginBackupOffers(),
      Async<List<PluginInfo>>(
        future: _list,
        builder: (context, list) {
          if (list.isEmpty) return const PekCard(title: 'No plugins installed', subtitle: 'Open the plugin store, or install from a .PEK file or GitHub.');
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final pl in list)
              ListRow(
                leading: PluginPicture(url: pl.icon),
                title: pl.version.isEmpty ? pl.name : '${pl.name}  v${pl.version}',
                subtitle: [
                  PluginInstaller.sourceLabel(pl.folder) ?? (pl.builtin ? 'built in' : ''),
                  if (PluginUpdates.github.value.containsKey(pl.folder)) 'update available: ${PluginUpdates.github.value[pl.folder]!.release.tag}',
                  pl.description,
                ].where((s) => s.isNotEmpty).join(' \u00b7 '),
                trailingBelow: context.pek.compact,
                trailing: Wrap(spacing: 0.5 * rem, runSpacing: 0.5 * rem, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  if (pl.flutterScreen) ...[
                    PekButton(compact: true, primary: true, label: 'Open', onTap: () => openPluginScreen(context, pluginId: pl.folder, title: pl.navTab.isEmpty ? pl.name : pl.navTab)),
                    PekButton(compact: true, label: PluginPins.isPinned(pl.folder) ? 'Unpin' : 'Pin', onTap: () => _togglePin(pl)),
                  ],
                  if (PluginUpdates.github.value.containsKey(pl.folder)) ...[
                    PekButton(compact: true, primary: true, label: 'Update', onTap: () => PluginUpdates.openGithubUpdate(context, PluginUpdates.github.value[pl.folder]!)),
                  ],
                  if (!(pl.builtin || PluginInstaller.stockIds.contains(pl.folder))) PekButton(compact: true, label: 'Remove', onTap: () => _remove(pl)),
                ]),
              ),
          ]);
        },
      ),
    ]);
  }
}

// ====================================================================== Settings

/// Settings: a short list of categories. Each one opens on its own screen instead of everything sitting on one long page.
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.padding});
  final EdgeInsets padding;

  void _open(BuildContext context, String title, Widget Function() body) {
    Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => SubScreen(title: title, body: Builder(builder: (c) => body()))));
  }

  @override
  Widget build(BuildContext context) {
    final t = context.pek.tokens;
    Widget row(String title, String subtitle, IconData icon, Widget Function() body) => ListRow(
          leading: Icon(icon, color: t.accent),
          title: title.tr,
          subtitle: subtitle.tr,
          trailing: Icon(Icons.chevron_right, color: t.textMuted),
          onTap: () => _open(context, title.tr, body),
        );
    // Music mode: only the music-related settings are listed (no plugins, no video / subtitle / skip-intro options).
    final music = Store.musicMode;
    return ListView(padding: padding, children: [
      Heading('Settings'.tr, weather: !music),
      row('Mode', music ? 'Music mode is on. Switch back to regular PEK TV here' : 'Simple or Advanced layout, and music mode', Icons.dashboard_customize_outlined, () => _SettingsList(children: [if (!music) const InterfaceSection(), const ModeSection()])),
      row('Library', music ? 'The folders and network folders PEK TV scans for music' : 'The folders PEK TV scans for movies, shows and music, and the sort order', Icons.folder_outlined, () => _LibrarySettings(music: music)),
      row('Account', music ? 'Sign in, profiles and sync' : 'Sign in, profiles, sync and Discord', Icons.person_outline, () => _SettingsList(children: [const AccountSection(), if (!music) const DiscordSection()])),
      // Regular mode: Updates is a main screen (bottom bar on a phone, side menu on a TV). Music mode has no such bar entry.
      if (music)
        ValueListenableBuilder<int>(
          valueListenable: News.unread,
          builder: (context, n, _) => row('Updates', n > 0 ? '{n} new'.trp({'n': n}) : 'News, offers and coupon codes', Icons.campaign_outlined, () => const _SettingsList(children: [NewsSection()])),
        ),
      row('Appearance', 'Skins, layout and the activity display', Icons.palette_outlined, () => const _SettingsList(children: [AppearanceSection(), LayoutSection(), ActivitySection()])),
      row('Language', 'Choose the language of the app', Icons.language, () => const _SettingsList(children: [LanguageSection()])),
      row('Accessibility', 'Text size, motion and focus outline', Icons.accessibility_new, () => const _SettingsList(children: [AccessibilitySection()])),
      row('Sounds', 'Navigation sounds for taps and the remote', Icons.volume_up_outlined, () => const _SettingsList(children: [NavSoundSection()])),
      // Not inside a category: pair a phone as remote and keyboard (on a TV), or use this phone as the remote.
      row('Remote', 'Pair your phone as a remote and keyboard', Icons.settings_remote_outlined, () => RemotePage(padding: context.pek.pagePad)),
      if (music)
        row('Playback', 'Sound, online art and lyrics', Icons.play_circle_outline, () => const _SettingsList(children: [AudioFxSection(), MusicOnlineSection()]))
      else
        row('Playback', 'Sound, subtitles, skip intro and online music', Icons.play_circle_outline, () => const _SettingsList(children: [AudioFxSection(), SubtitleSection(), SkipSection(), MusicOnlineSection()])),
      if (!music) row('Plugins', 'Installing from GitHub and plugin posters', Icons.extension_outlined, () => const _SettingsList(children: [GithubInstallSection(), PluginPostersSection()])),
      row('Advanced', music ? 'TV mode and size, audio output, storage, app updates' : 'TV mode and size, video and audio output, storage, downloads and backups, app updates', Icons.tune,
          () => _SettingsList(children: [const TvModeSection(), if (!music) const VideoOutputSection(), const AudioOutputSection(), const StorageSection(), if (!music) const BackupsSection(), const UpdateSection(), const DevConsoleSection()])),
      row('App', 'Exit PEK TV', Icons.power_settings_new, () => const _ExitSettings()),
      row('Open source', 'The libraries PEK TV is built with and their licences', Icons.code, () => const _SettingsList(children: [OpenSourceSection()])),
      // Its own screen (QR code to scan with a phone, Share): the easy way for a tester on a TV to send why the app closed.
      if (PekPlatform.isAndroid)
        ListRow(
          leading: Icon(Icons.bug_report_outlined, color: t.accent),
          title: 'Report a problem'.tr,
          subtitle: 'Why PEK TV closed last time, to send to support'.tr,
          trailing: Icon(Icons.chevron_right, color: t.textMuted),
          onTap: () => Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => const ProblemReportScreen())),
        ),
    ]);
  }
}

/// The body of one settings category: its sections one under the other, with the page padding.
class _SettingsList extends StatelessWidget {
  const _SettingsList({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return ListView(padding: context.pek.pagePad, children: [
      for (var i = 0; i < children.length; i++) ...[
        if (i > 0) const ThinDivider(),
        children[i],
      ],
    ]);
  }
}

class _ExitSettings extends StatelessWidget {
  const _ExitSettings();

  Future<void> _exit(BuildContext context) async {
    final p = context.pek;
    final yes = await showDialog<bool>(
      context: context,
      barrierColor: p.tokens.overlay,
      builder: (c) => AlertDialog(
        backgroundColor: p.tokens.glassStrong,
        title: Text('Are you sure you want to exit?'.tr),
        content: Text('PEK TV will stop running and its temporary cache will be cleared.'.tr),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(c, false), child: Text('Close'.tr)),
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text('Yes, exit'.tr)),
        ],
      ),
    );
    if (yes == true && context.mounted) await PekPlayer.exitAppCovered(context);
  }

  @override
  Widget build(BuildContext context) {
    return _SettingsList(children: [
      Section(title: 'Exit'.tr, children: [Align(alignment: Alignment.centerLeft, child: PekButton(label: 'Exit PEK TV'.tr, onTap: () => _exit(context)))]),
    ]);
  }
}

/// Settings > Library: the media sources.
class _LibrarySettings extends StatefulWidget {
  const _LibrarySettings({this.music = false});
  final bool music;
  @override
  State<_LibrarySettings> createState() => _LibrarySettingsState();
}

class _LibrarySettingsState extends State<_LibrarySettings> {
  late Future<List<String>> _sources = Api.sources();

  Future<void> _addFolder() async {
    final path = await Navigator.push<String>(context, MaterialPageRoute<String>(builder: (_) => const FolderPicker()));
    if (path == null) return;
    final ok = await Api.addSource(path).catchError((_) => false);
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(ok ? 'Added. Scanning in the background\u2026' : 'Could not add that folder.')));
    setState(() {
        _sources = Api.sources();
      });
  }

  Future<void> _addNetFolder() async {
    final added = await Navigator.push<bool>(context, MaterialPageRoute<bool>(builder: (_) => const NetFolderPage()));
    if (added != true || !mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('Added. The first scan of a network folder takes a little longer\u2026')));
    setState(() {
        _sources = Api.sources();
      });
  }

  Future<void> _removeSource(String path) async {
    await Api.removeSource(path).catchError((_) {});
    if (mounted) setState(() {
        _sources = Api.sources();
      });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.pek.tokens;
    final rem = context.pek.rem;
    // With a PEK Server paired, the sources listed and added here are the SERVER's folders (its own disks and shares).
    final onServer = ServerTarget.remote;
    return _SettingsList(children: [
      const LibraryServerSection(),
      if (!widget.music) const SortMemorySection(),
      Section(
        title: onServer ? 'Media sources on {name}'.trp({'name': ServerTarget.name}) : 'Media sources',
        hint: onServer
            ? 'Folders on the server that it scans. Adding one here browses the server\'s own disks and network shares, not this device\'s.'.tr
            : (widget.music ? 'Folders PEK TV scans for music. Removing one only forgets it; no files are deleted.' : 'Folders PEK TV scans for movies, shows and music. Removing one only forgets it; no files are deleted.'),
        children: [
          Async<List<String>>(
            future: _sources,
            builder: (context, list) => Column(children: [
              if (list.isEmpty) const PekCard(title: 'No sources yet', subtitle: 'Add a folder to get started.'),
              for (final s in list) ListRow(title: s, trailing: IconButton(onPressed: () => _removeSource(s), icon: Icon(Icons.close, color: t.textMuted))),
            ]),
          ),
          SizedBox(height: 0.5 * rem),
          if (!onServer) const AllFilesAccessBanner(),
          Wrap(spacing: 8, runSpacing: 8, children: [
            PekButton(label: 'Add source folder', primary: true, onTap: _addFolder),
            PekButton(label: 'Add network folder', onTap: _addNetFolder),
          ]),
        ],
      ),
    ]);
  }
}

/// The in-app folder picker (`openPicker` in app_sources.js) on top of GET /api/browse.
class FolderPicker extends StatefulWidget {
  const FolderPicker({super.key});
  @override
  State<FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<FolderPicker> {
  String _path = '';
  String _parent = '';
  List<Map<String, dynamic>> _dirs = const [];
  List<Map<String, dynamic>> _roots = const []; // internal storage, USB drives, SD cards
  bool _loading = true;
  String? _error;
  final _typed = TextEditingController();

  @override
  void initState() {
    super.initState();
    _go('');
  }

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _maps(Object? l) => ((l as List?) ?? const []).whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();

  /// [typed]: the person typed this path, so a wrong one shows a message instead of quietly opening internal storage.
  Future<void> _go(String path, {bool typed = false}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final d = await Api.browse(path, typed);
      if (d['ok'] == false) {
        _error = '${d['error'] ?? 'That folder cannot be opened.'}';
        _roots = _maps(d['roots']);
      } else {
        _path = '${d['path'] ?? path}';
        _parent = '${d['parent'] ?? ''}';
        _dirs = _maps(d['directories']);
        _roots = _maps(d['roots']);
        _typed.text = _path;
      }
    } catch (_) {
      _error = 'Could not reach the server.';
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final rem = p.rem;
    final atRoots = _path.isEmpty;
    return SubScreen(
      title: 'Choose a folder',
      body: ListView(padding: p.pagePad, children: [
        AllFilesAccessBanner(onGranted: () => _go(_path.isEmpty ? '@roots' : _path)),
        // Storage devices: a USB drive is not below internal storage, so it needs its own button.
        if (_roots.isNotEmpty) ...[
          Text('Storage', style: TextStyle(color: p.tokens.textMuted)),
          SizedBox(height: 0.5 * rem),
          Wrap(spacing: 0.5 * rem, runSpacing: 0.5 * rem, children: [
            for (final r in _roots) PekButton(compact: true, label: '${r['name']}', onTap: () => _go('${r['path']}')),
            PekButton(compact: true, label: 'Refresh', onTap: () => _go(_path.isEmpty ? '@roots' : _path)),
          ]),
          SizedBox(height: 0.75 * rem),
        ],
        // Type a path by hand, e.g. /storage/1234-ABCD/Movies
        PekField(label: 'Folder path', hint: '/storage/XXXX-XXXX/Movies', controller: _typed, onSubmitted: () => _go(_typed.text.trim(), typed: true)),
        Wrap(spacing: 0.5 * rem, runSpacing: 0.5 * rem, children: [
          PekButton(compact: true, label: 'Open path', onTap: () => _go(_typed.text.trim(), typed: true)),
          PekButton(compact: true, label: 'Up', onTap: atRoots ? null : () => _go(_parent.isEmpty ? '@roots' : _parent)),
          PekButton(compact: true, primary: true, label: 'Use this folder', onTap: atRoots ? null : () => Navigator.pop(context, _path)),
        ]),
        SizedBox(height: rem),
        if (_error != null) Text(_error!),
        if (_loading) Text('Loading\u2026', style: TextStyle(color: p.tokens.textMuted)),
        if (!_loading && _dirs.isEmpty && _error == null) Text(atRoots ? 'No storage found.' : 'No folders here.', style: TextStyle(color: p.tokens.textMuted)),
        for (final d in _dirs) ListRow(title: '${d['name']}', onTap: () => _go('${d['path']}')),
      ]),
    );
  }
}


/// The poster at the left of an in-progress row in Watch History: large (about 6.5 rem wide), with a thin progress bar along the bottom.
/// A library title uses its library artwork; a stream started from a plugin brings its own picture.
class ResumeThumb extends StatelessWidget {
  const ResumeThumb({required this.item});
  final Progress item;

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final still = resumeShowsStill(item); // an episode shows its own picture (16:9), not the show's poster
    final w = (p.compact ? 5.5 : 7.5) * p.rem * (still ? 1.5 : 1.0);
    final frac = item.duration > 0 ? (item.position / item.duration).clamp(0.0, 1.0) : 0.0;
    final Widget art;
    if (still) {
      art = PosterImage(poster: resumeArtFor(item), title: item.title, width: 640);
    } else if (item.image.startsWith('https://')) {
      art = ArtImage(item.image, fit: BoxFit.cover, cacheWidth: 400, errorBuilder: (_, __, ___) => ColoredBox(color: t.surface));
    } else if (item.isTorrent) {
      art = ColoredBox(color: t.surface);
    } else {
      art = PosterImage(poster: item.kind == 'movie' ? Api.movieDetails(item.id) : Api.showDetails(item.showTitle), title: item.title, width: 400);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: w,
        height: still ? w * 9 / 16 : w * 1.5,
        child: Stack(fit: StackFit.expand, children: [
          ColoredBox(color: t.surface, child: art),
          if (frac > 0)
            Positioned(left: 0, right: 0, bottom: 0, child: LinearProgressIndicator(value: frac, minHeight: 4, color: t.accent, backgroundColor: Colors.black54)),
        ]),
      ),
    );
  }
}
