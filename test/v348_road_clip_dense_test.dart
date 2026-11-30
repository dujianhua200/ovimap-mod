// 道路裁剪加密护栏（v3.48，用户反馈「30 米和 100 米导出来还是乱七八糟，
// 道路不像道路」）。
//
// 旧实现 `cropRoadsToRoute` / `cropRoadsToBbox` / `_splitByRouteBuffer` 都只判
// **折线顶点**是否落在缓冲带/框内。内置路网顶点极稀疏（实测该区域 2560 条路，
// 点数中位数只有 9，大量是 2 点直线段），于是一条 300 米直路的两个端点都落在
// 30 米带外时 **整条路直接消失** —— 哪怕它的中段正好横穿带内。
//
// 实测（该区域 147 条候选路，线路取图里 GanLu 44 点）：
//  · range=30m：应保留 25 条 / 11971m，旧实现只留 14 条 / 2628m，
//    **整条被误丢 11 条 / 1862m**；
//  · range=100m：应保留 51 条 / 16728m，旧实现只留 45 条 / 7547m，
//    整条被误丢 6 条 / 1049m。
//
// 修法：裁剪前先按 `max(2, rangeM*0.35)` 米把折线加密，让"顶点级判据"等价于
// "段与带是否有交集"。
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'package:ovimap/export/basemap.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String root;
  _FakePathProvider(this.root);
  @override
  Future<String?> getExternalStoragePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

List<List<double>> _ptsOf(List<RoadPoly> rs) =>
    rs.fold(<List<double>>[], (a, r) => a..addAll(r.pts));

double _len(List<List<double>> pts) {
  var s = 0.0;
  for (var i = 1; i < pts.length; i++) {
    final dLat = (pts[i][0] - pts[i - 1][0]) * 110540.0;
    final dLon = (pts[i][1] - pts[i - 1][1]) * 111320.0 * 0.848; // cos(32°)
    s += sqrt(dLat * dLat + dLon * dLon);
  }
  return s;
}

