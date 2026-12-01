// v3.51：道路/建筑图面清理（用户 2026-12-01 发来 4444.dxf 反馈
// "道路和建筑矢量还是不干净，有多余的"）。
//
// 4444.dxf 实测（与 98989 基线对比）：
//   · 主干道（信茶大道）画出 4 条边线：两个数据源的中心线偏
//     约 10m、等级还不同（trunk 宽带 + primary 窄带），DXF 阶
//     段去重容差只有 0.6 图纸单位（≈1.8m），压不住；
//   · 路口边线交叉 271 对（近垂直）：路口修剪的胶囊半径取
//     0.95·halfW，路口四角的交叉点恰好在两条胶囊之外，
//     两条边线在角上互相穿过去；
//   · 19 栋建筑被道路边线真正穿入内部：建筑夹在两条内部路
//     之间、边线沿建筑立面走，推离（整栋平移）救不了。
//
// 本文件先锁住三处期望行为（修复前应失败、修复后通过）：
//   1. 同向平行、路面带大面积重叠的两条路只画一条带；
//   2. 十字路口边线互不穿透；
//   3. 道路边线不穿入建筑内部（建筑遮挡边线）。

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

const double _dLatPerM = 1.0 / 110540.0;
const double _dLonPerM = 1.0 / (111320.0 * 0.8462);

