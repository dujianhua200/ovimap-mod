// v3.61.0 主动审查修复回归：档距塌段、撤销栈空、跨工程清栈。
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ovimap/geo/route_layout.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/state/app_state.dart';

import '_fs_cleanup.dart';

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('ovimap_v361');
    LabelStore.instance.setBaseDirForTest(dir);
  });
  tearDown(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  test('档距规划不塌成超上限单段', () {
    for (var seed = 0; seed < 500; seed++) {
      final plan = PoleSpacing.plan(100.6, 40, 70, 0, Random(seed));
      expect(plan.length, greaterThanOrEqualTo(2), reason: 'seed=$seed $plan');
      for (final s in plan) {
        expect(s, lessThanOrEqualTo(70), reason: 'seed=$seed $plan');
        expect(s, greaterThanOrEqualTo(39), reason: 'seed=$seed $plan');
      }
    }
    expect(PoleSpacing.draw(0.1, 0.2, 0, Random(1)), greaterThan(0));
  });

  test('撤销栈空不删点', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final st = AppState();
    st.setPrefsForTest(await SharedPreferences.getInstance());
    st.labels = [
      MapLabel(id: 'a', typeId: 'concrete', lat: 32.13, lon: 114.08)..seq = 1
    ];
    st.undoDraft();
    expect(st.labels.length, 1, reason: '没有上一步时撤销应无操作');
  });
}
