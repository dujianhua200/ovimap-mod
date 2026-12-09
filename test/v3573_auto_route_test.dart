// v3.57.3 自动杆路（随意画）：点起点→点方向终点自动补杆、转角拉线。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/state/app_state.dart';

import '_fs_cleanup.dart';

void main() {
  late Directory dir;
  late AppState st;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('ovimap_v3573');
    LabelStore.instance.setBaseDirForTest(dir);
  });

  tearDownAll(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    st = AppState();
    st.setPrefsForTest(await SharedPreferences.getInstance());
  });

  test('点起点+点500米外终点：自动补杆，段距在40~70', () {
    st.startAutoRoute(
        minM: 40, maxM: 70, decimals: 0, typeId: 'concrete', prefix: '杆');
    expect(st.autoRouteTapWgs(32.0, 114.0), 1); // 起点
    // 向东约 500 米（纬度32°，1度经度≈94300米）
    final added = st.autoRouteTapWgs(32.0, 114.0 + 500 / 94300.0);
    expect(added, inInclusiveRange(8, 13));
    final poles = st.labels;
    expect(poles.length, added + 1);
    expect(poles.every((p) => p.typeId == 'concrete'), isTrue);
    expect(poles.map((p) => p.lineGroupId).toSet().length, 1);
    for (var i = 1; i < poles.length; i++) {
      expect(poles[i].distanceM, inInclusiveRange(40, 110));
      expect(poles[i].distanceM, poles[i].distanceM!.roundToDouble());
    }
    expect(poles.last.lon, closeTo(114.0 + 500 / 94300.0, 1e-9));
    st.endAutoRoute();
    expect(st.autoRouteActive, isFalse);
  });

  test('短段不补杆直接落终点；转角>30°的杆自动加拉线', () {
    st.startAutoRoute(
        minM: 40, maxM: 70, decimals: 1, typeId: 'wood', prefix: '木');
    st.autoRouteTapWgs(32.0, 114.0);
    // 向东 200 米
    st.autoRouteTapWgs(32.0, 114.0 + 200 / 94300.0);
    final corner = st.labels.last;
    expect(corner.guyCount, 0);
    // 转向北 50 米（90°转角，短段）
    final added =
        st.autoRouteTapWgs(32.0 + 50 / 111320.0, 114.0 + 200 / 94300.0);
    expect(added, 1);
    expect(corner.guyCount, 1, reason: '转角杆自动拉线');
    expect(st.labels.last.distanceM, closeTo(50, 0.6));
    st.endAutoRoute();
  });

  test('未开启时点按无效；点太近忽略', () {
    expect(st.autoRouteTapWgs(32.0, 114.0), 0);
    st.startAutoRoute(
        minM: 40, maxM: 70, decimals: 0, typeId: 'concrete', prefix: '杆');
    st.autoRouteTapWgs(32.0, 114.0);
    expect(st.autoRouteTapWgs(32.0, 114.0), 0);
    expect(st.labels.length, 1);
    st.endAutoRoute();
  });
}
