import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pek_tv_ui/src/cast.dart';
import 'package:pek_tv_ui/src/store.dart';
import 'package:pek_tv_ui/src/tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Store.init();
  });

  const film = Progress(id: 'abc', title: 'A Film', kind: 'movie', position: 0, duration: 0, updated: 0, year: 2001);

  Widget app(Widget child, {bool phone = true}) => MaterialApp(home: PekRoot(isPhone: phone, child: Scaffold(body: Center(child: child))));

  testWidgets('phones get a Play on TV button', (tester) async {
    await tester.pumpWidget(app(const CastButton(item: film)));
    expect(find.text('Play on TV'), findsOneWidget);
  });

  testWidgets('the controls screen draws when nothing is playing', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    await tester.pumpWidget(app(const CastControlScreen()));
    expect(find.text('Not playing on a TV.'), findsOneWidget);
    expect(find.text('Close'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
