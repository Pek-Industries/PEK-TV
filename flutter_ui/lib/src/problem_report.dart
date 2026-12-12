import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import 'app_update.dart';
import 'device_info.dart';
import 'platform.dart';
import 'store.dart';
import 'tokens.dart';
import 'widgets.dart';

/// "Report a problem" (Settings): why PEK TV closed last time, in a form a tester can send from a TV.
///
/// The Android side writes Android's own record of how the last process ended (LastExit.kt, Android 11+) to
/// files/last_exit.txt at start-up. This screen shows it with the app version and the device, as a QR code to scan with a
/// phone (the easy way on a TV), and with Share for devices that have somewhere to send it. Nothing is sent by itself.
///
/// When the app starts after a crash or a "not responding", [maybeOffer] asks once whether to show the report.
class ProblemReport {
  ProblemReport._();

  static const _kOffered = 'pek_problem_offered_v1';

  /// The QR code stays readable on a TV across a room up to about this much text.
  static const qrMax = 1400;

  static Future<String?> lastExitText() async {
    if (!PekPlatform.isAndroid) return null;
    try {
      final m = await const MethodChannel('pek/host').invokeMapMethod<String, String>('dirs').timeout(const Duration(seconds: 2));
      final dir = m?['files'];
      if (dir == null) return null;
      final f = File('$dir/last_exit.txt');
      if (!await f.exists()) return null;
      return await f.readAsString();
    } catch (_) {
      return null;
    }
  }

  /// A field of the first ("Last exit") block: `when`, `reason`, `detail` ...
  static String field(String text, String name) {
    final firstBlock = text.split('\nBefore that\n').first;
    final m = RegExp('^  ${RegExp.escape(name)}\\s+(.*)\$', multiLine: true).firstMatch(firstBlock);
    return m?.group(1)?.trim() ?? '';
  }

  /// The last exit was the app failing (a crash or "not responding"), not someone closing it.
  static bool isFailure(String text) {
    final r = field(text, 'reason');
    return r.startsWith('CRASH') || r.startsWith('NOT RESPONDING');
  }

  /// The whole report: app, device, then Android's record.
  static Future<String> build(String? exitText) async {
    final version = await AppUpdate.installedVersion();
    final dev = await DeviceInfo.read();
    final cpu = await AppUpdate.cpu();
    final b = StringBuffer()
      ..writeln('PEK TV problem report')
      ..writeln('app         ${version ?? 'unknown'}')
      ..writeln('build       ${cpuLine(cpu)}')
      ..writeln('device      ${dev['type']}')
      ..writeln('system      ${Platform.operatingSystemVersion}')
      ..writeln();
    b.write(exitText == null || exitText.trim().isEmpty ? 'No record of how the app last closed (needs Android 11 or newer).\n' : exitText);
    return b.toString();
  }

  /// `64-bit`, `32-bit`, or `32-bit (WRONG: this device runs 64-bit apps)`: the 32-bit apk on a 64-bit device can't play many files.
  static String cpuLine(({bool app64, bool device64})? c) {
    if (c == null) return 'unknown';
    if (c.app64) return '64-bit';
    return c.device64 ? '32-bit (WRONG: this device runs 64-bit apps)' : '32-bit';
  }

  /// The report cut down for the QR code: everything up to the trace, then the trace lines that name code (libraries,
  /// functions, the signal), up to [max] characters.
  static String compact(String full, {int max = qrMax}) {
    final lines = full.split('\n');
    final out = StringBuffer();
    var inTrace = false;
    var traceLines = 0;
    for (final l in lines) {
      if (l.startsWith('Before that')) break;
      if (l.trim() == 'trace') {
        inTrace = true;
        out.writeln('  trace (short)');
        continue;
      }
      if (inTrace) {
        final t = l.trim();
        final useful = t.contains('.so') || t.contains('#0') || t.startsWith('#') || t.contains('SIG') || t.contains('Abort') || t.contains('pc ');
        if (!useful || traceLines >= 30) continue;
        traceLines++;
        out.writeln('    ${t.length > 120 ? t.substring(0, 120) : t}');
      } else {
        out.writeln(l);
      }
      if (out.length >= max) break;
    }
    final s = out.toString().trimRight();
    return s.length > max ? s.substring(0, max) : s;
  }

  /// At start-up: if the app crashed last time and that crash has not been offered yet, ask once.
  static Future<void> maybeOffer(BuildContext context) async {
    final text = await lastExitText();
    if (text == null || !isFailure(text)) return;
    final when = field(text, 'when');
    if (when.isEmpty || Store.strGet(_kOffered, scoped: false) == when) return;
    await Store.strSet(_kOffered, when, scoped: false);
    if (!context.mounted) return;
    final show = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('PEK TV closed unexpectedly'),
        content: const Text('The last time PEK TV was used it stopped by itself. A short report says why, and helps get it fixed. '
            'You can also find it later in Settings > Report a problem.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Not now')),
          FilledButton(autofocus: true, onPressed: () => Navigator.pop(c, true), child: const Text('Show report')),
        ],
      ),
    );
    if (show == true && context.mounted) {
      await Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => const ProblemReportScreen()));
    }
  }
}

