// v3.52：双源游走偏移去重 + 端点延伸接路（6666666.dxf 实测修复）。
//
// 用户 2026-12-01 发来 6666666.dxf（v3.51 导出）反馈"还是有
// 重复的图源、道路老是有缺口"。全量实测结论：
//   · 信茶大道东段同一条车行道被双源各画一遍（横断面 4 带），
//     两带中心距 9~16m 沿路游走；basemap 合并去重 12m 单档
//     只能罩住约一半长度（重叠率够不到 70%），DXF 阶段
//     0.7×半宽和（≈2.9 单位）也够不着 3.1~5.5 单位的偏移。
//   · 146 个悬空端点：支路端点挂在被去重删掉的内置路中心线
//     上，与保留路错开 6~13.5m，边线差一截够不着。
//
// 本文件锁住三处新行为：
//   1. basemap 两级容差去重（12m≥70%，或 20m≥85% 且 12m≥40%）；
//   2. 合并后**端点延伸接路**（15m 内、方向指向异路才延）；
//   3. DXF 去重系数 1.0 时 19m 中心距的真双幅路不误并。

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

/// 东向直路：起点 (lat, lon)，向东 [lenM] 米，[n] 个点。
RoadPoly eastRoad(double lat, double lon, double lenM, {int n = 5}) {
  return RoadPoly(
    [
      for (var i = 0; i < n; i++) [lat, lon + lenM * _dLonPerM * i / (n - 1)],
    ],
    RoadGrade.residential,
    '测试路',
  );
}

