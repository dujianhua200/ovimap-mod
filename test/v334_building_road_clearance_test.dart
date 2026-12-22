// v3.34 回归：建筑只在道路加宽后可能碰到时避让；远处建筑、细线模式不平移。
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
    tmp = Directory.systemTemp.createTempSync('ov_v334');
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

  List<List<double>> box(double lonC, double latC) => [
    [latC - 0.00005, lonC - 0.00005],
    [latC - 0.00005, lonC + 0.00005],
    [latC + 0.00005, lonC + 0.00005],
    [latC + 0.00005, lonC - 0.00005],
    [latC - 0.00005, lonC - 0.00005],
  ];

  BasemapData injected() => BasemapData(
    roads: [
      RoadPoly(
        [
          [32.1395, 114.085],
          [32.1460, 114.085],
        ],
        RoadGrade.secondary,
        '测试路',
      ),
    ],
    buildings: [
      // 距中心线约 7.5m 的近建筑。
      BuildingPoly([box(114.08508, 32.142)], ''),
      // 距中心线约 42m 的远建筑；120m 缓冲仍会保留，但不应因道路加宽平移。
      BuildingPoly([box(114.08545, 32.1425)], ''),
    ],
    places: const [],
    report: const BasemapFetchReport(
      roads: DatasetReport(FetchState.ok, source: 'test'),
      buildings: DatasetReport(FetchState.ok, source: 'test'),
      places: DatasetReport(FetchState.ok, source: 'test'),
      extras: DatasetReport(FetchState.ok, source: 'test'),
    ),
  );

  Future<String> exportDxf({
    RoadStyle style = RoadStyle.solid,
    double widthScale = 1.0,
    double? roadWidthMm,
  }) async {
    final result = await DxfExporter.export(
      name: 'building_clearance_${style.name}_${widthScale}_$roadWidthMm',
      labels: route(),
      version: DxfVersion.r12,
      fixedScale: 3000,
      basemap: injected(),
      includeSurroundings: true,
      rangeM: 120,
      clipInjectedBasemap: true,
      showLegend: false,
      showTitleBlock: false,
      showNorthArrow: false,
      roadStyle: style,
      roadWidthScale: widthScale,
      roadWidthMm: roadWidthMm,
    );
    return latin1.decode(result.file.readAsBytesSync());
  }

  /// 返回每栋 JianZhu 建筑的质心 x（图纸坐标），按 x 升序。
  List<double> buildingCenterX(String dxf) {
    final centers = <double>[];
    for (final chunk in dxf.split('0\nPOLYLINE\n')) {
      if (!chunk.contains('8\nJianZhu\n')) continue;
      var sx = 0.0;
      var count = 0;
      for (final vm in RegExp(
        r'0\nVERTEX\n(.*?)(?=0\nVERTEX|0\nSEQEND)',
        dotAll: true,
      ).allMatches(chunk)) {
        final body = vm.group(1)!;
        final xm = RegExp(r'\n10\n([-\d.eE+]+)').firstMatch(body);
        if (xm == null) continue;
        sx += double.parse(xm.group(1)!);
        count++;
      }
      if (count > 0) centers.add(sx / count);
    }
    centers.sort();
    return centers;
  }

  test('倍数加宽：近建筑外移，远处建筑不被误推', () async {
    final base = buildingCenterX(await exportDxf(widthScale: 1.0));
    final wide = buildingCenterX(await exportDxf(widthScale: 2.5));

    expect(base.length, 2);
    expect(wide.length, 2);

    // x 最大的是远处建筑；旧逻辑用 60 图纸单位粗判，会把它也推走。
    expect(wide.last, closeTo(base.last, 1e-6), reason: '加宽后路面仍碰不到的远建筑不应平移');

    // 近建筑在道路东侧，应向东移动 secondary 半宽增量：1.5-0.6=0.9。
    expect(
      wide.first - base.first,
      closeTo(0.9, 1e-4),
      reason: '近建筑应按道路加宽量向外平移',
    );
  });

  test('自定义路面宽度也触发建筑避让', () async {
    final base = buildingCenterX(await exportDxf(widthScale: 1.0));
    final custom = buildingCenterX(
      await exportDxf(widthScale: 1.0, roadWidthMm: 5.0),
    );

    expect(custom.last, closeTo(base.last, 1e-6));
    expect(
      custom.first - base.first,
      closeTo(1.9, 1e-4),
      reason: '5mm 总宽对应半宽 2.5，相对默认 0.6 应外移 1.9',
    );
  });

  test('细线模式没有实际路宽，不触发建筑平移', () async {
    final base = buildingCenterX(
      await exportDxf(style: RoadStyle.solid, widthScale: 1.0),
    );
    final hairline = buildingCenterX(
      await exportDxf(style: RoadStyle.hairline, widthScale: 2.5),
    );

    expect(
      hairline.first,
      closeTo(base.first, 1e-6),
      reason: '细线模式下加宽倍数不代表真实路面，不应推建筑',
    );
    expect(hairline.last, closeTo(base.last, 1e-6));
  });
}