/// The report itself: summary, QR code, Share, and the full text.
class ProblemReportScreen extends StatefulWidget {
  const ProblemReportScreen({super.key, this.preset});

  /// A ready report (tests): skips reading the device.
  final ({String? exit, String full})? preset;

  @override
  State<ProblemReportScreen> createState() => _ProblemReportScreenState();
}

class _ProblemReportScreenState extends State<ProblemReportScreen> {
  String? _exit;
  String _full = '';
  bool _loading = true;
  String _note = '';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final preset = widget.preset;
    final exit = preset != null ? preset.exit : await ProblemReport.lastExitText();
    final full = preset != null ? preset.full : await ProblemReport.build(exit);
    if (!mounted) return;
    setState(() {
      _exit = exit;
      _full = full;
      _loading = false;
    });
  }

  Future<void> _share() async {
    try {
      await Share.share(_full, subject: 'PEK TV problem report');
    } catch (_) {
      if (mounted) setState(() => _note = 'Nothing to share with on this device. Scan the QR code with your phone instead.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pek;
    final t = p.tokens;
    final rem = p.rem;
    final exit = _exit;
    final reason = exit == null ? '' : ProblemReport.field(exit, 'reason');
    final when = exit == null ? '' : ProblemReport.field(exit, 'when');
    final detail = exit == null ? '' : ProblemReport.field(exit, 'detail');
    final failed = exit != null && ProblemReport.isFailure(exit);
    final mono = TextStyle(fontFamily: 'monospace', fontSize: 0.75 * rem, color: t.textMuted, height: 1.3);

    Widget summary() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
            exit == null ? 'Nothing recorded yet' : (failed ? 'PEK TV stopped by itself' : 'PEK TV closed normally last time'),
            style: TextStyle(fontSize: 1.2 * rem, fontWeight: FontWeight.w700),
          ),
          SizedBox(height: 0.5 * rem),
          if (exit == null)
            Text('Android 11 or newer records why an app closed. If PEK TV closes by itself, open it again and come back here.',
                style: TextStyle(color: t.textMuted))
          else ...[
            Text('When: $when', style: TextStyle(color: t.textMuted)),
            Text('Why: $reason', style: TextStyle(color: failed ? t.accent : t.textMuted, fontWeight: failed ? FontWeight.w600 : null)),
            if (detail.isNotEmpty) Text('Detail: $detail', style: TextStyle(color: t.textMuted)),
          ],
          SizedBox(height: rem),
          Text('Scan the code with your phone\'s camera to get the report as text, then send it to PEK TV support or paste it '
              'into the GitHub issue. Nothing is sent unless you send it.', style: TextStyle(color: t.textMuted, fontSize: 0.9 * rem)),
          SizedBox(height: rem),
          Wrap(spacing: 0.75 * rem, runSpacing: 0.75 * rem, children: [
            PekButton(label: 'Share report', primary: true, autofocus: true, leading: const Icon(Icons.share, size: 18), onTap: _share),
            PekButton(label: 'Close', onTap: () => Navigator.maybePop(context)),
          ]),
          if (_note.isNotEmpty) Padding(padding: EdgeInsets.only(top: 0.5 * rem), child: Text(_note, style: TextStyle(color: t.textMuted))),
        ]);

    return Scaffold(
      backgroundColor: t.bg,
      appBar: AppBar(backgroundColor: Colors.transparent, elevation: 0, foregroundColor: t.text, title: const Text('Report a problem')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(builder: (context, box) {
              final wide = box.maxWidth >= 40 * rem;
              final qrSize = wide ? 18.0 * rem : (box.maxWidth - 4 * rem).clamp(10.0 * rem, 18.0 * rem);
              final qr = QrImageView(
                data: ProblemReport.compact(_full),
                size: qrSize,
                backgroundColor: Colors.white,
                padding: EdgeInsets.all(0.6 * rem),
                errorCorrectionLevel: QrErrorCorrectLevel.L,
              );
              final full = Padding(
                padding: EdgeInsets.only(top: 1.5 * rem),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Full report', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 1.0 * rem)),
                  SizedBox(height: 0.4 * rem),
                  SelectableText(_full, style: mono),
                ]),
              );
              return SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(1.5 * rem + p.safeX, rem, 1.5 * rem + p.safeX, 2 * rem),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (wide)
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [qr, SizedBox(width: 2 * rem), Expanded(child: summary())])
                  else ...[
                    summary(),
                    SizedBox(height: rem),
                    Center(child: qr),
                  ],
                  full,
                ]),
              );
            }),
    );
  }
}