void main() {
  late Directory tmp;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = Directory.systemTemp.createTempSync('ov_v351');
    LabelStore.instance.setBaseDirForTest(tmp);
    AppPaths.setBaseForTest(tmp);
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });

  tearDown(() => AppPaths.clearForTest());

  List<MapLabel> route() => [
        for (var i = 0; i < 8; i++)
          MapLabel(
            typeId: 'gl003', seq: i + 1,
            lat: 32.140 + i * 0.0005,
            lon: 114.085,
            lineGroupId: 'g', name: 'P${i + 1}', distanceM: 55,
          ),
      ];

  BasemapData bm(List<RoadPoly> roads, List<BuildingPoly> blds) => BasemapData(
        roads: roads,
        buildings: blds,
        places: const [],
        report: const BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, source: 'test'),
          buildings: DatasetReport(FetchState.ok, source: 'test'),
          places: DatasetReport(FetchState.ok, source: 'test'),
          extras: DatasetReport(FetchState.ok, source: 'test'),
        ),
      );

  Future<String> exportDxf(BasemapData data, String name,
      {double widthScale = 1.0}) async {
    final r = await DxfExporter.export(
      name: name,
      labels: route(), version: DxfVersion.r12,
      fixedScale: 3000,
      basemap: data, includeSurroundings: true, rangeM: 500,
      clipInjectedBasemap: false,
      showLegend: false, showTitleBlock: false, showNorthArrow: false,
      roadStyle: RoadStyle.hollow,
      roadWidthScale: widthScale,
    );
    return latin1.decode(r.file.readAsBytesSync());
  }

  /// 解析某图层全部折线的顶点序列（R12 POLYLINE/VERTEX）。
  List<List<List<double>>> polysOf(String txt, String layer) {
    final out = <List<List<double>>>[];
    final entRe = RegExp('0\nPOLYLINE\n8\n$layer\n66\n1\n');
    for (final m in entRe.allMatches(txt)) {
      final end = txt.indexOf('0\nSEQEND', m.end);
      final body = txt.substring(m.end, end < 0 ? txt.length : end);
      final pts = <List<double>>[];
      for (final vm
          in RegExp(r'0\nVERTEX\n8\n[^\n]*\n10\n([-\d.]+)\n20\n([-\d.]+)')
              .allMatches(body)) {
        pts.add([double.parse(vm.group(1)!), double.parse(vm.group(2)!)]);
      }
      if (pts.length >= 2) out.add(pts);
    }
    return out;
  }

  double pathLen(List<List<double>> p) {
    var s = 0.0;
    for (var i = 1; i < p.length; i++) {
      s += math.sqrt(math.pow(p[i][0] - p[i - 1][0], 2) +
          math.pow(p[i][1] - p[i - 1][1], 2));
    }
    return s;
  }

  /// 两线段是否在内部相交（proper intersection，端点相接不算）。
  bool segCross(List<double> a, List<double> b, List<double> c,
      List<double> d) {
    double cross(List<double> o, List<double> p, List<double> q) =>
        (p[0] - o[0]) * (q[1] - o[1]) - (p[1] - o[1]) * (q[0] - o[0]);
    final d1 = cross(c, d, a), d2 = cross(c, d, b);
    final d3 = cross(a, b, c), d4 = cross(a, b, d);
    return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) &&
        ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0));
  }

  bool pointInRing(List<double> pt, List<List<double>> ring) {
    var inside = false;
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      final xi = ring[i][0], yi = ring[i][1];
      final xj = ring[j][0], yj = ring[j][1];
      if (((yi > pt[1]) != (yj > pt[1])) &&
          (pt[0] < (xj - xi) * (pt[1] - yi) / ((yj - yi) + 1e-15) + xi)) {
        inside = !inside;
      }
    }
    return inside;
  }

  test('同向平行重叠带（双源主干道）只画一条带', () async {
    // 两条东西向路，中心线相距 10m，等级 trunk / primary（带宽不同）
    final latA = 32.1430;
    final latB = latA + 10 * _dLatPerM;
    RoadPoly ew(double lat, RoadGrade g) => RoadPoly(
          [
            [lat, 114.080],
            [lat, 114.090],
          ],
          g,
          '信茶大道',
        );
    final t = await exportDxf(
        bm([ew(latA, RoadGrade.trunk), ew(latB, RoadGrade.primary)], const []),
        'v351_dup');
    final edges = polysOf(t, 'DaoLuBian');
    final totalLen = edges.fold(0.0, (s, p) => s + pathLen(p));
    // 单条路长约 940m → 图纸单位约 313；一条带 = 2 条边线 ≈ 626。
    // 双带会接近 1250。用总长判定（容忍路口修剪的少量损耗）。
    // ignore: avoid_print
    print('边线 ${edges.length} 条，总长 ${totalLen.toStringAsFixed(0)}');
    expect(totalLen, lessThan(800),
        reason: '两条路面带大面积重叠的平行路应只画一条带（2 条边线）');
  });

  test('渐近双源路（西端偏 14m、东端偏 10m）+ 路宽放大也不出四线', () async {
    // 4444.dxf 实测形态：两条中心线西端相距约 13.5m、东端约 10m，
    // 且用户把路宽放大（边线间距实测约 3 图纸单位）。
    final latA = 32.1430;
    final roadA = RoadPoly(
      [
        [latA, 114.080],
        [latA, 114.090],
      ],
      RoadGrade.trunk,
      '信茶大道',
    );
    final roadB = RoadPoly(
      [
        [latA + 14 * _dLatPerM, 114.080],
        [latA + 10 * _dLatPerM, 114.090],
      ],
      RoadGrade.primary,
      '信茶大道',
    );
    final t = await exportDxf(bm([roadA, roadB], const []), 'v351_dup2',
        widthScale: 1.7);
    final edges = polysOf(t, 'DaoLuBian');
    final totalLen = edges.fold(0.0, (s, p) => s + pathLen(p));
    // ignore: avoid_print
    print('边线 ${edges.length} 条，总长 ${totalLen.toStringAsFixed(0)}');
    expect(totalLen, lessThan(800),
        reason: '渐近重叠的双源路应只画一条带，不应出现四条边线');
  });

  test('十字路口边线互不穿透', () async {
    final ew = RoadPoly(
      [
        [32.1430, 114.080],
        [32.1430, 114.090],
      ],
      RoadGrade.secondary,
      '东西路',
    );
    final ns = RoadPoly(
      [
        [32.1380, 114.085],
        [32.1480, 114.085],
      ],
      RoadGrade.secondary,
      '南北路',
    );
    final t = await exportDxf(bm([ew, ns], const []), 'v351_junction');
    final edges = polysOf(t, 'DaoLuBian');
    var crosses = 0;
    for (var i = 0; i < edges.length; i++) {
      for (var j = i + 1; j < edges.length; j++) {
        for (var a = 1; a < edges[i].length; a++) {
          for (var b = 1; b < edges[j].length; b++) {
            if (segCross(edges[i][a - 1], edges[i][a], edges[j][b - 1],
                edges[j][b])) {
              crosses++;
            }
          }
        }
      }
    }
    // ignore: avoid_print
    print('路口边线交叉对: $crosses');
    expect(crosses, 0, reason: '路口四角边线不应互相穿过去');
  });

  test('道路边线不穿入建筑内部', () async {
    // 东西向路，建筑压在路北侧边线上（建筑南墙在路面带内）
    final road = RoadPoly(
      [
        [32.1430, 114.080],
        [32.1430, 114.090],
      ],
      RoadGrade.residential,
      '测试路',
    );
    // 建筑：中心在路中心线以北 4m，30×12m，南墙进入路面带
    final cLat = 32.1430 + 4 * _dLatPerM;
    final cLon = 114.085;
    final ring = <List<double>>[
      [cLat - 6 * _dLatPerM, cLon - 15 * _dLonPerM],
      [cLat - 6 * _dLatPerM, cLon + 15 * _dLonPerM],
      [cLat + 6 * _dLatPerM, cLon + 15 * _dLonPerM],
      [cLat + 6 * _dLatPerM, cLon - 15 * _dLonPerM],
      [cLat - 6 * _dLatPerM, cLon - 15 * _dLonPerM],
    ];
    final t = await exportDxf(
        bm([road], [BuildingPoly([ring], '')]), 'v351_bldclip');
    final edges = polysOf(t, 'DaoLuBian');
    final blds = polysOf(t, 'JianZhu');
    expect(blds, isNotEmpty, reason: '建筑应被画出');
    final bRing = blds.first;
    var insideSegs = 0;
    for (final e in edges) {
      for (var k = 1; k < e.length; k++) {
        final mid = [(e[k - 1][0] + e[k][0]) / 2, (e[k - 1][1] + e[k][1]) / 2];
        if (pointInRing(mid, bRing)) insideSegs++;
      }
    }
    // ignore: avoid_print
    print('落在建筑内部的边线段: $insideSegs');
    expect(insideSegs, 0, reason: '边线进入建筑内部的部分应被裁掉');
  });
}
