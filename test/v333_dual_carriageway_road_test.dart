// v3.33 回归：分离式双向车道只画外侧边线，尖角偏移不得产生非法坐标。
import 'dart:convert' show latin1;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/basemap.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/models/label_type.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/symbols/symbol_catalog.dart';

void main() {
  late Directory tmp;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = Directory.systemTemp.createTempSync('ov_v333');
    LabelStore.instance.setBaseDirForTest(tmp);
    AppPaths.setBaseForTest(tmp);
    LabelType.installCatalog(
      SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync(),
      ),
    );
  });

  tearDown(() => AppPaths.clearForTest());

  List<MapLabel> route() => [
    for (var i = 0; i < 12; i++)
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

  List<List<double>> horizontalRoad(double lat) => [
    [lat, 114.080],
    [lat, 114.090],
  ];

  BasemapData basemap(List<RoadPoly> roads) => BasemapData(
    roads: roads,
    buildings: const [],
    places: const [],
    report: const BasemapFetchReport(
      roads: DatasetReport(FetchState.ok, source: 'test'),
      buildings: DatasetReport(FetchState.ok, source: 'test'),
      places: DatasetReport(FetchState.ok, source: 'test'),
      extras: DatasetReport(FetchState.ok, source: 'test'),
    ),
  );

  int polylineCount(String dxf, String layer) {
    final r12 = RegExp('0\nPOLYLINE\n8\n$layer\n66\n1\n')
        .allMatches(dxf)
        .length;
    final r2000 = RegExp('0\nLWPOLYLINE\n8\n$layer\n').allMatches(dxf).length;
    return r12 + r2000;
  }

  Future<String> exportDxf(String name, BasemapData data) async {
    final result = await DxfExporter.export(
      name: name,
      labels: route(),
      version: DxfVersion.r12,
      fixedScale: 3000,
      basemap: data,
      includeSurroundings: true,
      rangeM: 120,
      clipInjectedBasemap: true,
      showLegend: false,
      showTitleBlock: false,
      showNorthArrow: false,
      roadStyle: RoadStyle.hollow,
    );
    return latin1.decode(result.file.readAsBytesSync());
  }

  test('同名同等级的上下行分离道路：内侧线合并，只保留两条外侧边线', () async {
    // 纬度差约 10m（110540m/度）。
    final dxf = await exportDxf(
      'dual_carriageway',
      basemap([
        RoadPoly(horizontalRoad(32.142000), RoadGrade.secondary, '测试大道'),
        RoadPoly(horizontalRoad(32.1420905), RoadGrade.secondary, '测试大道'),
      ]),
    );

    expect(polylineCount(dxf, 'DaoLuBian'), 2, reason: '每条分离车行道只应保留外侧边线，共 2 条');
    expect(dxf.contains('NaN'), isFalse);
  });

  test('名称不同的近似平行线不按双向分离道路合并', () async {
    final dxf = await exportDxf(
      'different_roads',
      basemap([
        RoadPoly(horizontalRoad(32.142000), RoadGrade.secondary, '甲路'),
        RoadPoly(horizontalRoad(32.1420905), RoadGrade.secondary, '乙路'),
      ]),
    );

    expect(polylineCount(dxf, 'DaoLuBian'), 4, reason: '不同道路仍应各自输出左右边线');
  });

  test('间距超过 35m 的同名道路不误判为同一幅分离车道', () async {
    // 约 50m。
    final dxf = await exportDxf(
      'far_parallel',
      basemap([
        RoadPoly(horizontalRoad(32.142000), RoadGrade.secondary, '测试大道'),
        RoadPoly(horizontalRoad(32.1424523), RoadGrade.secondary, '测试大道'),
      ]),
    );

    expect(
      polylineCount(dxf, 'DaoLuBian'),
      4,
      reason: '远距离同名平行道路可能是辅路或不同路段，应保留各自边线',
    );
  });

  test('急弯道路偏移后仍生成合法 DXF 坐标', () async {
    final dxf = await exportDxf(
      'sharp_turn',
      basemap([
        RoadPoly(
          [
            [32.1418, 114.0848],
            [32.1422, 114.0852],
            [32.1418, 114.0856],
          ],
          RoadGrade.secondary,
          '急弯路',
        ),
      ]),
    );

    expect(polylineCount(dxf, 'DaoLuBian'), 2);
    expect(dxf.contains('NaN'), isFalse);
    expect(dxf.contains('Infinity'), isFalse);
  });
}
