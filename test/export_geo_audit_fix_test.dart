// export/geo 审查缺陷回归测试（第 12/13/14/15 项 + 自动杆路超 max 修复）。
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:ovimap/export/basemap.dart';
import 'package:ovimap/export/building_index.dart';
import 'package:ovimap/export/cadcraft_dxf.dart';
import 'package:ovimap/export/csv.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/export/dxf_layers.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/export/gbk_util.dart';
import 'package:ovimap/export/geojson.dart';
import 'package:ovimap/export/kml_import.dart';
import 'package:ovimap/export/road_index.dart';
import 'package:ovimap/geo/geo_convert.dart';
import 'package:ovimap/geo/geo_util.dart';
import 'package:ovimap/geo/route_layout.dart';
import 'package:ovimap/geo/route_segments.dart';
import 'package:ovimap/geo/track_to_route.dart';
import 'package:ovimap/models/label_type.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/symbols/symbol_catalog.dart';
import 'package:ovimap/services/app_paths.dart';

import '_dxf_fixture.dart' show FakePathProvider;
import '_fs_cleanup.dart' show deleteTempDirResilient;

MapLabel _p(
  String gid,
  int seq,
  double lat,
  double lon, {
  String typeId = 'pipe',
  String name = '',
}) => MapLabel(
  typeId: typeId,
  seq: seq,
  lat: lat,
  lon: lon,
  lineGroupId: gid,
  name: name,
);

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('ovimap_audit_fix');
    PathProviderPlatform.instance = FakePathProvider(dir.path);
  });
  tearDown(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  group('PoleSpacing.plan 任何段不超 max（用户实测 40~70 出 80 多米）', () {
    test('属性：多总长 × 多范围 × 多种子', () {
      const totals = [
        1.0,
        30.0,
        39.9,
        40.0,
        69.0,
        70.0,
        70.1,
        75.0,
        79.0,
        80.0,
        85.0,
        100.6,
        139.0,
        140.0,
        141.0,
        200.0,
        210.4,
        500.0,
        1000.0,
        1234.5,
        5000.0,
      ];
      const ranges = <(double, double, int)>[
        (40, 70, 0),
        (40, 70, 1),
        (40, 70, 2),
        (50, 60, 0),
        (69, 70, 0),
        (40, 69.6, 0),
      ];
      for (final (lo, hi, dec) in ranges) {
        final f = math.pow(10, dec).toDouble();
        final loU = (lo * f - 1e-9).ceil();
        final hiU = (hi * f + 1e-9).floor();
        for (final total in totals) {
          for (var seed = 0; seed < 50; seed++) {
            final plan = PoleSpacing.plan(
              total,
              lo,
              hi,
              dec,
              math.Random(seed),
            );
            final ctx = 'total=$total range=$lo~$hi dec=$dec seed=$seed $plan';
            expect(plan, isNotEmpty, reason: ctx);
            for (final s in plan) {
              expect(s, greaterThan(0), reason: ctx);
              expect(s, lessThanOrEqualTo(hi + 1e-9), reason: ctx);
              // 小数位合规
              expect(
                (s * f).roundToDouble(),
                closeTo(s * f, 1e-6),
                reason: ctx,
              );
            }
            final sum = plan.fold(0.0, (a, b) => a + b);
            // 和 ≥ 总长（向上取整）且差 < 一个取整单位
            expect(sum, greaterThanOrEqualTo(total - 1e-9), reason: ctx);
            expect(sum, lessThan(total + 1 / f + 1e-9), reason: ctx);
            // 可行时每段 ≥ min。例外（不可行，均分/单段）：
            // 总长 < min 单段；总长 ∈ (max, 2min) 两段均分可 < min；
            // min/max 太接近（如 69~70、总长 141）同样不可行。
            final totalU = math.max(1, (total * f - 1e-9).ceil());
            final n = (totalU + hiU - 1) ~/ hiU;
            if (n * loU <= totalU) {
              for (final s in plan) {
                expect(s, greaterThanOrEqualTo(lo - 1e-9), reason: ctx);
              }
            }
          }
        }
      }
    });

    test('总长 75/85（40~70）：两段均分/可行区间，不再并成一段超 max', () {
      for (var seed = 0; seed < 100; seed++) {
        final p75 = PoleSpacing.plan(75, 40, 70, 0, math.Random(seed));
        expect(p75.length, 2);
        expect(p75.every((s) => s <= 70), isTrue, reason: '$p75');
        final p85 = PoleSpacing.plan(85, 40, 70, 0, math.Random(seed));
        expect(p85.length, 2);
        expect(p85.every((s) => s >= 40 && s <= 45), isTrue, reason: '$p85');
      }
    });

    test('draw 取整不越 max', () {
      for (var seed = 0; seed < 200; seed++) {
        expect(
          PoleSpacing.draw(40, 69.6, 0, math.Random(seed)),
          lessThanOrEqualTo(69.6),
        );
        expect(
          PoleSpacing.draw(40.2, 40.8, 0, math.Random(seed)),
          lessThanOrEqualTo(40.8),
        );
      }
    });

    test('resampleBySpacings 差额尾段拆分，实际段距不超最大档距', () {
      // 约 300m 直线，档距只给 [70]：旧实现尾段一次追加约 230m。
      final pts = [
        _p('', 1, 32.0, 114.0, typeId: 'track'),
        _p('', 2, 32.0027, 114.0, typeId: 'track'),
      ];
      final out = TrackToRoute.resampleBySpacings(pts, [70]);
      expect(out.last, [32.0027, 114.0]);
      for (var i = 1; i < out.length; i++) {
        final d = GeoUtil.haversine(
          out[i - 1][0],
          out[i - 1][1],
          out[i][0],
          out[i][1],
        );
        expect(d, lessThanOrEqualTo(70.5), reason: '第 $i 段 $d');
      }
    });

    test('轨迹随意布杆 40~70：实际段距与显示值都不超 70', () {
      // 约 85m 轨迹（旧 plan 会并成一段 85m）
      final track = [
        _p('', 1, 32.0, 114.0, typeId: 'track'),
        _p('', 2, 32.000765, 114.0, typeId: 'track'),
      ];
      for (var seed = 0; seed < 20; seed++) {
        final poles = TrackToRoute.toPoles(
          track,
          simplifyTolM: 0,
          randomMinM: 40,
          randomMaxM: 70,
          decimals: 0,
          random: math.Random(seed),
        );
        expect(poles.length, greaterThanOrEqualTo(3), reason: 'seed=$seed');
        for (var i = 1; i < poles.length; i++) {
          expect(poles[i].distanceM, lessThanOrEqualTo(70));
          final d = GeoUtil.haversine(
            poles[i - 1].lat,
            poles[i - 1].lon,
            poles[i].lat,
            poles[i].lon,
          );
          expect(d, lessThanOrEqualTo(70.5), reason: 'seed=$seed 第$i段 $d');
        }
      }
    });
  });

  group('geo 修正', () {
    test('BD-09 用 x_pi：已知向量 + 往返', () {
      // coordtransform 标准例：GCJ(39.915,116.404) → BD 约
      // (39.921337, 116.410369)
      final bd = GeoConvert.gcj02ToBd09(39.915, 116.404);
      expect(bd[0], closeTo(39.921337, 1e-5));
      expect(bd[1], closeTo(116.410369, 1e-5));
      final back = GeoConvert.bd09ToGcj02(bd[0], bd[1]);
      expect(back[0], closeTo(39.915, 1e-5));
      expect(back[1], closeTo(116.404, 1e-5));
    });

    test('simplify 用点到线段距离（投影在段外不误删）', () {
      // A(0,0) → P(东20m,北1m) → B(东10m,0)：P 到直线 AB 垂距 1m，
      // 到线段 AB 距离约 10m。容差 5m 时 P 必须保留。
      const mPerDegLon = 111320.0 * 0.8480; // cos32°≈0.848
      final pts = [
        _p('', 1, 32.0, 114.0, typeId: 'track'),
        _p(
          '',
          2,
          32.0 + 1 / 110540.0,
          114.0 + 20 / mPerDegLon,
          typeId: 'track',
        ),
        _p('', 3, 32.0, 114.0 + 10 / mPerDegLon, typeId: 'track'),
      ];
      expect(TrackToRoute.simplify(pts, 5).length, 3);
    });

    test('parseCoordInput 拒 NaN/Infinity', () {
      expect(GeoUtil.parseCoordInput('NaN,114.08'), isNull);
      expect(GeoUtil.parseCoordInput('32.13,NaN'), isNull);
      expect(GeoUtil.parseCoordInput('Infinity,114.08'), isNull);
      expect(GeoUtil.parseCoordInput('32.13,114.08'), isNotNull);
    });

    test('手写 km 按千米解析；distanceM 非正/NaN 回退几何距离', () {
      final a = _p('g', 1, 32.0, 114.0);
      final b = _p('g', 2, 32.001, 114.0)..distLabel = '埋1.05km';
      expect(GeoUtil.segLenLabelFirst(a, b), closeTo(1050, 1e-9));
      b.distLabel = '埋1.05公里';
      expect(GeoUtil.segLenLabelFirst(a, b), closeTo(1050, 1e-9));
      b.distLabel = '架42';
      expect(GeoUtil.segLenLabelFirst(a, b), 42);
      final geo = GeoUtil.haversine(a.lat, a.lon, b.lat, b.lon);
      for (final dm in [0.0, -5.0, double.nan, double.infinity]) {
        b.distLabel = '';
        b.distanceM = dm;
        expect(
          GeoUtil.segLenLabelFirst(a, b),
          closeTo(geo, 1e-9),
          reason: 'distanceM=$dm',
        );
        expect(GeoUtil.segLenManualFirst(a, b), closeTo(geo, 1e-9));
        final segs = RouteSegment.build([a, b]);
        expect(segs.single.lengthM, closeTo(geo, 1e-9), reason: 'dm=$dm');
        expect(segs.single.manualLength, isFalse);
      }
    });
  });

  group('GBK 不可映射字符', () {
    test('emoji/€ 替换为 ?，字节全 ≤255，结构换行保留', () {
      final bytes = gbkEncodeBytes('杆😀路€\n第二行');
      expect(bytes.every((b) => b >= 0 && b <= 255), isTrue);
      expect(gbkDecodeBytes(bytes), '杆?路?\n第二行');
      // 全可映射时与旧行为一致（往返不变）
      expect(gbkDecodeBytes(gbkEncodeBytes('信阳杆路 GYTS-48芯')), '信阳杆路 GYTS-48芯');
    });
  });

  group('CSV 转义', () {
    test('公式注入前缀、\\r 引用、splitterRatio 转义', () async {
      final f = await CsvExporter.exportPoles('t', [
        _p('', 1, 32.0, 114.0, name: '=cmd'),
        _p('', 2, 32.001, 114.0, name: 'a\rb'),
        _p('', 3, 32.002, 114.0, name: '@x'),
      ]);
      final text = await f.readAsString();
      expect(text, contains("'=cmd,"));
      expect(text, contains('"a\rb",'));
      expect(text, contains("'@x,"));

      final cross = _p('', 1, 32.0, 114.0, typeId: 'crossbox', name: '光交');
      final split = _p('', 2, 32.001, 114.0, typeId: 'splitterbox', name: '分光箱')
        ..topoParentId = cross.id
        ..splitterRatio = '=1:8,evil';
      final (coreFile, _) = await CsvExporter.exportCoreTable('t', [
        cross,
        split,
      ]);
      final core = await coreFile.readAsString();
      // 汇总行 splitterRatio 必须转义+引用，不能裸写造成列错位/公式注入
      expect(core, contains('"\'=1:8,evil"'));
      expect(core, isNot(contains('\n分光箱,=1:8,evil,')));
    });
  });

  group('单点链 / KML NaN', () {
    test('GeoJSON 单点链写 Point，不写 1 坐标 LineString', () {
      final doc = GeojsonExporter.buildDocument(
        name: 't',
        labels: [
          _p('solo', 1, 32.0, 114.0),
          _p('g', 1, 32.001, 114.0),
          _p('g', 2, 32.002, 114.0),
        ],
      );
      final feats = (doc['features'] as List).cast<Map<String, dynamic>>();
      for (final f in feats) {
        final g = f['geometry'] as Map<String, dynamic>;
        if (g['type'] == 'LineString') {
          expect((g['coordinates'] as List).length, greaterThanOrEqualTo(2));
        }
      }
      expect(
        feats.where((f) => (f['geometry'] as Map)['type'] == 'Point').length,
        1,
      );
    });

    test('CadCraft DXF 单点链写 POINT，不写 1 顶点 LWPOLYLINE', () {
      final solo = CadcraftDxfExporter.build(
        name: 't',
        labels: [_p('solo', 1, 32.0, 114.0)],
      );
      expect(solo.text, contains('0\nPOINT\n'));
      expect(solo.text, isNot(contains('LWPOLYLINE')));
      final pair = CadcraftDxfExporter.build(
        name: 't',
        labels: [_p('g', 1, 32.0, 114.0), _p('g', 2, 32.001, 114.0)],
      );
      expect(pair.text, contains('90\n2\n'));
    });

    test('KML 导入拒 NaN 坐标', () {
      const xml = '''
<kml><Document>
<Placemark><name>坏点</name><Point><coordinates>NaN,32.13,0</coordinates></Point></Placemark>
<Placemark><name>好点</name><Point><coordinates>114.08,32.13,0</coordinates></Point></Placemark>
<Placemark><name>线</name><LineString><coordinates>114.08,32.13 NaN,NaN 114.09,32.14</coordinates></LineString></Placemark>
</Document></kml>''';
      final r = KmlImporter.parse(xml);
      expect(r, isNotNull);
      expect(r!.pointCount, 1);
      expect(r.labels.every((l) => l.lat.isFinite && l.lon.isFinite), isTrue);
    });
  });

  group('索引损坏回退与边界', () {
    Uint8List buildingBytes({double cell = 0.01, int compLen = 5}) {
      final bytes = Uint8List(44 + 16 + 8);
      final bd = ByteData.sublistView(bytes);
      bytes.setRange(0, 4, 'OVBL'.codeUnits);
      bd.setFloat32(8, cell, Endian.little);
      bd.setFloat32(12, 114.0, Endian.little);
      bd.setFloat32(16, 32.0, Endian.little);
      bd.setUint32(20, 1, Endian.little);
      bd.setUint32(24, 1, Endian.little);
      bd.setUint64(28, 44, Endian.little);
      bd.setUint64(36, 60, Endian.little);
      bd.setUint64(44, 0, Endian.little); // block offset
      bd.setUint32(52, compLen, Endian.little);
      bytes.fillRange(60, 68, 0x78); // 非 gzip 数据
      return bytes;
    }

    Uint8List roadBytes({double cell = 0.01}) {
      final bytes = Uint8List(60 + 16 + 8);
      final bd = ByteData.sublistView(bytes);
      bytes.setRange(0, 4, 'OVRD'.codeUnits);
      bd.setFloat32(8, cell, Endian.little);
      bd.setFloat32(12, 114.0, Endian.little);
      bd.setFloat32(16, 32.0, Endian.little);
      bd.setUint32(20, 1, Endian.little);
      bd.setUint32(24, 1, Endian.little);
      bd.setUint64(28, 60, Endian.little);
      bd.setUint64(36, 76, Endian.little);
      bd.setUint64(44, 76, Endian.little);
      bd.setUint64(52, 0, Endian.little);
      bd.setUint64(60, 0, Endian.little);
      bd.setUint32(68, 5, Endian.little);
      bytes.fillRange(76, 84, 0x78);
      return bytes;
    }

    test('cell=NaN 解析返回 null（调用方回退）', () {
      expect(BuildingIndex.parse(buildingBytes(cell: double.nan)), isNull);
      expect(RoadIndex.parse(roadBytes(cell: double.nan)), isNull);
      expect(BuildingIndex.parse(buildingBytes(cell: -1)), isNull);
      // 截断头（40~43 字节）返回 null 不抛错
      expect(
        BuildingIndex.parse(Uint8List.sublistView(buildingBytes(), 0, 42)),
        isNull,
      );
    });

    test('损坏块 query 不抛错返回空；NaN/反转 bbox 返回空', () {
      final b = BuildingIndex.parse(buildingBytes())!;
      expect(b.query(114.0, 32.0, 114.01, 32.01), isEmpty);
      expect(b.query(double.nan, 32.0, 114.01, 32.01), isEmpty);
      expect(b.query(114.01, 32.0, 114.0, 32.01), isEmpty);
      final r = RoadIndex.parse(roadBytes())!;
      expect(r.query(114.0, 32.0, 114.01, 32.01), isEmpty);
      expect(r.query(114.0, double.nan, 114.01, 32.01), isEmpty);
      expect(r.query(114.0, 32.01, 114.01, 32.0), isEmpty);
    });
  });

  group('basemap/DXF 几何', () {
    test('线段缓存指纹含全部坐标：挪中间点后距离更新', () {
      final labels = [
        _p('g', 1, 32.0, 114.0),
        _p('g', 2, 32.0, 114.005),
        _p('g', 3, 32.0, 114.01),
      ];
      expect(BasemapFetcher.distToRouteM(labels, 32.0, 114.005), lessThan(1));
      labels[1].lat = 32.01; // 同 id、同点数，只挪中间点
      expect(
        BasemapFetcher.distToRouteM(labels, 32.0, 114.005),
        greaterThan(300),
      );
    });

    test('图层表含 DianLi/ShuiXi', () {
      expect(DxfLayers.byName('DianLi'), isNotNull);
      expect(DxfLayers.byName('ShuiXi'), isNotNull);
      expect(DxfLayers.basemap, containsAll(['DianLi', 'ShuiXi']));
    });

    test('图幅 bbox 单位：1000m 线路 1:3000 不放大到 3.4km', () {
      final dLon = 1000 / (111320.0 * math.cos(32 * math.pi / 180));
      final labels = [_p('g', 1, 32.0, 114.0), _p('g', 2, 32.0, 114.0 + dLon)];
      final bbox = DxfExporter.coverageBboxFor(labels, null, 3000)!;
      final widthM =
          (bbox[3] - bbox[1]) * 111320.0 * math.cos(32 * math.pi / 180);
      expect(widthM, greaterThan(1000));
      expect(widthM, lessThan(1600), reason: 'bbox 宽 ${widthM}m');
    });

    test('走廊模式 extras 透传：电力/水系画出且报告计数正确', () async {
      final labels = [_p('g', 1, 32.0, 114.0), _p('g', 2, 32.001, 114.0)];
      final bm = BasemapData(
        roads: const [],
        buildings: const [],
        places: const [],
        extras: const [
          ExtraPoly(
            [
              [32.0002, 113.9998],
              [32.0008, 114.0002],
            ],
            'power',
            '10kV',
          ),
          ExtraPoly(
            [
              [32.0002, 114.0002],
              [32.0008, 113.9998],
            ],
            'water',
            '沟渠',
          ),
        ],
        report: const BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, count: 0),
          buildings: DatasetReport(FetchState.ok, count: 0),
          places: DatasetReport(FetchState.ok, count: 0),
          extras: DatasetReport(FetchState.ok, source: 'osm', count: 2),
        ),
      );
      final r = await DxfExporter.export(
        name: 'extras',
        labels: labels,
        includeSurroundings: true,
        basemap: bm,
        clipInjectedBasemap: true,
        rangeM: 50,
        fixedScale: 3000,
      );
      final text = gbkDecodeBytes(await r.file.readAsBytes());
      expect(text, contains('8\nDianLi\n'));
      expect(text, contains('8\nShuiXi\n'));
      expect(text, contains('2\nDianLi\n')); // 图层表定义
      expect(text, contains('2\nShuiXi\n'));
      expect(r.report!.extras.state, FetchState.ok);
      expect(r.report!.extras.count, greaterThanOrEqualTo(2));
    });

    test('图例块基点 0,0（非对称块不双重偏移）', () async {
      LabelType.installCatalog(
        SymbolCatalog.fromTextSync(
          File('assets/dxf/lispblock.dxf').readAsStringSync(),
        ),
      );
      expect(LabelType.fromId('lx001').isBlock, isTrue);
      final r = await DxfExporter.export(
        name: 'legend',
        labels: [_p('', 1, 32.0, 114.0, typeId: 'lx001')],
        fixedScale: 3000,
      );
      final text = gbkDecodeBytes(await r.file.readAsBytes());
      expect(text, contains('2\nlx001\n70\n0\n10\n0.000\n20\n0.000\n'));
    });

    test('拉直配线主线用里程坐标（1:3000 下跨度 500 而非 166）', () async {
      final dLon100 = 100 / (111320.0 * math.cos(32 * math.pi / 180));
      final labels = [
        for (var i = 0; i <= 6; i++) _p('g', i + 1, 32.0, 114.0 + dLon100 * i),
      ];
      final cross = _p('', 20, 32.0, 114.0, typeId: 'crossbox', name: '光交');
      final split =
          _p(
              '',
              21,
              32.0,
              114.0 + dLon100 * 3,
              typeId: 'splitterbox',
              name: '分光箱',
            )
            ..topoParentId = cross.id
            ..splitterRatio = '1:8';
      labels.addAll([cross, split]);
      final r = await DxfExporter.export(
        name: 'wiring',
        labels: labels,
        straightenedWiring: true,
        fixedScale: 3000,
        version: DxfVersion.r2000,
      );
      final text = gbkDecodeBytes(await r.file.readAsBytes());
      var maxSpan = 0.0;
      for (final ent in text.split('0\nLWPOLYLINE\n').skip(1)) {
        if (!ent.contains('8\nPeiXianTu\n')) continue;
        if (!ent.contains('43\n0.600\n')) continue;
        final nPts = int.parse(
          RegExp(r'90\n(\d+)\n').firstMatch(ent)!.group(1)!,
        );
        final xs = RegExp(r'10\n(-?[0-9.]+)\n20\n')
            .allMatches(ent)
            .take(nPts)
            .map((m) => double.parse(m.group(1)!))
            .toList();
        if (xs.length >= 2) {
          maxSpan = math.max(
            maxSpan,
            xs.reduce(math.max) - xs.reduce(math.min),
          );
        }
      }
      expect(maxSpan, closeTo(500, 1), reason: '主线跨度 $maxSpan');
    });
  });
}
