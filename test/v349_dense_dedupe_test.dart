// v3.49：密集区双源重复修复。
//
// 用户 2026-11-30 反馈（ovimap-mod）：密集区道路和矢量建筑轮廓
// 处理得很差，感觉有 2 个矢量数据源，老是有重复。
//
// 根因（只读诊断定位到函数）：
//   · 道路：fetchFor 图幅模式恒合并 Overpass/OSM + 内置路网，
//     旧去重 _hasCoincident 只比整条路首末端点。两源分段不同时
//     （短段压长路中段、长链压多条短段）端点永远对不上 → 双画。
//   · 建筑：旧去重要求顶点数差 ≤1，网络精细轮廓（8~12 点）与
//     内置粗矩形（4~5 点）画同一栋楼时顶点数差必然 >1 → 永不判重；
//     30m 质心抑制又清不掉密集区空隙里的粗矩形，两套精度交错。
//
// 本文件锁住三处新行为：道路全段重叠率、建筑跨精度判重、密集格抑制。

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/basemap.dart';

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

/// 矩形环（[[lat, lon], ...]，首尾闭合，共 5 点）。
List<List<double>> rect(double lat, double lon, double dLat, double dLon) => [
      [lat, lon],
      [lat, lon + dLon],
      [lat + dLat, lon + dLon],
      [lat + dLat, lon],
      [lat, lon],
    ];

/// L 形精细轮廓（9 点，bbox 与同尺寸矩形相同，面积约矩形的 3/4）。
List<List<double>> lShape(double lat, double lon, double dLat, double dLon) {
  final hm = dLat / 2, wm = dLon / 2;
  return [
    [lat, lon],
    [lat, lon + dLon],
    [lat + hm, lon + dLon],
    [lat + hm, lon + wm],
    [lat + dLat, lon + wm],
    [lat + dLat, lon],
    [lat, lon],
  ];
}

BuildingPoly bldAt(double lat, double lon, double sizeM) {
  final h = sizeM / 2;
  return BuildingPoly([
    rect(lat - h * _dLatPerM, lon - h * _dLonPerM, sizeM * _dLatPerM,
        sizeM * _dLonPerM)
  ], '');
}

