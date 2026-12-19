// UI 审查缺陷修复护栏：
//  1. 打开收藏/新建覆盖未保存草稿先确认；
//  2. 属性/竣工弹窗懒压快照（取消/无改动不产生空撤销步、不清重做）；
//  3. 右栏首次改动压快照、dispose 提交未保存改动；
//  4. 收藏点删除先确认；
//  5. 照片删除随保存提交、取消不生效；
//  8. 移动端收藏菜单有「导出工程文件 .ovimap」入口。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/state/app_state.dart';
import 'package:ovimap/sync/sync_controller.dart';
import 'package:ovimap/ui/desktop/right_panel.dart';
import 'package:ovimap/ui/dialogs.dart';
import 'package:ovimap/ui/drawer_panel.dart';

import '_fs_cleanup.dart';

void main() {
  late Directory dir;
  late AppState st;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('ovimap_ui_audit');
    LabelStore.instance.setBaseDirForTest(dir);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    st = AppState();
    st.setPrefsForTest(await SharedPreferences.getInstance());
  });
  tearDown(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  MapLabel pole(String id, {int seq = 1, String name = ''}) => MapLabel(
    id: id,
    typeId: 'concrete',
    seq: seq,
    lat: 32.13 + seq * 0.001,
    lon: 114.08,
    name: name,
    lineGroupId: 'g1',
  );

  Future<void> mountButton(
    WidgetTester tester,
    String text,
    void Function(BuildContext) onTap,
  ) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(onPressed: () => onTap(ctx), child: Text(text)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('草稿覆盖确认判定', () {
    test('空草稿不确认；未保存草稿确认；已绑定收藏/打开当前工程不确认', () {
      expect(draftNeedsDiscardConfirm(st, targetCid: 'c1'), isFalse);
      st.labels.add(pole('a'));
      expect(
        draftNeedsDiscardConfirm(st, targetCid: 'c1'),
        isTrue,
        reason: '未保存草稿会被覆盖',
      );
      expect(draftNeedsDiscardConfirm(st), isTrue, reason: '新建同理');
      st.activeCollectionId = 'c2';
      expect(
        draftNeedsDiscardConfirm(st, targetCid: 'c1'),
        isFalse,
        reason: '已绑定收藏的草稿改动已同步写回收藏文件，切换不丢',
      );
      expect(draftNeedsDiscardConfirm(st, targetCid: 'c2'), isFalse);
    });

    testWidgets('确认框：取消不继续，放弃草稿才继续', (tester) async {
      st.labels.add(pole('a'));
      bool? result;
      await mountButton(tester, 'open', (ctx) async {
        result = await confirmDiscardUnsavedDraft(
          ctx,
          st,
          action: '打开「某工程」',
          targetCid: 'c1',
        );
      });
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('草稿尚未保存'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(result, isFalse);

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃草稿'));
      await tester.pumpAndSettle();
      expect(result, isTrue);
      expect(st.labels.length, 1, reason: '确认函数本身不动草稿，覆盖由调用方执行');
    });
  });

  group('属性弹窗懒压快照', () {
    testWidgets('打开后取消：无空撤销步、重做不被清', (tester) async {
      final a = pole('a', name: 'GK-1');
      st.labels.add(a);
      // 造一个重做栈：压快照后改名再撤销。
      st.pushUndoSnapshot();
      a.name = 'GK-1改';
      st.undoDraft();
      expect(st.canUndoSnapshot, isFalse);
      expect(st.canRedo, isTrue);

      await mountButton(
        tester,
        'props',
        (ctx) => showLabelProperties(ctx, st, st.labels.first),
      );
      await tester.tap(find.text('props'));
      await tester.pumpAndSettle();
      expect(find.text('标签属性'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(st.canUndoSnapshot, isFalse, reason: '取消不应产生空撤销步');
      expect(st.canRedo, isTrue, reason: '取消不应清重做');
    });

    testWidgets('保存无改动不压步；改名保存一步撤销/重做', (tester) async {
      final a = pole('a', name: 'GK-1');
      st.labels.add(a);
      await mountButton(
        tester,
        'props',
        (ctx) => showLabelProperties(ctx, st, a),
      );
      await tester.tap(find.text('props'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(st.canUndoSnapshot, isFalse, reason: '无改动保存不压空步');

      await tester.tap(find.text('props'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'GK-1改');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(st.labels.first.name, 'GK-1改');
      expect(st.canUndoSnapshot, isTrue);
      st.undoDraft();
      expect(st.labels.first.name, 'GK-1', reason: '撤销只回退本次编辑');
      st.redo();
      expect(st.labels.first.name, 'GK-1改');
    });

    testWidgets('照片删除随保存提交：取消不生效，保存才移除', (tester) async {
      final a = pole('a', name: 'GK-1')..photoPaths.add('a_1.jpg');
      st.labels.add(a);
      await mountButton(
        tester,
        'props',
        (ctx) => showLabelProperties(ctx, st, a),
      );
      await tester.tap(find.text('props'));
      await tester.pumpAndSettle();
      // 缩略图路径是真实文件 IO，假时钟下需 runAsync 等它完成；
      // 文件不存在走 errorBuilder 图标。
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      await tester.longPress(find.byType(ClipRRect).first);
      await tester.pumpAndSettle();
      expect(find.text('删除照片？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(a.photoPaths, ['a_1.jpg'], reason: '未保存前 label 不动');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(a.photoPaths, ['a_1.jpg'], reason: '取消后照片删除不生效');

      await tester.tap(find.text('props'));
      await tester.pumpAndSettle();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      await tester.longPress(find.byType(ClipRRect).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(a.photoPaths, isEmpty, reason: '保存后照片移除提交');
      expect(st.canUndoSnapshot, isTrue, reason: '照片改动也是一步撤销');
      st.undoDraft();
      expect(st.labels.first.photoPaths, ['a_1.jpg']);
    });
  });

  group('竣工弹窗懒压快照', () {
    testWidgets('跳过不压步不清重做；改距离保存可一步撤销', (tester) async {
      final a = pole('a', seq: 1);
      final b = pole('b', seq: 2);
      st.labels.addAll([a, b]);
      st.pushUndoSnapshot();
      b.name = 'x';
      st.undoDraft();
      expect(st.canRedo, isTrue);
      final bb = st.labels.last;

      await mountButton(
        tester,
        'seg',
        (ctx) => showCompletionSegDialog(ctx, st, bb),
      );
      await tester.tap(find.text('seg'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('跳过（用自动）'));
      await tester.pumpAndSettle();
      expect(st.canUndoSnapshot, isFalse);
      expect(st.canRedo, isTrue);

      await tester.tap(find.text('seg'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '42.5');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(bb.distanceM, 42.5);
      st.undoDraft();
      expect(st.labels.last.distanceM, isNull, reason: '撤销只回退距离修改不撤点');
      expect(st.labels.length, 2);
    });
  });

  group('右栏撤销与 dispose 提交', () {
    Future<void> mountPanel(
      WidgetTester tester,
      MapLabel l, {
      String cid = '',
    }) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 1000,
              child: RightPanel(
                st: st,
                label: l,
                sourceCid: cid,
                onCleared: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('首次改动压快照，保存后撤销回退改名', (tester) async {
      final a = pole('a', seq: 1, name: 'GK-1');
      final b = pole('b', seq: 2, name: 'GK-2');
      st.labels.addAll([a, b]);
      await mountPanel(tester, b);
      expect(st.canUndoSnapshot, isFalse);
      await tester.enterText(find.widgetWithText(TextField, '名称'), 'GK-2改');
      await tester.pumpAndSettle();
      expect(st.canUndoSnapshot, isTrue, reason: '首次 dirty 即压改前快照');
      await tester.ensureVisible(find.text('保存改动'));
      await tester.tap(find.text('保存改动'));
      await tester.pumpAndSettle();
      expect(b.name, 'GK-2改');
      st.undoDraft();
      expect(st.labels.last.name, 'GK-2');
    });

    testWidgets('dispose 时未保存改动自动提交', (tester) async {
      final a = pole('a', seq: 1, name: 'GK-1');
      final b = pole('b', seq: 2, name: 'GK-2');
      st.labels.addAll([a, b]);
      await mountPanel(tester, b);
      await tester.enterText(find.widgetWithText(TextField, '名称'), 'GK-2改');
      await tester.pumpAndSettle();
      expect(b.name, 'GK-2', reason: '未保存前 label 不动');
      // 壳收起右栏：整个面板被移除。
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(b.name, 'GK-2改', reason: 'dispose 必须提交 dirty 改动');
    });

    testWidgets('收藏点删除先确认：取消保留，确认删除', (tester) async {
      final b = pole('b', seq: 2, name: 'GK-2');
      st.overlayLabels['c1'] = [b];
      await mountPanel(tester, b, cid: 'c1');
      await tester.ensureVisible(find.text('删除点'));
      await tester.tap(find.text('删除点'));
      await tester.pumpAndSettle();
      expect(find.text('删除收藏点'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(st.overlayLabels['c1']!.length, 1, reason: '取消不删');

      await tester.ensureVisible(find.text('删除点'));
      await tester.tap(find.text('删除点'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(st.overlayLabels['c1'], isEmpty);
    });
  });

  testWidgets('移动端收藏菜单含「导出工程文件 .ovimap」', (tester) async {
    st.collections = [CollectionMeta(id: 'c1', name: '工程甲', count: 3)];
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      Provider<SyncController?>.value(
        value: null,
        child: MaterialApp(
          home: Scaffold(body: FavoritesDrawer(st: st)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('工程甲'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('导出工程文件 .ovimap'), findsOneWidget);
  });

  test('CadCraft 双文件一次分享（源码接线）', () {
    final s = File('lib/ui/dialogs.dart').readAsStringSync();
    expect(
      s.contains('shareFiles(context, [r.geojsonFile, r.dxfFile])'),
      isTrue,
    );
    expect(s.contains('shareFile(context, r.geojsonFile)'), isFalse);
    expect(s.contains('shareFile(context, r.dxfFile)'), isFalse);
  });
}
