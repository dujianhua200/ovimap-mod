// v3.54 CadCraft 联动发送（ovimap-mod 移植）：
// - GeoJSON 文档构建（标签+轨迹+标记，稳定 ID，地理参照原点=包围盒中心）
// - 球面横轴墨卡托正/逆算往返
// - CadcraftSend.generate 同时产出 .ovimap.geojson + .ovimap.dxf
// - SyncApi.headerSafeValue 中文设备名（主线 2026-12-02 抓到的真 bug）
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/cadcraft_send.dart';
import 'package:ovimap/export/dxf_validate.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/export/gbk_util.dart';
import 'package:ovimap/export/geojson.dart';
import 'package:ovimap/geo/mercator.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/sync/sync_api.dart';

/// 样例工程：2 标记 + 1 轨迹（3 顶点）+ 1 文字标签。
List<MapLabel> sampleProject() => [
      MapLabel(
        id: 'm1',
        typeId: 'pole',
        seq: 1,
        lat: 32.1301,
        lon: 114.0814,
        name: '杆1',
        segCable: 'GYTS-24B1',
        slackM: 15,
      ),
      MapLabel(
        id: 'm2',
        typeId: 'box',
        seq: 2,
        lat: 32.1311,
        lon: 114.0824,
        name: '箱1',
        holes: 4,
        usedHoles: 2,
      ),
      MapLabel(
        id: 't1',
        typeId: 'pole',
        seq: 3,
        lat: 32.1321,
        lon: 114.0834,
        name: '轨迹起点',
        lineGroupId: 'g1',
      ),
      MapLabel(
        id: 't2',
        typeId: 'pole',
        seq: 4,
        lat: 32.1331,
        lon: 114.0844,
        lineGroupId: 'g1',
      ),
      MapLabel(
        id: 't3',
        typeId: 'pole',
        seq: 5,
        lat: 32.1341,
        lon: 114.0854,
        lineGroupId: 'g1',
      ),
      MapLabel(
        id: 'x1',
        typeId: 'text',
        seq: 6,
        lat: 32.1351,
        lon: 114.0864,
        name: '何铺联通基站',
      ),
    ];

