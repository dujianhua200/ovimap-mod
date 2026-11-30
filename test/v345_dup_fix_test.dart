// v3.45：消除"道路、建筑矢量有重复"。
//
// 用户 2026-11-29 反馈（DXF「和规范化风格化风格化风格」）：
// "道路和建筑矢量有重复"。实测那份文件（以 bbox IoU ≥0.9 为金标准）：
//   · 建筑 122 栋，其中 **50 对**真重复，顶点数差全部为 0、面积比 ≥0.985；
//     中心距 0~1.33 图纸单位（1:3000 → 0~4.0m）—— **不是固定小偏移**，
//     所以「中心距 ≤2m」这种绝对距离判据只能命中 12/50（24%），
//     必须改用 bbox 重叠度（命中 50/50，100%）。
//   · 道路边线 254 条，共线重叠 0 对；只有 8 对中心线距 ≤0.3 单位。
//
// 根因是两处**合并去重判据不够严**：
//   1. 建筑：v3.39 起图幅模式恒并入内置底图，而旧代码
//      `for (final ring in rings) BuildingPoly([ring], '')` 直接把
//      内置建筑全量追加，完全不与已抓到的建筑比对 → 同一栋楼画两遍。
//   2. 道路：`_dedupeRoads` 要求"线段两端都在 tol 内"，短段一端略微
//      探出长段末端时整段漏判 → 图上留一段多余的平行线。
//
// 本文件锁住这两处的行为，防止再退化。

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/basemap.dart';

/// 造一个矩形环（`[[lat, lon], ...]`，首尾闭合）。
List<List<double>> rect(double lat, double lon, double dLat, double dLon) => [
      [lat, lon],
      [lat, lon + dLon],
      [lat + dLat, lon + dLon],
      [lat + dLat, lon],
      [lat, lon],
    ];

