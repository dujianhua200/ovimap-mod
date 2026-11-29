// v3.33 验收：① 填「宽度mm」时建筑要躲开路面 ② 丢弃过短道路碎段。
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
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });

  tearDown(() => AppPaths.clearForTest());

  List<MapLabel> route() => [
        for (var i = 0; i < 12; i++)
          MapLabel(
            typeId: 'gl003', seq: i + 1,
            lat: 32.140 + i * 0.0005, lon: 114.085,
            lineGroupId: 'g', name: 'P${i + 1}', distanceM: 55,
          ),
      ];

  /// 一条南北向路 + 紧贴道路两侧的建筑。
  BasemapData injected({bool withShortStub = false}) {
    final roads = <RoadPoly>[
      RoadPoly([[32.1395, 114.085], [32.1460, 114.085]],
          RoadGrade.secondary, '主路'),
    ];
    if (withShortStub) {
      // 极短碎段：经度差 0.0000004° ≈ 0.04 米（远小于 1.5 米阈值）
      roads.add(RoadPoly(
        [[32.1420, 114.085000], [32.1420, 114.085001]],
        RoadGrade.service, '碎段',
      ));
    }
    // 建筑紧贴道路（lon 差 0.00006 ≈ 5.5 米）
    List<List<double>> box(double lonC, double latC) => [
          [latC - 0.00004, lonC - 0.00004],
          [latC + 0.00004, lonC - 0.00004],
          [latC + 0.00004, lonC + 0.00004],
          [latC - 0.00004, lonC + 0.00004],
          [latC - 0.00004, lonC - 0.00004],
        ];
    return BasemapData(
      roads: roads,
      buildings: [
        for (var i = 0; i < 4; i++) ...[
          BuildingPoly([box(114.08506, 32.1405 + i * 0.0012)], ''),
          BuildingPoly([box(114.08494, 32.1405 + i * 0.0012)], ''),
        ],
      ],
      places: const [],
      report: const BasemapFetchReport(
        roads: DatasetReport(FetchState.ok, source: 't'),
        buildings: DatasetReport(FetchState.ok, source: 't'),
        places: DatasetReport(FetchState.ok, source: 't'),
        extras: DatasetReport(FetchState.ok, source: 't'),
      ),
    );
  }

  Future<String> exportWith({double? widthMm, bool stub = false}) async {
    final r = await DxfExporter.export(
      name: 'frag_${widthMm ?? "def"}',
      labels: route(), version: DxfVersion.r12,
      fixedScale: 3000,
      basemap: injected(withShortStub: stub), includeSurroundings: true,
      rangeM: 120, clipInjectedBasemap: true,
      showLegend: false, showTitleBlock: false, showNorthArrow: false,
      roadStyle: RoadStyle.hollow,
      roadWidthMm: widthMm,
    );
    return latin1.decode(r.file.readAsBytesSync());
  }

  /// 取某图层折线的第一条 x 与全部顶点 x 最小值。
  List<double> firstXPerPoly(String txt, String layer) {
    final out = <double>[];
    for (final m in RegExp('0\nPOLYLINE\n8\n$layer\n66\n1\n').allMatches(txt)) {
      final rest = txt.substring(m.end, (m.end + 200).clamp(0, txt.length));
      final x = RegExp(r'0\nVERTEX\n8\n[^\n]*\n10\n([-\d.]+)').firstMatch(rest);
      if (x != null) out.add(double.parse(x.group(1)!));
    }
    return out;
  }

  int countPolys(String txt, String layer) =>
      RegExp('0\nPOLYLINE\n8\n$layer\n66\n1\n').allMatches(txt).length;

  test('填宽度(mm) 时建筑会躲开路面', () async {
    final narrow = await exportWith();          // 默认 1.2mm 全宽
    final wide = await exportWith(widthMm: 6.0); // 6mm 全宽

    final bx1 = firstXPerPoly(narrow, 'JianZhu');
    final bx2 = firstXPerPoly(wide, 'JianZhu');
    // ignore: avoid_print
    print('建筑首点 x：默认 ${bx1.take(3).toList()}');
    // ignore: avoid_print
    print('建筑首点 x：宽 6mm ${bx2.take(3).toList()}');

    expect(bx1, isNotEmpty);
    expect(bx2.length, bx1.length, reason: '建筑数量不应变');

    // 加宽后建筑应离道路（x=0 基准）更远
    final min1 = bx1.map((v) => v.abs()).reduce((a, b) => a < b ? a : b);
    final min2 = bx2.map((v) => v.abs()).reduce((a, b) => a < b ? a : b);
    // ignore: avoid_print
    print('最靠近路面的建筑：默认 ${min1.toStringAsFixed(2)} → '
        '宽 6mm ${min2.toStringAsFixed(2)}');
    expect(min2, greaterThan(min1),
        reason: '路加宽后建筑必须让开（这是 v3.33 修的核心 bug）');
  });

  test('极短道路碎段被丢弃', () async {
    final withStub = await exportWith(stub: true);
    final without = await exportWith(stub: false);

    final n1 = countPolys(withStub, 'DaoLuBian');
    final n2 = countPolys(without, 'DaoLuBian');
    // ignore: avoid_print
    print('含碎段: $n1 条边线；不含: $n2 条');

    expect(n1, n2, reason: '0.1 米的碎段不应出现在输出里');
  });
}