void main() {
  group('GeoJSON 文档构建', () {
    test('要素分类与稳定 ID（轨迹/标记/标签）', () {
      final doc = GeojsonExporter.buildDocument(
        name: '测试工程',
        labels: sampleProject(),
        sourceCollectionId: 'c1',
      );
      expect(doc['type'], 'FeatureCollection');
      final features = doc['features'] as List;
      // 1 轨迹 + 2 标记 + 1 标签 = 4；轨迹顶点不单独成要素。
      expect(features, hasLength(4));

      final byKind = <String, List<Map<String, dynamic>>>{};
      for (final f in features) {
        final m = Map<String, dynamic>.from(f as Map);
        final p = Map<String, dynamic>.from(m['properties'] as Map);
        (byKind[p['kind'] as String] ??= []).add(m);
      }
      expect(byKind['track'], hasLength(1));
      expect(byKind['marker'], hasLength(2));
      expect(byKind['label'], hasLength(1));

      final track = byKind['track']!.single;
      final tp = Map<String, dynamic>.from(track['properties'] as Map);
      expect(tp['ovimap_id'], 'g1');
      expect(tp['timestamps'], isNull);
      final verts = tp['vertices'] as List;
      expect(verts, hasLength(3));
      expect(
          [for (final v in verts) (v as Map)['ovimap_id']], ['t1', 't2', 't3']);
      final tg = Map<String, dynamic>.from(track['geometry'] as Map);
      expect(tg['type'], 'LineString');
      expect(tg['coordinates'], hasLength(3));

      final markers = byKind['marker']!;
      final m1 = markers
          .map((m) => Map<String, dynamic>.from(m['properties'] as Map))
          .singleWhere((p) => p['ovimap_id'] == 'm1');
      expect(m1['segCable'], 'GYTS-24B1');
      expect(m1['slackM'], 15.0);
    });

    test('地理参照原点 = 包围盒中心；坐标 [lon, lat] 全精度', () {
      final labels = sampleProject();
      final doc =
          GeojsonExporter.buildDocument(name: '测试工程', labels: labels);
      final georef = Map<String, dynamic>.from(doc['ovimap_georef'] as Map);
      expect(georef['projection'], 'OVIMAP_SPHERICAL_TM');
      expect(georef['origin_lat'], closeTo((32.1301 + 32.1351) / 2, 1e-12));
      expect(georef['origin_lon'], closeTo((114.0814 + 114.0864) / 2, 1e-12));

      final features = doc['features'] as List;
      final label = features
          .map((f) => Map<String, dynamic>.from(f as Map))
          .singleWhere((m) =>
              (m['properties'] as Map)['kind'] == 'label');
      final g = Map<String, dynamic>.from(label['geometry'] as Map);
      expect(g['coordinates'], [114.0864, 32.1351]);
    });

    test('序列化后可解析且要素数一致', () {
      final s = GeojsonExporter.buildString(
          name: '测试工程', labels: sampleProject(), sourceCollectionId: 'c1');
      final doc = jsonDecode(s) as Map<String, dynamic>;
      expect((doc['features'] as List), hasLength(4));
      expect((doc['ovimap_meta'] as Map)['schema_version'], '1.0');
      expect(doc['ovimap_deletes'], isEmpty);
    });
  });

  group('球面横轴墨卡托', () {
    test('正/逆算往返误差 ≤1e-9°', () {
      const oLat = 32.1326, oLon = 114.0839;
      for (final p in [
        [32.1301, 114.0814],
        [32.20, 114.15],
        [32.05, 114.00],
      ]) {
        final xy = SphericalMercator.forward(p[0], p[1],
            originLat: oLat, originLon: oLon);
        final back = SphericalMercator.inverse(xy[0], xy[1],
            originLat: oLat, originLon: oLon);
        expect((back[0] - p[0]).abs(), lessThan(1e-9));
        expect((back[1] - p[1]).abs(), lessThan(1e-9));
      }
    });
  });

  group('CadcraftSend.generate', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('v354_');
      LabelStore.instance.setBaseDirForTest(tmp);
    });
    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('同时生成 GeoJSON + DXF，DXF 结构合法且含地理参照与 ID', () async {
      final r = await CadcraftSend.generate(
          name: '测试工程', labels: sampleProject(), sourceCollectionId: 'c1');
      expect(await r.geojsonFile.exists(), isTrue);
      expect(await r.dxfFile.exists(), isTrue);
      expect(r.geojsonFile.path, endsWith('.ovimap.geojson'));
      expect(r.dxfFile.path, endsWith('.ovimap.dxf'));

      final gj = jsonDecode(await r.geojsonFile.readAsString())
          as Map<String, dynamic>;
      expect((gj['features'] as List), hasLength(4));

      final dxfText = gbkDecodeBytes(await r.dxfFile.readAsBytes());
      DxfStructureValidator.validate(dxfText, version: DxfVersion.r2000);
      expect(dxfText, contains('OVIMAP_GEOREF'));
      expect(dxfText, contains('m1'));
      expect(dxfText, contains('g1'));
    });

    test('空工程抛错，不产出半份', () async {
      expect(
        () => CadcraftSend.generate(name: '空', labels: const []),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('SyncApi.headerSafeValue', () {
    test('中文设备名百分号编码，ASCII 原样', () {
      expect(SyncApi.headerSafeValue('手机'), '%E6%89%8B%E6%9C%BA');
      expect(SyncApi.headerSafeValue('Pixel 8'), 'Pixel 8');
      expect(SyncApi.headerSafeValue('a%b'), 'a%25b');
    });
  });
}
