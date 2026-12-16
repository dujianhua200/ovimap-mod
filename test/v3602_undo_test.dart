// v3.60.2 撤销口径：一次操作一步，绝不一次撤全部。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/state/app_state.dart';

import '_fs_cleanup.dart';

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('ovimap_v3602');
    LabelStore.instance.setBaseDirForTest(dir);
  });
  tearDown(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  test('逐点打点逐点撤销，编辑一步撤销', () async {
    final st = AppState();
    st.labels = [];
    for (var i = 0; i < 3; i++) {
      st.pushUndoSnapshot();
      st.labels.add(MapLabel(
          id: 'p$i', typeId: 'concrete', lat: 32.13 + i * 0.001, lon: 114.08)
        ..seq = i + 1);
    }
    st.undoDraft();
    expect(st.labels.length, 2, reason: '撤销一次只回退一个点');
    st.undoDraft();
    expect(st.labels.length, 1);
    // 编辑距离（对话框打开时压快照）后撤销只回退编辑
    st.pushUndoSnapshot();
    st.labels.first.distanceM = 42.5;
    st.undoDraft();
    expect(st.labels.length, 1, reason: '撤销编辑不撤点');
    expect(st.labels.first.distanceM, isNull);
    st.redo();
    expect(st.labels.first.distanceM, 42.5);
  });

  test('自动杆路每点一次一步，撤销不撤整条', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final st = AppState();
    st.setPrefsForTest(await SharedPreferences.getInstance());
    st.labels = [];
    st.startAutoRoute(
        minM: 40, maxM: 70, decimals: 0, typeId: 'concrete', prefix: 'GK');
    st.autoRouteTapWgs(32.13, 114.08); // 起点
    st.autoRouteTapWgs(32.1345, 114.08); // 约500米，补多杆
    final afterSecond = st.labels.length;
    expect(afterSecond, greaterThan(2));
    st.autoRouteTapWgs(32.1345, 114.0845); // 转向再一段
    final afterThird = st.labels.length;
    expect(afterThird, greaterThan(afterSecond));
    st.undoDraft();
    expect(st.labels.length, afterSecond,
        reason: '撤销只撤上一次点按，不撤整条杆路');
    st.undoDraft();
    expect(st.labels.length, 1, reason: '再撤一步只剩起点');
    st.undoDraft();
    expect(st.labels.length, 0);
  });
}
