// 图源自动口径改网络优先（用户 2026-12-26 实测：导出叠了两个图源，
// 内置建筑是旧民房小方块，卫星图已是社区）。
//
// 锁住：
//  · 建筑 auto：联网 ≥5 栋只用网络，不并内置；<5 栋内置兜底补白；
//    网络为空内置兜底；只用网络/只用内置开关口径不变。
//  · 道路 auto：去重后内置独有长度占比 ≤10%（基本双源重复）
//    只用网络；占比高（村道独有）才合并；网络为空内置兜底。
//  · 抓取结果行注明实际图源（网络/内置离线/网络+内置合并）。

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/basemap.dart';

const double _lat0 = 32.170000;
const double _lon0 = 114.118000;
const double _dLatPerM = 1.0 / 110540.0;
const double _dLonPerM = 1.0 / (111320.0 * 0.8462);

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

/// [n] 栋联网建筑，沿纬度每 100m 一栋（互不重叠）。
List<BuildingPoly> netBuildings(int n) => [
      for (var i = 0; i < n; i++)
        BuildingPoly(
            [rectM(_lat0 + i * 100 * _dLatPerM, _lon0, 40, 30)], '网$i'),
    ];

RoadPoly eastRoad(double lat, double lon, double lenM, {String name = ''}) =>
    RoadPoly(
      [
        [lat, lon],
        [lat, lon + lenM * _dLonPerM],
      ],
      RoadGrade.residential,
      name,
    );

void main() {
  group('建筑 auto 网络优先', () {
    test('联网 5 栋（=门槛）：只用网络，内置旧方块不并入', () {
      final network = netBuildings(5);
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: [rectM(_lat0 + 2000 * _dLatPerM, _lon0, 20, 10)],
        roads: const [],
        source: BuildingSource.auto,
      );
      expect(identical(out, network), isTrue);
      expect(out, hasLength(5));
    });

    test('联网 20 栋：只用网络（图幅模式也不再叠双源）', () {
      final network = netBuildings(20);
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: network,
        bundledRings: [
          for (var i = 0; i < 10; i++)
            rectM(_lat0 + (3000 + i * 100) * _dLatPerM, _lon0, 20, 10),
        ],
        roads: const [],
        source: BuildingSource.auto,
      );
      expect(identical(out, network), isTrue);
    });

    test('联网 4 栋（<门槛）：内置兜底补白', () {
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: netBuildings(4),
        bundledRings: [rectM(_lat0 + 2000 * _dLatPerM, _lon0, 20, 10)],
        roads: const [],
        source: BuildingSource.auto,
      );
      expect(out, hasLength(5));
      expect(out.last.name, isEmpty, reason: '补白的是内置建筑');
    });

    test('联网为空：内置兜底', () {
      final out = BasemapFetcher.mergeBundledBuildingsFor(
        network: const [],
        bundledRings: [rectM(_lat0, _lon0, 20, 10)],
        roads: const [],
        source: BuildingSource.auto,
      );
      expect(out, hasLength(1));
    });

    test('只用网络/只用内置开关口径不变', () {
      final network = netBuildings(2);
      final bundled = [rectM(_lat0 + 2000 * _dLatPerM, _lon0, 20, 10)];
      expect(
          identical(
              BasemapFetcher.mergeBundledBuildingsFor(
                network: network,
                bundledRings: bundled,
                roads: const [],
                source: BuildingSource.networkOnly,
              ),
              network),
          isTrue);
      final onlyBundled = BasemapFetcher.mergeBundledBuildingsFor(
        network: netBuildings(20),
        bundledRings: bundled,
        roads: const [],
        source: BuildingSource.bundledOnly,
      );
      expect(onlyBundled, hasLength(1));
      expect(onlyBundled.single.name, isEmpty);
    });
  });

  group('道路 auto 网络优先（按内置独有占比）', () {
    const cosLat = 0.8462;

    test('内置基本是双源重复（独有占比低）：只用网络', () {
      // 网络 10 条 1000m 路；内置是同路错位 8m 的副本（去重应挡）
      // 加一条 100m 独有短路，独有占比约 1% → 不合并。
      final network = [
        for (var i = 0; i < 10; i++)
          eastRoad(_lat0 + i * 100 * _dLatPerM, _lon0, 1000, name: '网$i'),
      ];
      final bundled = [
        for (var i = 0; i < 10; i++)
          eastRoad(_lat0 + (i * 100 + 8) * _dLatPerM, _lon0, 1000,
              name: '内置$i'),
        eastRoad(_lat0 + 3000 * _dLatPerM, _lon0, 100, name: '独有短路'),
      ];
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: network,
        bundled: bundled,
        source: RoadSource.auto,
        cosLat: cosLat,
      );
      expect(identical(out, network), isTrue);
    });

    test('村道独有占比高：合并补白', () {
      final network = [eastRoad(_lat0, _lon0, 300, name: '网络路')];
      final bundled = [
        eastRoad(_lat0 + 500 * _dLatPerM, _lon0, 300, name: '内置村道'),
      ];
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: network,
        bundled: bundled,
        source: RoadSource.auto,
        cosLat: cosLat,
      );
      expect(out, hasLength(2));
      expect(out.last.name, '内置村道');
    });

    test('网络为空：内置兜底', () {
      final out = BasemapFetcher.mergeBundledRoadsFor(
        network: const [],
        bundled: [eastRoad(_lat0, _lon0, 300, name: '内置路')],
        source: RoadSource.auto,
        cosLat: cosLat,
      );
      expect(out, hasLength(1));
    });

    test('只用网络/只用内置开关口径不变', () {
      final network = [eastRoad(_lat0, _lon0, 300, name: '网络路')];
      final bundled = [eastRoad(_lat0 + 500 * _dLatPerM, _lon0, 300)];
      expect(
          identical(
              BasemapFetcher.mergeBundledRoadsFor(
                network: network,
                bundled: bundled,
                source: RoadSource.networkOnly,
                cosLat: cosLat,
              ),
              network),
          isTrue);
      expect(
          BasemapFetcher.mergeBundledRoadsFor(
            network: network,
            bundled: bundled,
            source: RoadSource.bundledOnly,
            cosLat: cosLat,
          ),
          hasLength(1));
    });
  });

  group('抓取结果注明实际图源', () {
    BasemapFetchReport report(String roadSrc, String bldSrc) =>
        BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, source: roadSrc, count: 128),
          buildings: DatasetReport(FetchState.ok, source: bldSrc, count: 96),
          places: const DatasetReport(FetchState.ok,
              source: 'overpass', count: 12),
        );

    test('网络 / 内置 / 合并三态写清', () {
      expect(report('overpass', 'overpass').statusLines()[0],
          '道路 128 项（来源：网络）');
      expect(report('内置', '内置').statusLines()[1],
          '建筑 96 项（来源：内置离线）');
      expect(report('overpass+内置', 'cache+内置').statusLines()[0],
          '道路 128 项（来源：网络+内置合并）');
      expect(report('overpass+内置', 'cache+内置').statusLines()[1],
          '建筑 96 项（来源：网络缓存+内置合并）');
    });
  });
}
