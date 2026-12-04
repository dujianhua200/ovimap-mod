// v3.56 轨迹转杆路：抽稀、折线等距重采样、落杆成链、AppState 转换接线。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ovimap/geo/geo_util.dart';
import 'package:ovimap/geo/track_to_route.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/state/app_state.dart';

import '_fs_cleanup.dart';

final store = LabelStore.instance;

/// 沿纬度线生成一段轨迹：起点 (32.0, 114.0) 向东，点距约 [stepM] 米。
List<MapLabel> eastTrack(int n, double stepM) {
  // 纬度 32° 处 1 度经度 ≈ 94300 米
  final dLon = stepM / 94300.0;
  return [
    for (var i = 0; i < n; i++)
      MapLabel(typeId: 'track', seq: i + 1, lat: 32.0, lon: 114.0 + i * dLon)
  ];
}

void main() {
  group('TrackToRoute 算法', () {
    test('抽稀：共线中间点被去掉，首末保留', () {
      final pts = eastTrack(11, 10); // 100 米直线
      final out = TrackToRoute.simplify(pts, 5);
      expect(out.length, 2);
      expect(out.first.lon, pts.first.lon);
      expect(out.last.lon, pts.last.lon);
    });

    test('抽稀：明显拐点保留', () {
      final pts = eastTrack(6, 20); // 向东 100 米
      // 末尾向北 60 米（1 度纬度 ≈ 111320 米）
      pts.add(MapLabel(
          typeId: 'track', seq: 7, lat: 32.0 + 60 / 111320.0, lon: pts.last.lon));
      final out = TrackToRoute.simplify(pts, 5);
      expect(out.length, 3, reason: '起点+拐点+终点');
    });

    test('重采样：500 米轨迹按 50 米档距 → 11 个点，间距约 50', () {
      final pts = eastTrack(51, 10); // 500 米
      final out = TrackToRoute.resample(pts, 50);
      expect(out.length, 11);
      for (var i = 1; i < out.length; i++) {
        final d = GeoUtil.haversine(
            out[i - 1][0], out[i - 1][1], out[i][0], out[i][1]);
        expect(d, closeTo(50, 1.5));
      }
      expect(out.first[1], closeTo(114.0, 1e-9));
      expect(out.last[1], closeTo(pts.last.lon, 1e-6));
    });

    test('落杆：杆数=ceil(总长/档距)+1，同线组，序号连续，段距之和≈轨迹长',
        () {
      final pts = eastTrack(53, 10); // 520 米
      final poles = TrackToRoute.toPoles(pts, spacingM: 50);
      expect(poles.length, 12); // ceil(520/50)=11 +1
      expect(poles.first.seq, 1);
      expect(poles.last.seq, 12);
      expect(poles.map((p) => p.lineGroupId).toSet().length, 1);
      expect(poles.every((p) => p.typeId == 'concrete'), isTrue);
      final sum = poles.skip(1).fold(0.0, (s, p) => s + (p.distanceM ?? 0));
      expect(sum, closeTo(TrackToRoute.polylineLength(pts), 3));
      // 成链口径：buildLabelChains 应得到一条 12 杆的链
      final chains = buildLabelChains(poles);
      expect(chains.length, 1);
      expect(chains.single.length, 12);
    });

    test('边界：点数不足返回空；档距大于总长只落首末两杆', () {
      expect(TrackToRoute.toPoles(eastTrack(1, 10)), isEmpty);
      final poles = TrackToRoute.toPoles(eastTrack(3, 10), spacingM: 50);
      expect(poles.length, 2);
    });
  });

  group('AppState 接线', () {
    late Directory dir;
    late AppState st;

    setUpAll(() {
      dir = Directory.systemTemp.createTempSync('ovimap_v356');
      store.setBaseDirForTest(dir);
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

    test('轨迹收藏 → 新杆路工程，原轨迹保留', () async {
      final trackCid = await store.finishCollection(
          name: '轨迹-测试',
          kind: LabelStore.kindTrack,
          folderId: '',
          editMode: 'design',
          labels: eastTrack(51, 10));
      final routeCid = await st.convertTrackToRoute(trackCid, spacingM: 50);
      expect(routeCid, isNotNull);
      final poles = await store.loadCollection(routeCid!);
      expect(poles.length, 11);
      expect(await store.loadCollectionKind(routeCid), LabelStore.kindLabel);
      expect((await store.loadCollection(trackCid)).length, 51,
          reason: '原轨迹不动');
      expect(st.collections.any((m) => m.id == routeCid), isTrue);
    });
  });
}