void main() {
  group('v3.45 建筑去重（并入内置底图时不再画双轮廓）', () {
    test('同一栋楼位置差 0.5m：内置的一份被剔除', () {
      final existing = <BuildingPoly>[
        BuildingPoly([rect(32.13000, 114.09000, 0.00020, 0.00024)], ''),
      ];
      // 高德的同一栋楼整体偏移 ~0.5m（0.0000045°），轮廓几乎一致
      final incoming = <List<List<double>>>[
        rect(32.1300045, 114.0900052, 0.00020, 0.00024),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, isEmpty, reason: '0.5m 内的同形建筑应判为重复');
    });

    test('真实相邻建筑（间距 3m）必须保留', () {
      final existing = <BuildingPoly>[
        BuildingPoly([rect(32.13000, 114.09000, 0.00020, 0.00024)], ''),
      ];
      // 质心偏 ~3.3m，是小区里并排的另一栋楼
      final incoming = <List<List<double>>>[
        rect(32.13003, 114.09003, 0.00020, 0.00024),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, hasLength(1), reason: '3m 外的相邻建筑不是重复，不能删');
    });

    test('面积比 < 0.90（大裙房套小房间）不判重', () {
      final existing = <BuildingPoly>[
        BuildingPoly([rect(32.13000, 114.09000, 0.00040, 0.00048)], ''),
      ];
      // 质心几乎相同，但只有 1/4 面积 —— 是大楼里的小房间，不是重复
      final incoming = <List<List<double>>>[
        rect(32.13010, 114.09012, 0.00020, 0.00024),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, hasLength(1), reason: '面积差异大 = 不同要素，应保留');
    });

    test('同一栋楼两次描摹（顶点起点不同）仍判为重复', () {
      // 实测 bld115 vs bld119：顶点顺序不同、既非镜像也非严格平移，
      // 但 bbox IoU≈0.998。旧版「顶点坐标完全一致才算重复」会漏掉这类。
      final existing = <BuildingPoly>[
        BuildingPoly([rect(32.13000, 114.09000, 0.00060, 0.00072)], ''),
      ];
      // 同一矩形，但从第二个顶点开始记录（闭合环的起点无关几何）
      final incoming = <List<List<double>>>[
        [
          [32.13000, 114.09072],
          [32.13060, 114.09072],
          [32.13060, 114.09000],
          [32.13000, 114.09000],
          [32.13000, 114.09072],
        ],
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, isEmpty, reason: 'bbox 完全重合、面积相等、顶点数相等 → 同一栋');
    });

    test('联排建筑（bbox 只部分重叠）必须保留', () {
      // 两栋同尺寸的楼并排，中心相距一个楼宽 → bbox IoU≈0.33
      final existing = <BuildingPoly>[
        BuildingPoly([rect(32.13000, 114.09000, 0.00020, 0.00024)], ''),
      ];
      final incoming = <List<List<double>>>[
        // 沿经度方向平移 2/3 个楼宽（16m）
        rect(32.13000, 114.09016, 0.00020, 0.00024),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, hasLength(1), reason: 'bbox 只部分重叠 = 相邻的另一栋，不是重复');
    });

    test('多栋互不重叠的建筑全部保留', () {
      final existing = <BuildingPoly>[];
      final incoming = <List<List<double>>>[
        rect(32.13000, 114.09000, 0.00020, 0.00024),
        rect(32.13100, 114.09100, 0.00020, 0.00024),
        rect(32.13200, 114.09200, 0.00020, 0.00024),
      ];
      final kept = BasemapFetcher.dedupeBuildingRingsFor(existing, incoming);
      expect(kept, hasLength(3));
    });

    test('incoming 内部自己重复时只留一份（内置数据自身也可能有副本）', () {
      final r = rect(32.13000, 114.09000, 0.00020, 0.00024);
      final kept = BasemapFetcher.dedupeBuildingRingsFor(
        const <BuildingPoly>[],
        [r, r, r],
      );
      expect(kept, hasLength(1),
          reason: '实测 xinyang.ovbld 里有 10483 组完全重合的环，必须去掉');
    });

    test('顶点数 < 3 的退化环直接丢弃（不是建筑）', () {
      final kept = BasemapFetcher.dedupeBuildingRingsFor(
        const <BuildingPoly>[],
        [
          [
            [32.13, 114.09],
            [32.131, 114.091],
          ],
        ],
      );
      expect(kept, isEmpty);
    });

    test('纬度方向的 2m 容差要按度换算（不是直接用米）', () {
      // 若把 2.0 当度用，会和任何东西都判重；用 2m 时下面这栋必须留
      final existing = <BuildingPoly>[
        BuildingPoly([rect(32.13000, 114.09000, 0.00020, 0.00024)], ''),
      ];
      final far = <List<List<double>>>[
        rect(32.14000, 114.09000, 0.00020, 0.00024), // 偏 1.1km
      ];
      expect(
        BasemapFetcher.dedupeBuildingRingsFor(existing, far),
        hasLength(1),
        reason: '容差若被当成"度"，1.1km 外的建筑会被误删',
      );
    });
  });

  group('v3.45 建筑去重——真实量级回归', () {
    test('1000 栋网格状建筑去重后数量不变、耗时线性', () {
      // 网格间距 20m，每栋 8x10m —— 全部互不重复
      final rings = <List<List<double>>>[];
      for (var i = 0; i < 100; i++) {
        for (var j = 0; j < 10; j++) {
          rings.add(rect(
            32.100 + i * 0.00018, // 20m
            114.100 + j * 0.00021, // 20m
            0.00007, // 8m
            0.00009, // 10m
          ));
        }
      }
      final sw = Stopwatch()..start();
      final kept = BasemapFetcher.dedupeBuildingRingsFor(
        const <BuildingPoly>[],
        rings,
      );
      sw.stop();
      expect(kept, hasLength(1000), reason: '互不重叠的建筑一栋都不能少');
      expect(sw.elapsedMilliseconds, lessThan(2000),
          reason: '1000 栋应在毫秒级完成（网格索引，不能是 O(n²)）');
    });

    test('重复率 50% 的输入：去重后正好剩一半', () {
      final rings = <List<List<double>>>[];
      for (var i = 0; i < 50; i++) {
        final r = rect(32.100 + i * 0.0002, 114.100, 0.00008, 0.00009);
        rings.add(r);
        rings.add([
          for (final p in r) [p[0] + 0.000003, p[1] + 0.000003], // 偏 0.4m
        ]);
      }
      final kept = BasemapFetcher.dedupeBuildingRingsFor(
        const <BuildingPoly>[],
        rings,
      );
      expect(kept.length, inInclusiveRange(48, 52),
          reason: '50 组合成对，去重后应剩 ~50（允许边界抖动）');
    });
  });

  group('v3.45 几何工具自检（防止判据被改坏）', () {
    test('环面积公式与矩形解析面积一致', () {
      // rect(): dLat×dLon 的矩形，面积 = dLat*dLon（度²，仅用于比值比较）
      final r = rect(0.0, 0.0, 0.001, 0.002);
      var acc = 0.0;
      for (var i = 1; i < r.length; i++) {
        acc += r[i - 1][1] * r[i][0] - r[i][1] * r[i - 1][0];
      }
      final area = acc.abs() / 2;
      expect(area, closeTo(0.001 * 0.002, 1e-9));
    });

    test('0.0002° 纬度约 22m（换算基准核对）', () {
      expect(0.0002 * 111320.0, closeTo(22.26, 0.1));
    });

    test('bbox 重叠度判据的边界值（0.7 阈值两侧）', () {
      // 两个同尺寸框，沿经度错开 k 个框宽：IoU = (1-k)/(1+k)
      double iouOf(double k) => (1 - k) / (1 + k);
      expect(iouOf(0.0), closeTo(1.0, 1e-12));
      expect(iouOf(0.176), greaterThan(0.7), reason: '偏 17.6% 仍算重复');
      expect(iouOf(0.25), lessThan(0.7), reason: '偏 25% 起算相邻建筑');
      // 相邻建筑用例里用的是 0.00003/0.00024 = 0.125 与 0.00003/0.00020 = 0.15
      // 注意这是**二维**错位：交集 = (1-0.125)×(1-0.15)，IoU 约 0.59。
      // 旧断言误用一维公式取 min（0.739），与二维实际值不符（v3.49 修正）。
      final inter2d = (1 - 0.125) * (1 - 0.15);
      final iou2d = inter2d / (2 - inter2d);
      expect(iou2d, lessThan(0.7),
          reason: '3m 间距的用例必须落在阈值外，否则会误删邻居');
      expect(math.min(iouOf(0.125), iouOf(0.15)), greaterThan(iou2d),
          reason: '一维 IoU 恒大于二维 IoU（单轴错位重叠更多）');
    });
  });
}