void main() {
  group('v3.52 两级容差去重（游走偏移双源带）', () {
    // 候选路 400m、9 个点（每 50m 一个），北偏量逐点游走
    // 10→11→14→16→15→12→10→11→10m（6666666 实测形态）：
    // 12m 内采样约 53%（够不到旧 70% 门槛）、20m 内 100%。
    RoadPoly wandering() {
      const offs = [10.0, 11.0, 14.0, 16.0, 15.0, 12.0, 10.0, 11.0, 10.0];
      return RoadPoly(
        [
          for (var i = 0; i < offs.length; i++)
            [
              _lat0 + offs[i] * _dLatPerM,
              _lon0 + 50.0 * i * _dLonPerM,
            ],
        ],
        RoadGrade.residential,
        '游走重复路',
      );
    }

    test('9~16m 游走偏移重复路 → 两级判据丢弃', () {
      final existing = [eastRoad(_lat0, _lon0, 400, n: 9)];
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, wandering()),
          isTrue,
          reason: '20m 重叠率 100% 且 12m 约 53%（≥40%）应判重复');
    });

    test('同一条游走路关掉远档（旧单档口径）→ 漏判，证明新判据在起作用', () {
      final existing = [eastRoad(_lat0, _lon0, 400, n: 9)];
      expect(
        BasemapFetcher.roadMostlyOverlapsFor(existing, wandering(),
            farThreshold: 2.0),
        isFalse,
        reason: '12m 重叠率约 53% < 70%，旧口径必然漏判',
      );
    });

    test('恒定 18m 平行辅路 → 保留（12m 重叠率为 0，过不了 40% 闸）', () {
      final existing = [eastRoad(_lat0, _lon0, 400, n: 9)];
      final candidate = eastRoad(_lat0 + 18 * _dLatPerM, _lon0, 400, n: 9);
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, candidate),
          isFalse);
      // 把 40% 闸降到 0 就会误杀——证明保留靠的是这道闸
      expect(
        BasemapFetcher.roadMostlyOverlapsFor(existing, candidate,
            farNearMin: 0.0),
        isTrue,
      );
    });
  });

  group('v3.52 端点延伸接路（支路差一截）', () {
    final mainRoad = eastRoad(_lat0, _lon0, 300, n: 4);
    final midLon = _lon0 + 150 * _dLonPerM;

    test('支路端点差 10m 且指向主路 → 延长接上（末端）', () {
      // 南北向支路：自南向北，北端停在主路中心线以南 10m
      final side = RoadPoly(
        [
          [_lat0 - 110 * _dLatPerM, midLon],
          [_lat0 - 60 * _dLatPerM, midLon],
          [_lat0 - 10 * _dLatPerM, midLon],
        ],
        RoadGrade.residential,
        '支路',
      );
      final out = BasemapFetcher.extendRoadEndsFor([mainRoad, side]);
      final s = out[1];
      expect(s.pts, hasLength(4), reason: '北端应追加一个投影点');
      final lastLatM = (s.pts.last[0] - _lat0) / _dLatPerM;
      expect(lastLatM.abs(), lessThan(0.5),
          reason: '延长点应落在主路中心线上');
      // 主路本身不动（端点离支路远，无可延）
      expect(out[0].pts, hasLength(mainRoad.pts.length));
    });

    test('支路首端差 10m 且指向主路 → 延长接上（首端）', () {
      // 点序反过来：首点是靠近主路的那端
      final side = RoadPoly(
        [
          [_lat0 - 10 * _dLatPerM, midLon],
          [_lat0 - 60 * _dLatPerM, midLon],
          [_lat0 - 110 * _dLatPerM, midLon],
        ],
        RoadGrade.residential,
        '支路',
      );
      final out = BasemapFetcher.extendRoadEndsFor([mainRoad, side]);
      final s = out[1];
      expect(s.pts, hasLength(4));
      final firstLatM = (s.pts.first[0] - _lat0) / _dLatPerM;
      expect(firstLatM.abs(), lessThan(0.5));
    });

    test('方向不指向异路的真断头 → 不延伸', () {
      // 与主路平行、南侧 10m 的东西向路：两端外延方向为东/西，
      // 主路在正北，夹角 90° > 35°，方向闸挡住
      final parallel = eastRoad(_lat0 - 10 * _dLatPerM, _lon0, 300, n: 4);
      final out = BasemapFetcher.extendRoadEndsFor([mainRoad, parallel]);
      expect(out[1].pts, hasLength(parallel.pts.length),
          reason: '平行路端点不应被横向拽到主路上');
      expect(out[1].pts.first, parallel.pts.first);
      expect(out[1].pts.last, parallel.pts.last);
    });

    test('斜向 45° 探头（夹角 >35°）→ 不延伸', () {
      // 支路北端距主路 10m，但末段走向为西南→东北 45°，
      // 外延方向与"指向主路的正北"夹角 45°，超限不延
      final diag = RoadPoly(
        [
          [_lat0 - 110 * _dLatPerM, midLon - 100 * _dLonPerM],
          [_lat0 - 60 * _dLatPerM, midLon - 50 * _dLonPerM],
          [_lat0 - 10 * _dLatPerM, midLon],
        ],
        RoadGrade.residential,
        '斜支路',
      );
      final out = BasemapFetcher.extendRoadEndsFor([mainRoad, diag]);
      expect(out[1].pts, hasLength(3), reason: '夹角 45° 超 35° 上限，不应延伸');
    });

    test('已接上的 T 型路口端点（距异路 0m）→ 不动', () {
      final side = RoadPoly(
        [
          [_lat0 - 100 * _dLatPerM, midLon],
          [_lat0, midLon], // 北端正落在主路中心线上
        ],
        RoadGrade.residential,
        '已接支路',
      );
      final out = BasemapFetcher.extendRoadEndsFor([mainRoad, side]);
      expect(out[1].pts, hasLength(2));
    });

    test('单条路（无异路可接）→ 原样返回', () {
      final out = BasemapFetcher.extendRoadEndsFor([mainRoad]);
      expect(out, hasLength(1));
      expect(out.first.pts, hasLength(mainRoad.pts.length));
    });
  });

  group('v3.52 DXF 去重系数 1.0（真双幅路不误并）', () {
    late Directory tmp;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      tmp = Directory.systemTemp.createTempSync('ov_v352');
      LabelStore.instance.setBaseDirForTest(tmp);
      AppPaths.setBaseForTest(tmp);
      LabelType.installCatalog(SymbolCatalog.fromTextSync(
          File('assets/dxf/lispblock.dxf').readAsStringSync()));
    });

    tearDown(() => AppPaths.clearForTest());

    test('中心距 19m 的双幅 trunk 路 → 两条带都画', () async {
      // 19m = 6.33 图纸单位；trunk 半宽和 = 4.5，系数 1.0 时
      // hitTol = 4.5 < 6.33，采样点够不着对方中心线，不判重。
      final latA = 32.1430;
      final latB = latA + 19 * _dLatPerM;
      RoadPoly ew(double lat) => RoadPoly(
            [
              [lat, 114.080],
              [lat, 114.090],
            ],
            RoadGrade.trunk,
            '双幅大道',
          );
      final data = BasemapData(
        roads: [ew(latA), ew(latB)],
        buildings: const [],
        places: const [],
        report: const BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, source: 'test'),
          buildings: DatasetReport(FetchState.ok, source: 'test'),
          places: DatasetReport(FetchState.ok, source: 'test'),
          extras: DatasetReport(FetchState.ok, source: 'test'),
        ),
      );
      final labels = [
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
      final r = await DxfExporter.export(
        name: 'v352_dual',
        labels: labels,
        version: DxfVersion.r12,
        fixedScale: 3000,
        basemap: data,
        includeSurroundings: true,
        rangeM: 500,
        clipInjectedBasemap: false,
        showLegend: false,
        showTitleBlock: false,
        showNorthArrow: false,
        roadStyle: RoadStyle.hollow,
        // 本用例锁定“中心线去重不得误并真双幅”；内侧边线简化由
        // v363_dual_carriageway_edges_test.dart 单独验证。
        mergeDualCarriageways: false,
      );
      final txt = latin1.decode(r.file.readAsBytesSync());
      // 解析 DaoLuBian 全部折线并量总长（口径同 v351）
      var totalLen = 0.0;
      var edgeCount = 0;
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
        if (pts.length < 2) continue;
        edgeCount++;
        for (var i = 1; i < pts.length; i++) {
          totalLen += math.sqrt(math.pow(pts[i][0] - pts[i - 1][0], 2) +
              math.pow(pts[i][1] - pts[i - 1][1], 2));
        }
      }
      // ignore: avoid_print
      print('双幅路边线 $edgeCount 条，总长 ${totalLen.toStringAsFixed(0)}');
      // 单带 ≈ 2×314 = 628；双带 ≈ 1256。>1000 证明两条带都在
      expect(totalLen, greaterThan(1000),
          reason: '19m 中心距的真双幅路不应被系数 1.0 误并成一条带');
    });
  });
}
