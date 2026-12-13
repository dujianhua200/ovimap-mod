// v3.59.0 手机端优化：竣工逐点弹窗保存距离、窄屏对话框不溢出。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/state/app_state.dart';
import 'package:ovimap/ui/dialogs.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('竣工弹窗：改距离保存写入 distanceM 与标注', (tester) async {
    final st = AppState();
    final a = MapLabel(id: 'a', typeId: 'concrete', lat: 32.13, lon: 114.08)
      ..seq = 1
      ..lineGroupId = 'g1';
    final b = MapLabel(id: 'b', typeId: 'concrete', lat: 32.1305, lon: 114.08)
      ..seq = 2
      ..lineGroupId = 'g1';
    st.labels.addAll([a, b]);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => Scaffold(
          body: TextButton(
            onPressed: () => showCompletionSegDialog(ctx, st, b),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('竣工距离'), findsOneWidget);
    // 输入实测 42.5 并选「架」
    await tester.enterText(find.byType(TextField).first, '42.5');
    await tester.tap(find.text('架'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(b.distanceM, 42.5);
    expect(b.distLabel, '架42.5');
  });

  testWidgets('窄屏 360 宽对话框内容不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => Scaffold(
          body: TextButton(
            onPressed: () => showDarkDialog(ctx,
                title: 'DXF 导出选项',
                content: const SingleChildScrollView(
                  child: Column(children: [
                    Wrap(children: [
                      Text('出图比例 1:'),
                      SizedBox(width: 96, child: Text('3000')),
                      Text('杆路线宽(mm)'),
                      SizedBox(width: 80, child: Text('0.5')),
                    ]),
                  ]),
                ),
                actions: [darkTextBtn('导出', () {})]),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('杆路线宽(mm)'), findsOneWidget);
  });

  test('杆子编号开关默认关：自动杆路/布杆不加 GK 编号，开了才编', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final st = AppState();
    st.setPrefsForTest(await SharedPreferences.getInstance());
    expect(st.autoNumber, isFalse);
    st.startAutoRoute(
        minM: 40, maxM: 70, decimals: 0, typeId: 'concrete', prefix: 'GK');
    st.autoRouteTapWgs(32.0, 114.0);
    st.autoRouteTapWgs(32.0, 114.0 + 200 / 94300.0);
    st.endAutoRoute();
    expect(st.labels.every((l) => l.name.isEmpty), isTrue,
        reason: '默认关不应出现 GK 编号');
    st.setAutoNumber(true, 'GK');
    final n0 = st.labels.length;
    st.autoPlacePoles(
        sLat: 32.01,
        sLon: 114.0,
        eLat: 32.01,
        eLon: 114.0 + 100 / 94300.0,
        spacingM: 50,
        typeId: 'concrete',
        prefix: 'GK');
    expect(st.labels.skip(n0).every((l) => l.name.startsWith('GK-')), isTrue);
  });

  testWidgets('iPad 横屏 1024x768 对话框限宽不拉满', (tester) async {
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => Scaffold(
          body: TextButton(
            onPressed: () => showDarkDialog(ctx,
                title: 'DXF 导出选项',
                content: const Text('选项'),
                actions: [darkTextBtn('导出', () {})]),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    // AlertDialog 本体含边距区占满屏，量其内部 Material 卡片宽
    final size = tester.getSize(find
        .descendant(
            of: find.byType(AlertDialog), matching: find.byType(Material))
        .first);
    expect(size.width, lessThanOrEqualTo(600));
    expect(tester.takeException(), isNull);
  });
}
