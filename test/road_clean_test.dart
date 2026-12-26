// 道路边线清理（889898989898.dxf 实测：215 条边线交叉24/碎段34/
// 尖刺6，中部双源错位成束）。锁：错位折叠、双幅保护、交叉残线、
// 碎段、尖刺。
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
  int crossings(List<List<List<double>>> edges) {
    var n = 0;
    for (var i = 0; i < edges.length; i++) {
      for (var j = i + 1; j < edges.length; j++) {
        for (var a = 1; a < edges[i].length; a++) {
          for (var b = 1; b < edges[j].length; b++) {
            final p = edges[i][a - 1], q = edges[i][a];
            final r = edges[j][b - 1], s = edges[j][b];
            final rx = q[0] - p[0], ry = q[1] - p[1];
            final sx = s[0] - r[0], sy = s[1] - r[1];
            final den = rx * sy - ry * sx;
            if (den.abs() < 1e-12) continue;
            final t = ((r[0] - p[0]) * sy - (r[1] - p[1]) * sx) / den;
            final u = ((r[0] - p[0]) * ry - (r[1] - p[1]) * rx) / den;
            if (t > 0.01 && t < 0.99 && u > 0.01 && u < 0.99) n++;
          }
        }
      }
    }
    return n;
  }

  test('双源错位同路（中心距13m）→ 折叠为外侧2条边线', () async {
    final edges = await exportEdges([
      roadM([[-150, -6.5], [150, -6.5]], RoadGrade.secondary),
      roadM([[-150, 6.5], [150, 6.5]], RoadGrade.secondary),
    ], 'dup_offset');
    expect(edges.length, 2);
  });

  test('双幅 trunk（中央分隔带）→ 4条边线全保留', () async {
    final edges = await exportEdges([
      roadM([[-150, -6.5], [150, -6.5]], RoadGrade.trunk),
      roadM([[-150, 6.5], [150, 6.5]], RoadGrade.trunk),
    ], 'dual_trunk');
    expect(edges.length, 4);
  });

  test('交叉残线：支路穿主路短尾巴不留交叉', () async {
    final edges = await exportEdges([
      roadM([[-150, 0], [150, 0]], RoadGrade.primary),
      roadM([[0, -80], [0, 10]], RoadGrade.secondary),
    ], 'cross_stub');
    expect(crossings(edges), 0);
  });

  test('孤立短碎段路 → 边线被清理', () async {
    final edges = await exportEdges([
      roadM([[-150, 0], [150, 0]], RoadGrade.primary),
      roadM([[60, 80], [66, 80]], RoadGrade.service),
    ], 'fragment');
    expect(edges.length, 2);
  });

  test('尖刺回折路 → 导出边线无回折尖刺', () async {
    final edges = await exportEdges([
      roadM([[-150, 0], [0, 0], [6, 4], [1, 1], [150, 0]],
          RoadGrade.secondary),
    ], 'spike');
    var spikes = 0;
    for (final e in edges) {
      for (var k = 1; k < e.length - 1; k++) {
        final v1x = e[k][0] - e[k - 1][0], v1y = e[k][1] - e[k - 1][1];
        final v2x = e[k + 1][0] - e[k][0], v2y = e[k + 1][1] - e[k][1];
        final l1 = math.sqrt(v1x * v1x + v1y * v1y);
        final l2 = math.sqrt(v2x * v2x + v2y * v2y);
        if (l1 < 0.2 || l2 < 0.2) continue;
        if ((v1x * v2x + v1y * v2y) / (l1 * l2) < -0.8 &&
            math.min(l1, l2) < 6) {
          spikes++;
        }
      }
    }
    expect(spikes, 0);
    expect(edges.length, 2);
  });
}
