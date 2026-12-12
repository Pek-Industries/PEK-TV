import 'dart:async';

import 'package:flutter/material.dart';

import 'app_update.dart';
import 'l10n.dart';
import 'store.dart';

/// The 32-bit apk installed on a device that runs 64-bit apps (an NVIDIA Shield given the armeabi-v7a file, say). That build
/// can't play many files the 64-bit one plays, and its in-app updates used to stay 32-bit. Say so once per installed version.
class CpuCheck {
  CpuCheck._();

  static const _kWarned = 'pek_cpu_warned_v1';

  /// The wrong build for this device: the app is 32-bit, the device runs 64-bit apps.
  static bool wrongBuild({required bool app64, required bool device64}) => device64 && !app64;

  static Future<void> maybeWarn(BuildContext context) async {
    final c = await AppUpdate.cpu();
    if (c == null || !wrongBuild(app64: c.app64, device64: c.device64)) return;
    final version = await AppUpdate.installedVersion() ?? '';
    if (Store.strGet(_kWarned, scoped: false) == version) return;
    await Store.strSet(_kWarned, version, scoped: false);
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('This is the 32-bit version of PEK TV'.tr),
        content: Text('This device can run the 64-bit version, which plays many videos this one can\u2019t. Install the file whose name ends in arm64-v8a.apk: it installs over this one, with nothing lost. The next app update switches to it by itself.'.tr),
        actions: [FilledButton(autofocus: true, onPressed: () => Navigator.pop(c), child: Text('OK'.tr))],
      ),
    );
  }
}
