// DXF 设备经纬度标注（2026-12-25 用户口径）：分线箱/光交/接头盒带
// WGS84 经纬度，有几个标几个；杆路不带。
import 'dart:convert' show latin1;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/models/label_type.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/symbols/symbol_catalog.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String root;
  _FakePathProvider(this.root);
  @override
  Future<String?> getExternalStoragePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final dir = Directory.systemTemp.createTempSync('ovimap_coord');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    AppPaths.setBaseForTest(dir);
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });
  tearDown(() => AppPaths.clearForTest());

  test('needsCoordLabel 判定：三类设备带，杆/分光/ONU/井不带', () {
    MapLabel mk(String t) => MapLabel(typeId: t, lat: 32.1, lon: 114.1);
    expect(needsCoordLabel(mk('fiberbox')), isTrue); // 分线箱
    expect(needsCoordLabel(mk('crossbox')), isTrue); // 光交
    expect(needsCoordLabel(mk('concrete')), isFalse); // 杆
    expect(needsCoordLabel(mk('splitterbox')), isFalse);
    expect(needsCoordLabel(mk('onubox')), isFalse);
    expect(needsCoordLabel(mk('manhole')), isFalse);
    // 图例库接头盒图块（图例名含「接头」）
    final joint = LabelType.all.firstWhere((t) => t.name.contains('接头'));
    expect(needsCoordLabel(mk(joint.id)), isTrue);
  });

  test('导出：设备经纬度数量=设备数，杆旁无坐标', () async {
    final joint = LabelType.all.firstWhere((t) => t.name.contains('接头'));
    final labels = <MapLabel>[
      MapLabel(
          typeId: 'fiberbox',
          seq: 1,
          lat: 32.126600,
          lon: 114.094300,
          name: '李庄分纤盒'),
      MapLabel(
          typeId: 'crossbox',
          seq: 2,
          lat: 32.126400,
          lon: 114.091300,
          name: '李庄光交'),
      MapLabel(
          typeId: joint.id,
          seq: 3,
          lat: 32.127000,
          lon: 114.092000,
          name: '接头盒1'),
      // 杆路两根杆：不带坐标
      MapLabel(
          typeId: 'concrete',
          seq: 4,
          lat: 32.128000,
          lon: 114.093000,
          lineGroupId: 'g',
          distanceM: 50),
      MapLabel(
          typeId: 'concrete',
          seq: 5,
          lat: 32.128400,
          lon: 114.093400,
          lineGroupId: 'g',
          distanceM: 50),
    ];
    final r = await DxfExporter.export(
      name: 'coord_label',
      labels: labels,
      version: DxfVersion.r12,
      fixedScale: 2000,
      includeSurroundings: false,
      showLegend: false,
      showTitleBlock: false,
      showNorthArrow: false,
    );
    final txt = latin1.decode(r.file.readAsBytesSync());
    final latLines =
        RegExp(r'N \d+\.\d{6}').allMatches(txt).map((m) => m.group(0)).toList();
    final lonLines =
        RegExp(r'E \d+\.\d{6}').allMatches(txt).map((m) => m.group(0)).toList();
    expect(latLines.length, 3, reason: '纬度行应等于设备数');
    expect(lonLines.length, 3, reason: '经度行应等于设备数');
    expect(latLines, containsAll(['N 32.126600', 'N 32.126400', 'N 32.127000']));
    expect(lonLines,
        containsAll(['E 114.094300', 'E 114.091300', 'E 114.092000']));
    // 杆坐标不得出现
    expect(txt.contains('32.128000'), isFalse);
    expect(txt.contains('114.093400'), isFalse);
  });
}
