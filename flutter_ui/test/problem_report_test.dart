import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pek_tv_ui/src/app_update.dart';
import 'package:pek_tv_ui/src/cpu_check.dart';
import 'package:pek_tv_ui/src/problem_report.dart';
import 'package:pek_tv_ui/src/store.dart';
import 'package:pek_tv_ui/src/tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

// What LastExit.kt writes for a native crash (Android 12+: the trace is the readable pieces of the tombstone).
const _native = '''Last exit
  when        2026-12-07 20:14:03
  reason      CRASH (native code: player, server or a library)
  detail      crash
  process     com.pektv.app (status 11)
  memory      412 MB in use
  trace
    Build fingerprint: 'NVIDIA/mdarcy/mdarcy:11/RQ1A.210105.003/7825230_3167.5736:user/release-keys'
    signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0
    libmpv.so
    mp_image_unrefp
    /vendor/lib64/libnvmm_vdec.so
    some unrelated text here
    #00 pc 000000000012abcd  /data/app/libmpv.so (vo_destroy+40)

Before that
  when        2026-12-06 19:00:00
  reason      closed by the person (force stop, recent apps)
''';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Store.init();
  });

  test('reads the first block', () {
    expect(ProblemReport.field(_native, 'when'), '2026-12-07 20:14:03');
    expect(ProblemReport.field(_native, 'reason'), startsWith('CRASH (native'));
    expect(ProblemReport.field(_native, 'detail'), 'crash');
    expect(ProblemReport.field(_native, 'nothing'), '');
  });

  test('a crash or "not responding" is a failure; closing it is not', () {
    expect(ProblemReport.isFailure(_native), true);
    expect(ProblemReport.isFailure('Last exit\n  reason      NOT RESPONDING (the system closed it)\n'), true);
    expect(ProblemReport.isFailure('Last exit\n  reason      closed by the person (force stop, recent apps)\n'), false);
    // The older block never counts.
    expect(ProblemReport.isFailure('Last exit\n  reason      closed itself\n\nBefore that\n  reason      CRASH (Java / Kotlin)\n'), false);
  });

  test('the QR text keeps the summary and the lines that name code', () {
    final c = ProblemReport.compact('PEK TV problem report\napp         2.2.8\n\n$_native');
    expect(c, contains('app         2.2.8'));
    expect(c, contains('reason      CRASH'));
    expect(c, contains('SIGSEGV'));
    expect(c, contains('libmpv.so'));
    expect(c, contains('libnvmm_vdec.so'));
    expect(c, isNot(contains('some unrelated text')));
    expect(c, isNot(contains('Before that')));
    expect(ProblemReport.compact('x' * 5000).length, ProblemReport.qrMax);
  });

  test('the 32-bit apk on a 64-bit device is the wrong build, and updates move it to 64-bit', () {
    expect(CpuCheck.wrongBuild(app64: false, device64: true), isTrue);
    expect(CpuCheck.wrongBuild(app64: false, device64: false), isFalse);
    expect(CpuCheck.wrongBuild(app64: true, device64: true), isFalse);
    expect(AppUpdate.apkAbi(1281, device64: true), 'arm64-v8a');
    expect(AppUpdate.apkAbi(1281, device64: false), 'armeabi-v7a');
    expect(AppUpdate.apkAbi(1282, device64: true), 'arm64-v8a');
    expect(AppUpdate.apkAbi(1280, device64: true), isNull);
    expect(ProblemReport.cpuLine((app64: false, device64: true)), contains('WRONG'));
    expect(ProblemReport.cpuLine((app64: true, device64: true)), '64-bit');
    expect(ProblemReport.cpuLine(null), 'unknown');
  });

  testWidgets('the screen draws with nothing recorded (not Android)', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    await tester.pumpWidget(const MaterialApp(
        home: PekRoot(isPhone: false, child: ProblemReportScreen(preset: (exit: null, full: 'PEK TV problem report\n')))));
    await tester.pump();
    await tester.pump();
    expect(find.text('Nothing recorded yet'), findsOneWidget);
    expect(find.text('Share report'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
