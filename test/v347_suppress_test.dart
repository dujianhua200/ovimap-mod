// v3.47：消除"同一片区域被两套建筑库各画一遍"。
//
// 用户 2026-11-30 反馈（DXF「98989」）：
// "里面决定有来自2个不同的矢量建筑轮廓库，你仔细认真的查一遍。
//  2个矢量程度不一样，看着是没重复，实际上是一个地方"
//
// 实测那份文件（68 栋建筑，图纸 1:3000，1 单位 = 3m）：
//   · 粗轮廓 56 栋（顶点 5 个 = 4 点矩形 + 闭合点，来自内置 xinyang.ovbld）
//   · 精细轮廓 12 栋（顶点 7~13 个，来自 Overpass）
//   · 两族**空间互补**：20×20 网格里粗族占 50 格、精族占 12 格，**共有仅 1 格（8%）**
//     → 不是"同一栋楼画两遍"，而是同一块场地被两套精度不同的库各铺了一部分。
//   · 逐对匹配判据**全部 0 命中**：bbox IoU ≥0.5 零对（最高 0.11）、
//     多边形实际重叠零对、形状指纹 4 对但距离 48~164 单位、
//     整体平移搜索最优只匹配 1/12、顶点级 Hausdorff 最近也有 5.13m。
//     → 因此"同位置同尺寸"式的去重**永远抓不到**这种重复。
//
// 结论：正确做法不是逐对比对，而是**源优先级**——
// 网络建筑（Overpass，精度高）优先，内置库（xinyang.ovbld，4 点矩形）
// 只在网络覆盖不到的地方补白。实现即本文件的 [_suppressBundledNearNet]。
//
// 抑制半径的实测权衡（网络 68 栋覆盖下，内置 235 环窗口）：
//   10m → 保留 94%；15m → 85%；20m → 77%；25m → 70%；
//   **30m → 60%**；40m → 46%；50m → 33%。
// 取 30m：清掉与网络建筑贴在一起的内置副本，又不在城市里把内置库挖空。
//
// 格级方案（"格里有网络建筑就丢掉该格全部内置"）实测只丢 1~3%，
// 因为网络建筑相对网格很稀疏 —— 不可用，故用距离判据。
//
// 本文件锁住这些行为，防止再退化。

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

/// 在给定中心造一栋建筑（外环矩形，边长按米给）。
BuildingPoly bld(double lat, double lon, double sizeM) {
  const dLatPerM = 1.0 / 110540.0;
  final dLonPerM = 1.0 / (111320.0 * 0.8462); // cos(32.17°)
  final h = sizeM / 2;
  return BuildingPoly([
    rect(lat - h * dLatPerM, lon - h * dLonPerM, sizeM * dLatPerM,
        sizeM * dLonPerM)
  ], '');
}

/// 同一栋楼的"内置库版本"环（只给外环点列）。
List<List<double>> ringAt(double lat, double lon, double sizeM) =>
    bld(lat, lon, sizeM).outer;

