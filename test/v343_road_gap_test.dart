// v3.34.3 验收：各等级路宽放大后边线间距够大。
//
// 导出后落盘，用**行解析**（不依赖正则跨实体）取 DaoLuBian 折线的首个顶点。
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
    tmp = Directory.systemTemp.createTempSync('ov_v343');
    LabelStore.instance.setBaseDirForTest(tmp);
    AppPaths.setBaseForTest(tmp);
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });

  tearDown(() => AppPaths.clearForTest());

  const wantFullWidth = {
    RoadGrade.trunk: 4.5,
    RoadGrade.primary: 3.8,
    RoadGrade.secondary: 3.0,
    RoadGrade.tertiary: 2.5,
    RoadGrade.residential: 1.8,
    RoadGrade.service: 1.2,
    RoadGrade.other: 1.0,
  };

  /// 逐行扫描 DXF，收集 DaoLuBian 折线的首顶点 x。
  List<double> edgeFirstX(String txt) {
    final lines = txt.split('\n');
    final out = <double>[];
    var i = 0;
    while (i + 1 < lines.length) {
      // 找实体起点
      if (lines[i].trim() == '0' && lines[i + 1].trim() == 'POLYLINE') {
        var j = i + 2;
        String layer = '';
        // 读属性直到 VERTEX
        while (j + 1 < lines.length) {
          final code = lines[j].trim();
          final val = lines[j + 1].trim();
          if (code == '0') break;
          if (code == '8') layer = val;
          j += 2;
        }
        if (layer == 'DaoLuBian' && j + 1 < lines.length &&
            lines[j + 1].trim() == 'VERTEX') {
          // VERTEX 属性里找 10
          var k = j + 2;
          while (k + 1 < lines.length) {
            final code = lines[k].trim();
            if (code == '0') break;
            if (code == '10') {
              final v = double.tryParse(lines[k + 1].trim());
              if (v != null) out.add(v);
              break;
            }
            k += 2;
          }
        }
        i = j;
        continue;
      }
      i += 2;
    }
    return out;
  }

  test('各等级道路的默认全宽达到可分辨量级', () async {
    final labels = <MapLabel>[
      for (var i = 0; i < 10; i++)
        MapLabel(
          typeId: 'gl003', seq: i + 1,
          lat: 32.140 + i * 0.0005, lon: 114.085,
          lineGroupId: 'g', name: 'P${i + 1}', distanceM: 55,
        ),
    ];

    for (final e in wantFullWidth.entries) {
      final bm = BasemapData(
        roads: [
          RoadPoly([[32.1405, 114.085], [32.1425, 114.085]], e.key, '测试'),
        ],
        buildings: const [], places: const [],
        report: const BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, source: 't'),
          buildings: DatasetReport(FetchState.ok, source: 't'),
          places: DatasetReport(FetchState.ok, source: 't'),
          extras: DatasetReport(FetchState.ok, source: 't'),
        ),
      );
      final r = await DxfExporter.export(
        name: 'w_${e.key.name}', labels: labels, version: DxfVersion.r12,
        fixedScale: 3000, basemap: bm, includeSurroundings: true,
        rangeM: 300, clipInjectedBasemap: true,
        showLegend: false, showTitleBlock: false, showNorthArrow: false,
        roadStyle: RoadStyle.hollow,
      );
      final xs = edgeFirstX(latin1.decode(r.file.readAsBytesSync()))
        ..sort();

      expect(xs.length, greaterThanOrEqualTo(2),
          reason: '${e.key.name} 应至少两条边线，实际 ${xs.length}');
      final gap = (xs[xs.length - 1] - xs[0]).abs();
      final want = wantFullWidth[e.key]!;
      // ignore: avoid_print
      print('${e.key.name.padRight(12)} 边线间距 ${gap.toStringAsFixed(2)}'
          '（期望 $want）${gap >= want * 0.95 ? " ✓" : " ✗"}');
      expect(gap, greaterThanOrEqualTo(want * 0.95),
          reason: '${e.key.name} 路宽应达 $want 单位，否则边线在图上糊成一条');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
