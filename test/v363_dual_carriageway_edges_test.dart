// v3.63：上下行分离道路内侧边线简化。
//
// 用户反复反馈“双向车道导出后是一组密集平行线”。v3.62.2 的线束抑制
// 只覆盖主路+辅路+匝道这种小间距线束；城市主干道上下行中央分隔带较宽，
// 内侧边线到本幅外侧边线的距离约等于一个路幅，旧判据仍会保留 4 条线。
// 本文件锁定：
//   1. 默认按“中央间隔 + 一幅路宽”的四边线断面抑制两条内侧线；
//   2. 可通过参数关闭，保留真实分幅边线；
//   3. 相距很远的独立道路和单条道路不被误删。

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

const double _lat0 = 32.1430;
const double _lon0 = 114.0850;
const double _dLatPerM = 1.0 / 110540.0;
const double _dLonPerM = 1.0 / (111320.0 * 0.8462);

List<double> _ptM(double xM, double yM) =>
    [_lat0 + yM * _dLatPerM, _lon0 + xM * _dLonPerM];

RoadPoly _roadM(double yM, RoadGrade grade, String name) => RoadPoly(
      [
        _ptM(-180, yM),
        _ptM(180, yM),
      ],
      grade,
      name,
    );

List<List<List<double>>> _parseEdges(String txt) {
  final out = <List<List<double>>>[];
  final entityRe = RegExp('0\nPOLYLINE\n8\nDaoLuBian\n66\n1\n');
  for (final m in entityRe.allMatches(txt)) {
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

void main() {
  late Directory tmp;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = Directory.systemTemp.createTempSync('ov_v363_dual');
    LabelStore.instance.setBaseDirForTest(tmp);
    AppPaths.setBaseForTest(tmp);
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });

  tearDown(() => AppPaths.clearForTest());

  Future<List<List<List<double>>>> exportEdges(
    List<RoadPoly> roads, {
    bool merge = true,
    String name = 'dual',
  }) async {
    final labels = [
      for (var i = 0; i < 5; i++)
        MapLabel(
          typeId: 'gl003',
          seq: i + 1,
          lat: _lat0 + i * 40 * _dLatPerM,
          lon: _lon0,
          lineGroupId: 'g',
          distanceM: 40,
        ),
    ];
    final result = await DxfExporter.export(
      name: name,
      labels: labels,
      version: DxfVersion.r12,
      fixedScale: 3000,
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
      mergeDualCarriageways: merge,
    );
    return _parseEdges(latin1.decode(result.file.readAsBytesSync()));
  }

  test('19m 上下行主干路默认只保留最外侧两条边线', () async {
    final edges = await exportEdges([
      _roadM(-9.5, RoadGrade.trunk, '新十八街'),
      _roadM(9.5, RoadGrade.trunk, '新十八街'),
    ], name: 'dual_merged');

    expect(edges.length, 2,
        reason: '两条同向分离车道的内侧边线应被识别并抑制，只留走廊外边线');
  });

  test('关闭双向合并后保留上下行各自四条边线', () async {
    final edges = await exportEdges(
      [
        _roadM(-9.5, RoadGrade.trunk, '新十八街'),
        _roadM(9.5, RoadGrade.trunk, '新十八街'),
      ],
      merge: false,
      name: 'dual_kept',
    );

    expect(edges.length, 4, reason: '关闭简化时不得改变真实分幅道路边线');
  });

  test('中央间隔很大的两条独立道路不强行合并', () async {
    final edges = await exportEdges([
      _roadM(-60, RoadGrade.secondary, '西侧路'),
      _roadM(60, RoadGrade.secondary, '东侧路'),
    ], name: 'far_roads');

    expect(edges.length, 4, reason: '相距 120m 的两条路不属于同一双向走廊');
  });

  test('单条空心道路仍保留左右边线', () async {
    final edges = await exportEdges([
      _roadM(0, RoadGrade.trunk, '单幅路'),
    ], name: 'single_road');

    expect(edges.length, 2);
  });
}