void main() {
  group('v3.49 道路全段重叠率去重（分段不一致也能判重）', () {
    test('短段压在长路中段（端点对不上）→ 判重复', () {
      final existing = [eastRoad(_lat0, _lon0, 400, n: 9)];
      // 内置的同一条路只截了中段 100m，首末端点都在长路内部，
      // 旧端点判据必然漏判；整体北偏 5m（跨源偏差量级）。
      final candidate =
          eastRoad(_lat0 + 5 * _dLatPerM, _lon0 + 150 * _dLonPerM, 100, n: 3);
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, candidate),
          isTrue);
    });

    test('长链压过三条短段（反过来分段）→ 判重复', () {
      final existing = [
        eastRoad(_lat0, _lon0, 100, n: 3),
        eastRoad(_lat0, _lon0 + 100 * _dLonPerM, 100, n: 3),
        eastRoad(_lat0, _lon0 + 200 * _dLonPerM, 100, n: 3),
      ];
      final candidate =
          eastRoad(_lat0 + 4 * _dLatPerM, _lon0, 300, n: 7);
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, candidate),
          isTrue);
    });

    test('平行辅路相距 25m → 不判重', () {
      final existing = [eastRoad(_lat0, _lon0, 300, n: 7)];
      final candidate =
          eastRoad(_lat0 + 25 * _dLatPerM, _lon0, 300, n: 7);
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, candidate),
          isFalse);
    });

    test('只有三成长度贴近（支路探头）→ 不判重', () {
      final existing = [eastRoad(_lat0, _lon0, 100, n: 3)];
      // 候选 300m，只有前 100m 与已有路重合，其余伸出去
      final candidate = eastRoad(_lat0, _lon0, 300, n: 7);
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, candidate),
          isFalse);
    });

    test('垂直交叉路 → 不判重（方向不一致）', () {
      final existing = [eastRoad(_lat0, _lon0, 300, n: 7)];
      final crossing = RoadPoly(
        [
          [_lat0 - 100 * _dLatPerM, _lon0 + 150 * _dLonPerM],
          [_lat0 + 100 * _dLatPerM, _lon0 + 150 * _dLonPerM],
        ],
        RoadGrade.residential,
        '交叉路',
      );
      expect(BasemapFetcher.roadMostlyOverlapsFor(existing, crossing),
          isFalse);
    });

    test('已有路网为空 → 不判重', () {
      expect(
        BasemapFetcher.roadMostlyOverlapsFor(
            const <RoadPoly>[], eastRoad(_lat0, _lon0, 100)),
        isFalse,
      );
    });
  });

  group('v3.49 建筑跨精度判重（精细轮廓 vs 粗矩形同一栋楼）', () {
    test('L 形精细轮廓 vs 同 bbox 粗矩形 → 判重复', () {
      const dLat = 0.00040, dLon = 0.00048; // 约 44×45m
      final existing = <BuildingPoly>[
        BuildingPoly([lShape(_lat0, _lon0, dLat, dLon)], ''),
      ];
      // 内置粗版：同 bbox 的 4 点矩形，顶点数差 = 2（7 vs 5）
      final incoming = <List<List<double>>>[
        rect(_lat0, _lon0, dLat, dLon),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, isEmpty, reason: '跨精度同一栋楼应判为重复');
    });

    test('跨精度相邻建筑（bbox 并排）→ 保留', () {
      const dLat = 0.00020, dLon = 0.00024;
      final existing = <BuildingPoly>[
        BuildingPoly([lShape(_lat0, _lon0, dLat, dLon)], ''),
      ];
      final incoming = <List<List<double>>>[
        // 向东平移一个楼宽：是隔壁那栋，不是同一栋
        rect(_lat0, _lon0 + dLon, dLat, dLon),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, hasLength(1));
    });

    test('跨精度小附房（面积比 <0.5）→ 保留', () {
      final existing = <BuildingPoly>[
        BuildingPoly([lShape(_lat0, _lon0, 0.00040, 0.00048)], ''),
      ];
      final incoming = <List<List<double>>>[
        // 大楼一角的小房间，面积约 1/16
        rect(_lat0, _lon0, 0.00010, 0.00012),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, hasLength(1), reason: '面积差太多 = 不同要素');
    });
  });

  group('v3.49 密集格抑制（网络成片的格子不再补内置）', () {
    test('100m 格内已有 3 栋网络建筑 → 该格内置环丢弃，稀疏格保留', () {
      // 密集簇收紧到 10m 内：同一 100m 格的归属不依赖格边界的
      // 精确位置（格原点在 0°，经度格宽随 cos 微变会让远处边界
      // 漂移数十米，按格心对齐反而脆弱）。
      final baseLat = _lat0;
      final baseLon = _lon0;
      final existing = <BuildingPoly>[
        bldAt(baseLat, baseLon, 20),
        bldAt(baseLat + 5 * _dLatPerM, baseLon + 5 * _dLonPerM, 20),
        bldAt(baseLat + 10 * _dLatPerM, baseLon + 2 * _dLonPerM, 20),
        // 稀疏格：向东 300m 处只有 1 栋
        bldAt(baseLat, baseLon + 300 * _dLonPerM, 20),
      ];
      final incoming = <List<List<double>>>[
        // 密集簇内的内置环
        bldAt(baseLat + 8 * _dLatPerM, baseLon + 8 * _dLonPerM, 15).outer,
        // 稀疏格内的内置环
        bldAt(baseLat + 60 * _dLatPerM, baseLon + 300 * _dLonPerM, 15).outer,
        // 空格内的内置环
        bldAt(baseLat + 500 * _dLatPerM, baseLon + 500 * _dLonPerM, 15).outer,
      ];
      final kept =
          BasemapFetcher.suppressBundledInDenseCellsFor(existing, incoming);
      expect(kept, hasLength(2), reason: '密集格 1 个丢弃，稀疏/空格各保留 1 个');
    });

    test('没有网络建筑时全量保留（补白不失效）', () {
      final incoming = <List<List<double>>>[
        bldAt(_lat0, _lon0, 20).outer,
        bldAt(_lat0 + 50 * _dLatPerM, _lon0, 20).outer,
      ];
      expect(
        BasemapFetcher.suppressBundledInDenseCellsFor(
            const <BuildingPoly>[], incoming),
        hasLength(2),
      );
    });
  });
}
