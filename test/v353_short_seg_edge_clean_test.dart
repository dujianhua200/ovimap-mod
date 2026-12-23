// v3.53：短段加密采样 + 近重合边线合并 + 转角封口 + 道路图源开关。
//
// 背景（98989/7777.dxf 实测，v3.52 导出）：
//   · 路口短段（中央分隔带穿越段，长约 11m）被双源各画一遍、
//     错位 2.3 图纸单位（≈7m）：15m 步长采样下短段只有 2 个
//     采样点，采样点落在偏移峰值处时近档重叠率为 0，整段漏判；
//   · DXF 边线层有间距 0.22~2.0 单位的近重合平行边线残留；
//   · 路口转角开口：主路边线被修剪后停在距支路边线 2~3 单位处；
//   · 用户要求道路也加图源三档开关（照建筑开关镜像）。
//
// 本文件锁住四处新行为：
//   1. basemap 短段加密采样（总长 <30m 每 5m、长路 15m）；
//   2. DXF 近重合边线合并（间距 <0.5 且投影重叠 >50%，≥85% 段整条丢）；
//   3. DXF 转角封口（端点延伸 ≤3.5 单位碰到异边线才接，穿建筑不延）；
//   4. 道路图源三档合并口径（mergeBundledRoadsFor）。

import 'dart:convert' show latin1;
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/basemap.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/models/label_type.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/symbols/symbol_catalog.dart';

const double _lat0 = 32.170000;
const double _lon0 = 114.118000;
const double _dLatPerM = 1.0 / 110540.0;
const double _dLonPerM = 1.0 / (111320.0 * 0.8462); // cos(32.17°)

/// 米制偏移点：以 (_lat0, _lon0) 为原点，东 [xM]、北 [yM]。
List<double> ptM(double xM, double yM) =>
    [_lat0 + yM * _dLatPerM, _lon0 + xM * _dLonPerM];

/// 东向直路：起点 (lat, lon)，向东 [lenM] 米，[n] 个点。
RoadPoly eastRoad(double lat, double lon, double lenM,
    {int n = 5, RoadGrade grade = RoadGrade.residential, String name = '测试路'}) {
  return RoadPoly(
    [
      for (var i = 0; i < n; i++) [lat, lon + lenM * _dLonPerM * i / (n - 1)],
    ],
    grade,
    name,
  );
}

/// 解析 DXF 文本里 DaoLuBian 的全部折线（R12 POLYLINE 形态）。
List<List<List<double>>> parseEdges(String txt) {
  final out = <List<List<double>>>[];
  final entRe = RegExp('0\nPOLYLINE\n8\nDaoLuBian\n66\n1\n');
  for (final m in entRe.allMatches(txt)) {
    final end = txt.indexOf('0\nSEQEND', m.end);
    final body = txt.substring(m.end, end < 0 ? txt.length : end);
    final pts = <List<double>>[
      for (final vm in RegExp(
              r'0\nVERTEX\n8\n[^\n]*\n10\n([-\d.]+)\n20\n([-\d.]+)')
          .allMatches(body))
        [double.parse(vm.group(1)!), double.parse(vm.group(2)!)],
    ];
    if (pts.length >= 2) out.add(pts);
  }
  return out;
}

double edgeLen(List<List<double>> p) {
  var L = 0.0;
  for (var i = 1; i < p.length; i++) {
    L += math.sqrt(
        math.pow(p[i][0] - p[i - 1][0], 2) + math.pow(p[i][1] - p[i - 1][1], 2));
  }
  return L;
}

BasemapData dataOf(List<RoadPoly> roads,
        {List<BuildingPoly> buildings = const []}) =>
    BasemapData(
      roads: roads,
      buildings: buildings,
      places: const [],
      report: const BasemapFetchReport(
        roads: DatasetReport(FetchState.ok, source: 'test'),
        buildings: DatasetReport(FetchState.ok, source: 'test'),
        places: DatasetReport(FetchState.ok, source: 'test'),
        extras: DatasetReport(FetchState.ok, source: 'test'),
      ),
    );

