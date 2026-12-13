// v3.60.2 撤销口径：一次操作一步，绝不一次撤全部。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
}
