// T 字/十字/斜交路口边线缝隙修复（用户截图：路口白色边线断开、错位）。
//
// 根因：支路中心线差几米不到主路（双源去重删连接段、走廊裁剪、
// 源数据未接上）时边线悬空；旧转角封口射程仅 3.5 图纸单位且
// 只沿自身方向射线求交，双源错位时射线从异边线端点旁擦过。
// 修复：射程扩到 6 单位 + 射线落空时连异边线最近点斜接封口。
//
// 判定：路口附近（距图面中心 < 25 单位）边线端点到其它边线的
// 最近距离 > 0.2 单位即悬空端点；合成路网应为 0。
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

const double _lat0 = 32.1430;
const double _lon0 = 114.0850;
const double _dLatPerM = 1.0 / 110540.0;
const double _dLonPerM = 1.0 / (111320.0 * 0.8462);

List<double> ptM(double xM, double yM) =>
    [_lat0 + yM * _dLatPerM, _lon0 + xM * _dLonPerM];

RoadPoly roadM(List<List<double>> ptsM, RoadGrade grade) => RoadPoly(
      [for (final p in ptsM) ptM(p[0], p[1])],
      grade,
      '',
    );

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

double _distSeg(List<double> p, List<double> a, List<double> b) {
  final dx = b[0] - a[0], dy = b[1] - a[1];
  final l2 = dx * dx + dy * dy;
  var t = l2 < 1e-18 ? 0.0 : ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / l2;
  t = t.clamp(0.0, 1.0);
  final qx = a[0] + dx * t, qy = a[1] + dy * t;
  return math.sqrt((p[0] - qx) * (p[0] - qx) + (p[1] - qy) * (p[1] - qy));
}

/// 路口附近悬空端点数：端点距图面边线包围盒中心 < 25 单位
/// （排除道路外端），且到其它边线最近距离 > 0.2 单位。
int danglingNearJunction(List<List<List<double>>> edges) {
  var minX = double.infinity, maxX = -double.infinity;
  var minY = double.infinity, maxY = -double.infinity;
  for (final e in edges) {
    for (final p in e) {
      minX = math.min(minX, p[0]);
      maxX = math.max(maxX, p[0]);
      minY = math.min(minY, p[1]);
      maxY = math.max(maxY, p[1]);
    }
  }
  final cx = (minX + maxX) / 2, cy = (minY + maxY) / 2;
  var n = 0;
  for (var i = 0; i < edges.length; i++) {
    for (final end in [edges[i].first, edges[i].last]) {
      final dc = math.sqrt(
          (end[0] - cx) * (end[0] - cx) + (end[1] - cy) * (end[1] - cy));
      if (dc > 25) continue;
      var best = double.infinity;
      for (var j = 0; j < edges.length; j++) {
        if (j == i) continue;
        for (var k = 1; k < edges[j].length; k++) {
          best = math.min(best, _distSeg(end, edges[j][k - 1], edges[j][k]));
        }
      }
      if (best > 0.2) n++;
    }
  }
  return n;
}

void main() {
  late Directory tmp;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = Directory.systemTemp.createTempSync('ov_junction');
    LabelStore.instance.setBaseDirForTest(tmp);
    AppPaths.setBaseForTest(tmp);
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });

  tearDown(() => AppPaths.clearForTest());

  Future<List<List<List<double>>>> exportEdges(
      List<RoadPoly> roads, String name) async {
    final labels = [
      for (var i = 0; i < 4; i++)
        MapLabel(
          typeId: 'gl003',
          seq: i + 1,
          lat: _lat0 + i * 40 * _dLatPerM,
          lon: _lon0,
          lineGroupId: 'g',
          distanceM: 40,
        ),
    ];
    final r = await DxfExporter.export(
      name: name,
      labels: labels,
      version: DxfVersion.r12,
      fixedScale: 2000,
      basemap: BasemapData(
        roads: roads,
        buildings: const [],
        places: const [],
        report: const BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, source: 'test'),
          buildings: DatasetReport(FetchState.ok, source: 'test'),
          places: DatasetReport(FetchState.ok, source: 'test'),
          extras: DatasetReport(FetchState.ok, source: 'test'),
        ),
      ),
      includeSurroundings: true,
      rangeM: 500,
      clipInjectedBasemap: false,
      showLegend: false,
      showTitleBlock: false,
      showNorthArrow: false,
      roadStyle: RoadStyle.hollow,
    );
    return parseEdges(latin1.decode(r.file.readAsBytesSync()));
  }

  // 主路 primary 东西向（半宽 1.9 单位，1:2000 下 1 单位 = 2m）
  final mainRoad = roadM([
    [-150, 0],
    [150, 0]
  ], RoadGrade.primary);

  test('T字：支路到主路中心 → 路口无悬空端点', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [0, 120],
        [0, 0]
      ], RoadGrade.residential),
    ], 'junc_t_ok');
    expect(danglingNearJunction(edges), 0);
  });

  test('T字：支路差 10m 不到主路中心（边线缺口约 3 单位）→ 封口', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [0, 120],
        [0, 10]
      ], RoadGrade.residential),
    ], 'junc_t_short10');
    expect(danglingNearJunction(edges), 0,
        reason: '支路边线应延伸接到主路边线，不留 T 口缝隙');
  });

  test('T字：支路差 15m（边线缺口约 6 单位内）→ 封口', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [0, 120],
        [0, 15]
      ], RoadGrade.residential),
    ], 'junc_t_short16');
    expect(danglingNearJunction(edges), 0);
  });

  test('十字路口 → 无悬空端点', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [0, -120],
        [0, 120]
      ], RoadGrade.residential),
    ], 'junc_cross');
    expect(danglingNearJunction(edges), 0);
  });

  test('斜交 45° 支路差 12m 不到主路 → 封口不错位', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [85, 85],
        [8.5, 8.5]
      ], RoadGrade.residential),
    ], 'junc_diag');
    expect(danglingNearJunction(edges), 0);
  });

  test('错位：支路横向偏 6m 且差 10m 不到主路 → 斜接封口', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [6, 120],
        [6, 10]
      ], RoadGrade.residential),
    ], 'junc_offset');
    expect(danglingNearJunction(edges), 0);
  });

  test('弯道主路 + T 支路（主路在路口弯折）→ 无悬空端点', () async {
    final edges = await exportEdges([
      roadM([
        [-150, 0],
        [-30, 3],
        [45, -3],
        [150, 0]
      ], RoadGrade.primary),
      roadM([
        [0, 120],
        [0, 0]
      ], RoadGrade.residential),
    ], 'junc_bent');
    expect(danglingNearJunction(edges), 0);
  });

  test('真断头：支路差 40m 远离主路 → 不凭空连线', () async {
    final edges = await exportEdges([
      mainRoad,
      roadM([
        [0, 120],
        [0, 40]
      ], RoadGrade.residential),
    ], 'junc_deadend');
    // 支路两条边线端点仍悬空（真断头），不应被拉去连主路
    expect(danglingNearJunction(edges), greaterThanOrEqualTo(2));
  });
}