List<MapLabel> testLabels() => [
      for (var i = 0; i < 8; i++)
        MapLabel(
          typeId: 'gl003',
          seq: i + 1,
          lat: 32.140 + i * 0.0005,
          lon: 114.085,
          lineGroupId: 'g',
          name: 'P${i + 1}',
          distanceM: 55,
        ),
    ];

void main() {
  group('v3.53 短段加密采样（路口短段双源漏判）', () {
    // 网络路为波浪形折线（米制顶点）：谷底距候选路 11m、
    // 波峰 14.4m（垂距约 13.0m，落在远档）。候选路为 28m
    // 直线（<30m 走加密采样）：5m 步长 6 个采样点里 4 个近档
    // 命中（近档 67%、远档 100% → 两级判据判重）；15m 步长
    // 2 个采样点恰落在两个波峰处（近档 0% → 漏判）。
    final network = [
      RoadPoly(
        [ptM(0, 11), ptM(7, 14.4), ptM(14, 11), ptM(21, 14.4), ptM(28, 11)],
        RoadGrade.residential,
        '网络路',
      ),
    ];
    final candidate = eastRoad(_lat0, _lon0, 28, n: 2, name: '短候选路');

    test('28m 短候选路（波浪偏移 11~14.4m）→ 加密采样判重丢弃', () {
      expect(BasemapFetcher.roadMostlyOverlapsFor(network, candidate), isTrue,
          reason: '5m 步长 6 采样点：近档 4/6、远档 6/6，两级判据应判重');
    });

    test('同一条短路强制旧 15m 步长 → 漏判，证明加密采样在起作用', () {
      expect(
        BasemapFetcher.roadMostlyOverlapsFor(network, candidate,
            sampleStepM: 15),
        isFalse,
        reason: '15m 步长 2 采样点都落在波峰（垂距约 13m）：近档 0%，旧口径漏判',
      );
    });

    test('11m 短候选路与网络路错位 7m → 判重丢弃', () {
      final net = [eastRoad(_lat0, _lon0, 100, n: 5)];
      final cand = eastRoad(_lat0 + 7 * _dLatPerM, _lon0, 11, n: 2);
      expect(BasemapFetcher.roadMostlyOverlapsFor(net, cand), isTrue);
    });
  });

  group('v3.53 道路图源三档合并口径', () {
    const cosLat = 0.8462;
    final netRoad = eastRoad(_lat0, _lon0, 300, n: 4, name: '网络路');
    final bRoad =
        eastRoad(_lat0 + 500 * _dLatPerM, _lon0, 300, n: 4, name: '内置路');

    test('枚举解析：三档往返一致，未知回落自动合并', () {
      expect(RoadSource.fromName('auto'), RoadSource.auto);
      expect(RoadSource.fromName('networkOnly'), RoadSource.networkOnly);
      expect(RoadSource.fromName('bundledOnly'), RoadSource.bundledOnly);
      expect(RoadSource.fromName(null), RoadSource.auto);
      expect(RoadSource.fromName('xxx'), RoadSource.auto);
    });

    test('只用网络：内置路全部不并入（原样返回）', () {
      final network = [netRoad];
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: network,
        bundled: [bRoad],
        source: RoadSource.networkOnly,
        cosLat: cosLat,
      );
      expect(identical(out, network), isTrue);
      expect(out.single.name, '网络路');
    });

    test('只用内置：网络路丢弃，只剩内置路', () {
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: [netRoad],
        bundled: [bRoad],
        source: RoadSource.bundledOnly,
        cosLat: cosLat,
      );
      expect(out, hasLength(1));
      expect(out.single.name, '内置路');
    });

    test('只用内置但内置为空 → 回落网络（不整图无路）', () {
      final network = [netRoad];
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: network,
        bundled: const [],
        source: RoadSource.bundledOnly,
        cosLat: cosLat,
      );
      expect(identical(out, network), isTrue);
    });

    test('只用内置：内置内部重复路自去重', () {
      final dup = eastRoad(_lat0 + 500 * _dLatPerM, _lon0, 300,
          n: 4, name: '内置路');
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: [netRoad],
        bundled: [bRoad, dup],
        source: RoadSource.bundledOnly,
        cosLat: cosLat,
      );
      expect(out, hasLength(1), reason: '两条完全相同的内置路只留一条');
    });

    test('自动合并：远处内置路补白保留，网络路在前', () {
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: [netRoad],
        bundled: [bRoad],
        source: RoadSource.auto,
        cosLat: cosLat,
      );
      expect(out, hasLength(2));
      expect(out.first.name, '网络路');
      expect(out.last.name, '内置路');
    });

    test('自动合并：与网络路完全相同的内置路被去重', () {
      final dup = eastRoad(_lat0, _lon0, 300, n: 4, name: '网络路');
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: [netRoad],
        bundled: [dup],
        source: RoadSource.auto,
        cosLat: cosLat,
      );
      expect(out, hasLength(1));
    });

    test('自动合并且内置为空 → 原样返回网络（旧行为）', () {
      final network = [netRoad];
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: network,
        bundled: const [],
        source: RoadSource.auto,
        cosLat: cosLat,
      );
      expect(identical(out, network), isTrue);
    });
  });

  group('v3.53 DXF 边线兜底（近重合合并 + 转角封口）', () {
    late Directory tmp;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      tmp = Directory.systemTemp.createTempSync('ov_v353');
      LabelStore.instance.setBaseDirForTest(tmp);
      AppPaths.setBaseForTest(tmp);
      LabelType.installCatalog(SymbolCatalog.fromTextSync(
          File('assets/dxf/lispblock.dxf').readAsStringSync()));
    });

    tearDown(() => AppPaths.clearForTest());

    Future<List<List<List<double>>>> exportEdges(
      List<RoadPoly> roads, {
      List<BuildingPoly> buildings = const [],
      String name = 'v353',
    }) async {
      final r = await DxfExporter.export(
        name: name,
        labels: testLabels(),
        version: DxfVersion.r12,
        fixedScale: 3000,
        basemap: dataOf(roads, buildings: buildings),
        includeSurroundings: true,
        rangeM: 500,
        clipInjectedBasemap: false,
        showLegend: false,
        showTitleBlock: false,
        showNorthArrow: false,
        roadStyle: RoadStyle.hollow,
        // v3.53 锁定近重合边线/转角逻辑；宽中央分隔带简化由 v363 测试覆盖。
        mergeDualCarriageways: false,
      );
      return parseEdges(latin1.decode(r.file.readAsBytesSync()));
    }

    RoadPoly ewTrunk(double lat, String name) => RoadPoly(
          [
            [lat, 114.080],
            [lat, 114.090],
          ],
          RoadGrade.trunk,
          name,
        );

    test('两条 trunk 中心线距 14.4m（内侧边线间距 0.3 单位）→ 只剩三条边线',
        () async {
      // trunk 半宽 2.25 单位；中心距 14.4m = 4.8 单位，
      // 带层面 hitTol = 4.5 < 4.8 不判重（两条带都画），
      // 内侧边线间距 4.8-4.5 = 0.3 < 0.5 → 边线层合并掉一条。
      final edges = await exportEdges([
        ewTrunk(32.1430, '大道甲'),
        ewTrunk(32.1430 + 14.4 * _dLatPerM, '大道乙'),
      ], name: 'v353_edge_dup');
      final total = edges.fold(0.0, (s, e) => s + edgeLen(e));
      // ignore: avoid_print
      print('近重合边线合并后 ${edges.length} 条，总长 ${total.toStringAsFixed(0)}');
      // 四条边线 ≈ 1256；合并掉一条 ≈ 942
      expect(total, lessThan(1100), reason: '间距 0.3 单位的内侧边线应被合并');
      expect(total, greaterThan(800), reason: '只应少一条边线，其余三条都在');
    });

    test('两条 trunk 中心线距 22.5m（内侧边线间距 3 单位）→ 四条边线都在',
        () async {
      final edges = await exportEdges([
        ewTrunk(32.1430, '大道甲'),
        ewTrunk(32.1430 + 22.5 * _dLatPerM, '大道乙'),
      ], name: 'v353_edge_keep');
      final total = edges.fold(0.0, (s, e) => s + edgeLen(e));
      expect(total, greaterThan(1100),
          reason: '边线间距 3 单位是正常路幅，不应被合并');
    });

    test('单条 residential 路的正常双边（间距 1.8 单位）不误删', () async {
      final edges = await exportEdges([
        RoadPoly(
          [
            [32.1430, 114.080],
            [32.1430, 114.090],
          ],
          RoadGrade.residential,
          '小路',
        ),
      ], name: 'v353_edge_single');
      final total = edges.fold(0.0, (s, e) => s + edgeLen(e));
      expect(total, greaterThan(550), reason: '一条路的两条边线都应保留');
    });

    // —— 转角封口 ——
    // 主路 trunk 东西向；支路 residential 南北向，北端停在主路
    // 中心线以南 13.65m（=4.55 单位），边线距主路南边线差
    // 4.55-2.25 = 2.3 单位（98989 实测形态）。
    final mainRoad = ewTrunk(32.1430, '主路');
    RoadPoly sideRoad(double endSouthM) => RoadPoly(
          [
            [32.1430 - 100 * _dLatPerM, 114.085],
            [32.1430 - endSouthM * _dLatPerM, 114.085],
          ],
          RoadGrade.residential,
          '支路',
        );

    /// 主路南边线 Y 与支路边线最大 Y（图纸单位）。
    (double, double) junctionYs(List<List<List<double>>> edges) {
      var southY = double.infinity;
      var sideMaxY = -double.infinity;
      for (final e in edges) {
        final dx = (e.last[0] - e.first[0]).abs();
        final dy = (e.last[1] - e.first[1]).abs();
        if (dx > 200 && dy < dx * 0.2) {
          // 主路边线（长水平线）：取较小 Y 为南边线
          southY = math.min(southY, e.first[1]);
        } else if (dy > 20 && dx < dy * 0.2) {
          // 支路边线（竖线）
          for (final p in e) {
            sideMaxY = math.max(sideMaxY, p[1]);
          }
        }
      }
      return (southY, sideMaxY);
    }

    test('支路边线差 2.3 单位够到主路边线 → 转角封口接上', () async {
      final edges = await exportEdges([mainRoad, sideRoad(13.65)],
          name: 'v353_corner');
      final (southY, sideMaxY) = junctionYs(edges);
      expect(southY.isFinite && sideMaxY.isFinite, isTrue,
          reason: '应能识别出主路边线与支路边线');
      expect((sideMaxY - southY).abs(), lessThan(0.2),
          reason: '支路边线应延长到主路南边线（封口）');
    });

    test('支路差 7.75 单位（射程外）的真断头 → 不延伸', () async {
      final edges = await exportEdges([mainRoad, sideRoad(30)],
          name: 'v353_corner_far');
      final (southY, sideMaxY) = junctionYs(edges);
      expect(southY - sideMaxY, greaterThan(5),
          reason: '端点距主路边线 7.75 单位 > 3.5 射程，不应延伸');
    });

    test('延伸路径被建筑挡住 → 不封口', () async {
      // 建筑横在支路端点与主路之间：纬度主路以南 8~13m，
      // 经度支路以西 5m 到以东 25m（质心不在任何中心线上，
      // 不会被建筑推离挪走）。
      final ring = <List<double>>[
        [32.1430 - 13 * _dLatPerM, 114.085 - 5 * _dLonPerM],
        [32.1430 - 13 * _dLatPerM, 114.085 + 25 * _dLonPerM],
        [32.1430 - 8 * _dLatPerM, 114.085 + 25 * _dLonPerM],
        [32.1430 - 8 * _dLatPerM, 114.085 - 5 * _dLonPerM],
        [32.1430 - 13 * _dLatPerM, 114.085 - 5 * _dLonPerM],
      ];
      final edges = await exportEdges(
        [mainRoad, sideRoad(13.65)],
        buildings: [BuildingPoly([ring], '')],
        name: 'v353_corner_bld',
      );
      final (southY, sideMaxY) = junctionYs(edges);
      expect(southY - sideMaxY, greaterThan(1.5),
          reason: '延伸段穿入建筑环时不应封口（仍差约 2.3 单位）');
    });
  });
}