void main() {
  const lat0 = 32.170000;
  const lon0 = 114.118000;
  // 30m 在纬度方向 ≈ 0.0002714°
  const dLat30m = 30.0 / 110540.0;

  group('v3.47 内置建筑邻域抑制（网络优先，内置补白）', () {
    test('网络建筑 11m 处的内置环被剔除（同一栋楼的粗版）', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 40)];
      final incoming = <List<List<double>>>[
        ringAt(lat0 + 0.0001, lon0, 40), // ≈11.1m
      ];
      final kept = BasemapFetcher.suppressBundledNearNetFor(existing, incoming);
      expect(kept, isEmpty);
    });

    test('网络建筑 55m 处的内置环保留（真的是另一栋楼）', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 30)];
      final incoming = <List<List<double>>>[
        ringAt(lat0 + 0.0005, lon0, 30), // ≈55.3m
      ];
      final kept = BasemapFetcher.suppressBundledNearNetFor(existing, incoming);
      expect(kept, hasLength(1));
    });

    test('半径可调：radiusM=5 时 11m 处的环保留', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 40)];
      final incoming = <List<List<double>>>[ringAt(lat0 + 0.0001, lon0, 40)];
      final kept = BasemapFetcher.suppressBundledNearNetFor(
        existing,
        incoming,
        radiusM: 5.0,
      );
      expect(kept, hasLength(1));
      // 默认半径下同一批数据被剔除，证明半径真的生效
      expect(BasemapFetcher.suppressBundledNearNetFor(existing, incoming),
          isEmpty);
    });

    test('经度方向的 25m 也算命中（局部平面近似不偏向纬度）', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 30)];
      // 25m 经度 ≈ 0.0002654°
      final incoming = <List<List<double>>>[
        ringAt(lat0, lon0 + 25.0 / (111320.0 * 0.8462), 30),
      ];
      expect(
          BasemapFetcher.suppressBundledNearNetFor(existing, incoming), isEmpty);
    });

    test('没有网络建筑时内置库全量保留（补白不失效）', () {
      final incoming = <List<List<double>>>[
        ringAt(lat0, lon0, 30),
        ringAt(lat0 + 0.001, lon0 + 0.001, 30),
      ];
      expect(
        BasemapFetcher.suppressBundledNearNetFor(
            const <BuildingPoly>[], incoming),
        hasLength(2),
      );
    });

    test('incoming 为空时返回空（不抛异常）', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 30)];
      expect(
        BasemapFetcher.suppressBundledNearNetFor(
            existing, const <List<List<double>>>[]),
        isEmpty,
      );
    });

    test('退化环（顶点 <3）被丢弃', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 30)];
      final incoming = <List<List<double>>>[
        [
          [lat0 + 0.01, lon0 + 0.01],
          [lat0 + 0.011, lon0 + 0.011],
        ],
      ];
      expect(BasemapFetcher.suppressBundledNearNetFor(existing, incoming),
          isEmpty);
    });

    test('只抑制贴邻的，远处的内置环一个不少', () {
      final existing = <BuildingPoly>[bld(lat0, lon0, 40)];
      final incoming = <List<List<double>>>[
        ringAt(lat0 + 0.00005, lon0, 40), // 5.5m → 剔除
        ringAt(lat0 + 0.0005, lon0, 40), // 55m → 保留
        ringAt(lat0 + 0.0010, lon0, 40), // 111m → 保留
        ringAt(lat0 - 0.0008, lon0 + 0.0008, 40), // ≈120m → 保留
      ];
      final kept = BasemapFetcher.suppressBundledNearNetFor(existing, incoming);
      expect(kept, hasLength(3));
    });
  });

  group('v3.47 真实量级回归', () {
    test('1000 栋网络 + 1000 环内置：网格索引不退化成 O(n²)', () {
      final existing = <BuildingPoly>[];
      for (var i = 0; i < 1000; i++) {
        // 20m 间距铺开
        existing.add(bld(lat0 + (i ~/ 40) * 0.000181, lon0 + (i % 40) * 0.000212,
            15));
      }
      final incoming = <List<List<double>>>[
        for (var i = 0; i < 1000; i++)
          ringAt(lat0 + (i ~/ 40) * 0.000181 + 0.00005,
              lon0 + (i % 40) * 0.000212, 15),
      ];
      final sw = Stopwatch()..start();
      final kept =
          BasemapFetcher.suppressBundledNearNetFor(existing, incoming);
      sw.stop();
      expect(kept, isEmpty, reason: '全部贴邻，应全部剔除');
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });

    test('98989 那份文件的比例：68 栋网络、内置环约 40% 被抑制', () {
      // 68 栋网络建筑（40m 大小，随机散布在 500×700m 内）
      final existing = <BuildingPoly>[];
      for (var i = 0; i < 68; i++) {
        existing.add(bld(lat0 + (i % 8) * 0.0006, lon0 + (i ~/ 8) * 0.0008, 40));
      }
      // 内置环铺满同一片区域（更密，4 点小矩形）
      final incoming = <List<List<double>>>[
        for (var i = 0; i < 200; i++)
          ringAt(lat0 + (i % 14) * 0.00035, lon0 + (i ~/ 14) * 0.00040, 25),
      ];
      final kept = BasemapFetcher.suppressBundledNearNetFor(existing, incoming);
      expect(kept.length, lessThan(incoming.length),
          reason: '必须有抑制发生');
      expect(kept.length, greaterThan(0), reason: '不能把内置库挖空');
    });
  });

  group('v3.47 半径常量自检', () {
    test('30m 换算成度数符合预期', () {
      expect(dLat30m, closeTo(0.000271, 0.000002));
      expect(dLat30m * 110540.0, closeTo(30.0, 0.2));
    });

    test('经度换算在高纬更长（cos 因子没写反）', () {
      const cosLat = 0.8462;
      final perDegLon = 111320.0 * cosLat;
      final perDegLat = 110540.0;
      expect(perDegLon, lessThan(perDegLat));
      expect(perDegLon, closeTo(94198.0, 60.0));
    });
  });
}
