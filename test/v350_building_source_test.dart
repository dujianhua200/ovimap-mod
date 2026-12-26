// v3.50：建筑轮廓图源开关 + 内置建筑穿路/碎片过滤。
//
// 用户 2026-11-30 发来三份旧版（v3.48）导出的 DXF（同一工程、
// 不同覆盖范围），实测问题：
//   · 68 栋建筑里 40 栋被道路边线穿过，路从建筑中间穿过去的
//     是跨源位置对不齐的内置粗矩形，DXF 阶段推开救不了；
//   · 极小碎片（实地约 11㎡ 的 13 点环）混在正常建筑里；
//   · 两套精度（5 点粗矩形 55 栋 + 精细轮廓 13 栋）交错。
// 用户要求：矢量图源给个开关，自己选用什么建筑轮廓图源。
//
// 本文件锁住：图源枚举解析、三档合并口径、穿路/碎片过滤阈值。

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/basemap.dart';

const double _lat0 = 32.170000;
const double _lon0 = 114.118000;
const double _dLatPerM = 1.0 / 110540.0;
const double _dLonPerM = 1.0 / (111320.0 * 0.8462); // cos(32.17°)

/// 矩形环（[[lat, lon], ...]，首尾闭合，共 5 点），以中心点 + 米制宽高构造。
List<List<double>> rectM(double cLat, double cLon, double wM, double hM) {
  final la = cLat - hM / 2 * _dLatPerM;
  final lo = cLon - wM / 2 * _dLonPerM;
  final dLat = hM * _dLatPerM, dLon = wM * _dLonPerM;
  return [
    [la, lo],
    [la, lo + dLon],
    [la + dLat, lo + dLon],
    [la + dLat, lo],
    [la, lo],
  ];
}

/// L 形精细轮廓（7 点，bbox 与同尺寸矩形相同，面积约矩形的 3/4）。
List<List<double>> lShapeM(double cLat, double cLon, double wM, double hM) {
  final la = cLat - hM / 2 * _dLatPerM;
  final lo = cLon - wM / 2 * _dLonPerM;
  final dLat = hM * _dLatPerM, dLon = wM * _dLonPerM;
  final hm = dLat / 2, wm = dLon / 2;
  return [
    [la, lo],
    [la, lo + dLon],
    [la + hm, lo + dLon],
    [la + hm, lo + wm],
    [la + dLat, lo + wm],
    [la + dLat, lo],
    [la, lo],
  ];
}

/// 东向直路：中心纬度 [lat]，从 [lon] 向东 [lenM] 米。
RoadPoly eastRoad(double lat, double lon, double lenM) => RoadPoly(
      [
        [lat, lon],
        [lat, lon + lenM * _dLonPerM],
      ],
      RoadGrade.residential,
      '测试路',
    );