void main() {
  // 线路：沿经度方向的一条直线（两点，够用）。
  final labels = [
    MapLabel(typeId: 'pipe', seq: 1, lat: 32.130, lon: 114.0800, lineGroupId: 'g'),
    MapLabel(typeId: 'pipe', seq: 2, lat: 32.130, lon: 114.0900, lineGroupId: 'g'),
  ];

  group('cropRoadsToRoute：横穿缓冲带的 2 点长段不能再整条丢', () {
    test('300m 直路两端都在 30m 带外、中段横穿 → 必须保留一段', () {
      // 垂直于线路、跨过线路的一段直线：南北各 150m，两顶点距线路 150m。
      // 旧实现：两端都 inside=false → 什么都不留。
      final road = RoadPoly([
        [32.12865, 114.0850], // 南侧 150m
        [32.13135, 114.0850], // 北侧 150m
      ], RoadGrade.residential, '横穿路');

      final out = BasemapFetcher.cropRoadsToRoute([road], labels, 30);
      expect(out, isNotEmpty,
          reason: '两端都在带外但中段横穿 30m 带的路必须保留'
              '（v3.48 加密修的就是这个）');
      final l = _len(_ptsOf(out));
      // 带内部分约 60m（30m 半径 × 2），加密步长 10.5m 带来约 ±10m 误差。
      expect(l, greaterThan(40.0),
          reason: '保留长度应接近带宽 60m（实测 ${l}m）');
      expect(l, lessThan(90.0),
          reason: '不应把整条 300m 都留下来（实测 ${l}m）');
    });

    test('完全远离缓冲带的路仍然整条丢弃（加密不能造成假保留）', () {
      final far = RoadPoly([
        [32.1400, 114.0850],
        [32.1420, 114.0850],
      ], RoadGrade.residential, '远处路');
      expect(BasemapFetcher.cropRoadsToRoute([far], labels, 30), isEmpty);
    });

    test('range=100 比 range=30 保留更多（加密对档位仍敏感）', () {
      final road = RoadPoly([
        [32.12795, 114.0850], // 南侧约 227m
        [32.13205, 114.0850], // 北侧约 227m
      ], RoadGrade.residential, '跨档路');
      final l30 = _len(_ptsOf(BasemapFetcher.cropRoadsToRoute([road], labels, 30)));
      final l100 =
          _len(_ptsOf(BasemapFetcher.cropRoadsToRoute([road], labels, 100)));
      expect(l100, greaterThan(l30 + 50.0),
          reason: '100m 档应比 30m 档多留一大截（30m=${l30}m，100m=${l100}m）');
    });

    test('贴在带内、顶点密集的路长度基本不变（加密不改变已正确的结果）', () {
      final dense = <List<double>>[
        for (var i = 0; i <= 10; i++) [32.130, 114.0840 + i * 0.0001],
      ];
      final out = BasemapFetcher.cropRoadsToRoute(
          [RoadPoly(dense, RoadGrade.residential, '带内路')], labels, 30);
      expect(out.length, 1);
      final l = _len(_ptsOf(out));
      final src = _len(dense);
      expect((l - src).abs() < 1.0, isTrue,
          reason: '全在带内的路不应被加密改变长度（源=${src}m，输出=${l}m）');
    });
  });

  group('cropRoadsToBbox：图幅模式下同样不能再整条丢', () {
    test('横穿整个框的 2 点长段必须保留框内一段', () {
      final bbox = BasemapFetcher.boundsOf(labels, 100); // ±100m
      final road = RoadPoly([
        [32.12500, 114.0850], // 框外南侧（约 555m）
        [32.13500, 114.0850], // 框外北侧（约 555m）
      ], RoadGrade.residential, '纵贯路');

      final out = BasemapFetcher.cropRoadsToBbox([road], bbox);
      expect(out, isNotEmpty,
          reason: '两端都在框外、线穿过框的路必须保留（v3.48 加密修的就是这个）');
      final l = _len(_ptsOf(out));
      expect(l, greaterThan(150.0), reason: '框内一段应约 200m（实测 ${l}m）');
      expect(l, lessThan(300.0), reason: '不应保留整条 1.1km（实测 ${l}m）');
    });
  });

  group('extras（电力/水系）同口径加密', () {
    test('横穿 30m 带的 2 点电力线必须保留一段', () {
      final wire = ExtraPoly([
        [32.12865, 114.0850],
        [32.13135, 114.0850],
      ], 'power', '跨带电力线');
      final out = BasemapFetcher.cropExtrasToRoute([wire], labels, 30);
      expect(out, isNotEmpty, reason: '同 cropRoadsToRoute，横穿带的长直段不能整条丢');
      final l = _len(_ptsOf2(out));
      expect(l, greaterThan(40.0), reason: '保留长度应接近带宽 60m（实测 ${l}m）');
      expect(l, lessThan(90.0), reason: '不应保留整条 300m（实测 ${l}m）');
    });
  });

  // ---------- 端到端：走廊模式导出必须画出横穿线路的长直路 ----------
  //
  // 走真实 `DxfExporter.export` 路径（`clipInjectedBasemap: true` →
  // `_cropByRouteBuffer` → `_splitByRouteBuffer`），确认加密在导出链路里
  // 真的生效，而不只是在 `cropRoadsToRoute` 单测里生效。
  test('E1 走廊 30m 导出：2 点横穿路在 DXF 里出现 DaoLuBian 边线', () async {
    final dir = Directory.systemTemp.createTempSync('v348_e1');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);

    final crossers = <RoadPoly>[
      // 三条彼此平行、都垂直于线路、两端都在 30m 带外的 2 点直路。
      for (var k = 0; k < 3; k++)
        RoadPoly([
          [32.12865, 114.0820 + k * 0.0010],
          [32.13135, 114.0820 + k * 0.0010],
        ], RoadGrade.residential, '横穿$k'),
    ];
    final bm = BasemapData(
      roads: crossers,
      buildings: const <BuildingPoly>[],
      places: const <PlaceFeature>[],
      report: BasemapFetchReport(
        roads: DatasetReport(FetchState.ok,
            source: 'test', count: crossers.length),
        buildings: const DatasetReport(FetchState.ok, source: 'test', count: 0),
        places: const DatasetReport(FetchState.ok, source: 'test', count: 0),
      ),
    );

    final r = await DxfExporter.export(
      name: 'v348_e1',
      labels: labels,
      includeSurroundings: true,
      localBasemap: bm,
      rangeM: 30,
      roadStyle: RoadStyle.hollow,
      coverage: BasemapCoverage.corridor,
    );
    final txt = gbk_bytes.decode(r.file.readAsBytesSync());
    final edge = _countLayer(txt, 'DaoLuBian');
    expect(edge, greaterThan(0),
        reason: '横穿 30m 带的路必须画出边线（旧实现整条丢 → DaoLuBian 为 0，'
            '实测 ${edge} 条）');
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 3)));
}

List<List<double>> _ptsOf2(List<ExtraPoly> xs) =>
    xs.fold(<List<double>>[], (a, e) => a..addAll(e.pts));

/// 数某图层上的 POLYLINE 条数（按 `0\nPOLYLINE` 分块后找 `8\n<layer>`）。
int _countLayer(String txt, String layer) {
  var n = 0;
  final parts = txt.split('\n');
  for (var i = 0; i + 1 < parts.length; i++) {
    if (parts[i].trim() == '0' && parts[i + 1].trim() == 'POLYLINE') {
      // 往后找本实体自己的 8 组码（下一个 0 组码之前）
      for (var j = i + 2; j + 1 < parts.length; j += 2) {
        final code = parts[j].trim();
        if (code == '0') break;
        if (code == '8' && parts[j + 1].trim() == layer) {
          n++;
          break;
        }
      }
    }
  }
  return n;
}