void main() {
  group('v3.50 建筑图源枚举解析（持久化）', () {
    test('三档名称往返一致', () {
      expect(BuildingSource.fromName('auto'), BuildingSource.auto);
      expect(BuildingSource.fromName('networkOnly'),
          BuildingSource.networkOnly);
      expect(BuildingSource.fromName('bundledOnly'),
          BuildingSource.bundledOnly);
    });

    test('空/未知回落自动合并（旧版本无设置时行为不变）', () {
      expect(BuildingSource.fromName(null), BuildingSource.auto);
      expect(BuildingSource.fromName(''), BuildingSource.auto);
      expect(BuildingSource.fromName('xxx'), BuildingSource.auto);
    });
  });

  group('v3.50 环面积（米制）', () {
    test('20×10m 矩形 ≈ 200㎡', () {
      final a = BasemapFetcher.ringAreaM2For(rectM(_lat0, _lon0, 20, 10));
      expect(a, closeTo(200, 10));
    });
  });

  group('v3.50 道路中心线穿入建筑（采样近似）', () {
    test('路从建筑中间穿过 → 穿入长 ≈ 楼宽', () {
      final ring = rectM(_lat0, _lon0, 30, 20);
      final road = eastRoad(_lat0, _lon0 - 30 * _dLonPerM, 60);
      final inside = BasemapFetcher.roadInsideBuildingMFor(ring, [road]);
      expect(inside, closeTo(30, 4));
    });

    test('路在建筑旁（中心线在楼外）→ 穿入长 0', () {
      final ring = rectM(_lat0, _lon0, 30, 20);
      // 路中心线在建筑北侧外 8m：边线会蹭到建筑，但中心线不入内
      final road = eastRoad(_lat0 + 18 * _dLatPerM, _lon0 - 30 * _dLonPerM, 60);
      expect(BasemapFetcher.roadInsideBuildingMFor(ring, [road]), 0);
    });
  });

  group('v3.50 内置建筑过滤（碎片 + 穿路）', () {
    test('极小碎片（2×2m）丢弃，正常建筑保留', () {
      final rings = [
        rectM(_lat0, _lon0, 2, 2),
        rectM(_lat0 + 100 * _dLatPerM, _lon0, 20, 10),
      ];
      final kept = BasemapFetcher.filterBundledBuildingsFor(rings, const []);
      expect(kept, hasLength(1));
    });

    test('被路穿过的建筑整栋丢弃', () {
      final ring = rectM(_lat0, _lon0, 30, 20);
      final road = eastRoad(_lat0, _lon0 - 30 * _dLonPerM, 60);
      final kept = BasemapFetcher.filterBundledBuildingsFor([ring], [road]);
      expect(kept, isEmpty);
    });

    test('大建筑只被路擦角（穿入短、占比低）→ 保留', () {
      // 60×30m 大楼，路从东南角斜切过约 6m
      final ring = rectM(_lat0, _lon0, 60, 30);
      final cornerRoad = RoadPoly(
        [
          [_lat0 - 20 * _dLatPerM, _lon0 + 24 * _dLonPerM],
          [_lat0 - 8 * _dLatPerM, _lon0 + 36 * _dLonPerM],
        ],
        RoadGrade.service,
        '擦角路',
      );
      final kept =
          BasemapFetcher.filterBundledBuildingsFor([ring], [cornerRoad]);
      expect(kept, hasLength(1));
    });

    test('临街建筑（路在楼外）→ 保留', () {
      final ring = rectM(_lat0, _lon0, 30, 20);
      final road = eastRoad(_lat0 + 18 * _dLatPerM, _lon0 - 30 * _dLonPerM, 60);
      final kept = BasemapFetcher.filterBundledBuildingsFor([ring], [road]);
      expect(kept, hasLength(1));
    });

    test('细长碎片（12×3m，长宽比 4）丢弃（v3.51）', () {
      final rings = [rectM(_lat0, _lon0, 12, 3)];
      final kept = BasemapFetcher.filterBundledBuildingsFor(rings, const []);
      expect(kept, isEmpty);
    });

    test('小而方正的真小房（8×6m）保留（v3.51）', () {
      final rings = [rectM(_lat0, _lon0, 8, 6)];
      final kept = BasemapFetcher.filterBundledBuildingsFor(rings, const []);
      expect(kept, hasLength(1));
    });

    test('大面积细长建筑（60×12m，720㎡）保留（v3.51）', () {
      final rings = [rectM(_lat0, _lon0, 60, 12)];
      final kept = BasemapFetcher.filterBundledBuildingsFor(rings, const []);
      expect(kept, hasLength(1), reason: '面积够大就不是碎片，长厂房合法');
    });
  });

  group('v3.50 三档合并口径', () {
    test('只用网络：内置环全部不并入（原样返回）', () {
      final network = [BuildingPoly([lShapeM(_lat0, _lon0, 40, 30)], '精细')];
      final bundled = [
        rectM(_lat0, _lon0, 40, 30),
        rectM(_lat0 + 300 * _dLatPerM, _lon0, 20, 10),
      ];
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: bundled,
        roads: const [],
        source: BuildingSource.networkOnly,
      );
      expect(out, hasLength(1));
      expect(identical(out, network), isTrue);
    });

    test('只用内置：网络建筑丢弃，内置内部去重', () {
      final network = [BuildingPoly([lShapeM(_lat0, _lon0, 40, 30)], '精细')];
      final bundled = [
        rectM(_lat0, _lon0, 40, 30),
        rectM(_lat0, _lon0, 40, 30), // 与上一条完全重复
        rectM(_lat0 + 300 * _dLatPerM, _lon0, 20, 10),
      ];
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: bundled,
        roads: const [],
        source: BuildingSource.bundledOnly,
      );
      expect(out, hasLength(2));
      expect(out.every((b) => b.name.isEmpty), isTrue);
    });

    test('只用内置但内置为空 → 返回空，绝不回落网络（选择必须生效）', () {
      final network = [BuildingPoly([lShapeM(_lat0, _lon0, 40, 30)], '精细')];
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: const [],
        roads: const [],
        source: BuildingSource.bundledOnly,
      );
      expect(out, isEmpty, reason: '只用内置时网络数据不得出现');
    });

    test('自动合并：跨精度重复丢弃，远处内置补白保留', () {
      final network = [BuildingPoly([lShapeM(_lat0, _lon0, 40, 30)], '精细')];
      final bundled = [
        rectM(_lat0, _lon0, 40, 30), // 同一栋楼的粗矩形 → 重复
        rectM(_lat0 + 500 * _dLatPerM, _lon0, 20, 10), // 远处补白
      ];
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: bundled,
        roads: const [],
        source: BuildingSource.auto,
      );
      expect(out, hasLength(2));
      expect(out.first.name, '精细');
    });

    test('自动合并：被路穿过的内置建筑丢弃，网络建筑不受影响', () {
      final network = [
        BuildingPoly(
            [lShapeM(_lat0 + 500 * _dLatPerM, _lon0, 40, 30)], '精细')
      ];
      final bundled = [rectM(_lat0, _lon0, 30, 20)];
      final road = eastRoad(_lat0, _lon0 - 30 * _dLonPerM, 60);
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: bundled,
        roads: [road],
        source: BuildingSource.auto,
      );
      expect(out, hasLength(1));
      expect(out.first.name, '精细');
    });
  });
}
