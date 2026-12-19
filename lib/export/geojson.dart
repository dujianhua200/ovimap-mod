import 'dart:convert';
import 'dart:io';

import '../geo/mercator.dart';
import '../models/label_type.dart';
import '../models/map_label.dart';
import '../services/store.dart';

/// CadCraft 联动 GeoJSON 导出（ovimap → CadCraft），Schema 见
/// `docs/cadcraft-link.md` §2（定稿 v1.0，与 CadCraft 侧文档字节一致）。
///
/// 要点（与初版实现不同的纠正，均以文档为准）：
/// - 文件名 `<工程名>.ovimap.geojson`（UTF-8）；
/// - 顶层三个外来成员：`ovimap_georef`（`projection = "OVIMAP_SPHERICAL_TM"`，
///   其余字段见 §2.2）/ `ovimap_meta`（`schema_version = "1.0"`）/
///   `ovimap_deletes`（ovimap 导出恒为 `[]` + `delete_mode = "none"`）；
/// - 原点 = 工程包围盒中心 `((minLat+maxLat)/2, (minLon+maxLon)/2)`（§3.1），
///   不是均值；
/// - 坐标全精度写出（`jsonEncode` 最短往返表示），**禁止 7 位小数截断**（§2.8）；
/// - 轨迹 = `LineString` + `vertices[]`（与坐标一一对齐的对象数组），闭合链
///   写 `closed: true` 且坐标首尾重复；**没有** `point_ids` 等平行数组；
/// - `timestamps` 恒为 `null`（`MapLabel` 没有逐点时间戳字段，绝不编造，§2.5.2）；
/// - `created_at` / `updated_at` 取工程级时间（缺失则 `null`），CadCraft 原生
///   要素用导入时保存的值（§2.7），绝不逐要素编造；
/// - `photos[]` 仅 basename；含 `/` `\` `..` 的条目丢弃；
/// - ovimap-mod 的 `MapLabel` 无 `extra` 透传袋：无 CadCraft 原生照片钉、
///   无未知属性透传（§2.6 在本仓库不适用，导出字段与主线一致）。
///
/// 坐标一律 **WGS-84 经纬度**，顺序 `[lon, lat]`（RFC 7946）。
/// 存储坐标本身就是 WGS-84（图源 `datum` 只影响显示换算），导出时不做 GCJ-02 转换。
class GeojsonExporter {
  GeojsonExporter._();

  /// 工程中心 = 包围盒中心（文档 §3.1）；空集 → (0, 0)。
  static List<double> centerOf(List<MapLabel> labels) {
    if (labels.isEmpty) return [0, 0];
    var minLat = labels.first.lat;
    var maxLat = labels.first.lat;
    var minLon = labels.first.lon;
    var maxLon = labels.first.lon;
    for (final l in labels) {
      if (l.lat < minLat) minLat = l.lat;
      if (l.lat > maxLat) maxLat = l.lat;
      if (l.lon < minLon) minLon = l.lon;
      if (l.lon > maxLon) maxLon = l.lon;
    }
    return [(minLat + maxLat) / 2, (minLon + maxLon) / 2];
  }

  /// 构建 GeoJSON 文档（纯函数，便于单测；不写盘）。
  ///
  /// [projectCreatedAt]/[projectUpdatedAt] 为工程级时间
  /// （`collection_<cid>.json` 的 `createdAt` / 同步元数据 `updatedAt`），
  /// 缺失则写 `null`；[exportedAt] 缺省为当前时刻（UTC）。
  static Map<String, dynamic> buildDocument({
    required String name,
    required List<MapLabel> labels,
    String? sourceCollectionId,
    DateTime? projectCreatedAt,
    DateTime? projectUpdatedAt,
    DateTime? exportedAt,
  }) {
    final center = centerOf(labels);
    final features = <Map<String, dynamic>>[];

    final chains = buildLabelChains(labels);
    final chainedIds = <String>{};
    for (final chain in chains) {
      // 单点链不成线：LineString 至少 2 个坐标（RFC 7946），
      // 1 坐标的 LineString 是非法几何。单点按普通点要素写出。
      if (chain.length < 2) continue;
      for (final p in chain) {
        chainedIds.add(p.id);
      }
    }
    for (final chain in chains) {
      if (chain.length < 2) continue;
      features.add(_trackFeature(
        chain,
        projectName: name,
        projectCreatedAt: projectCreatedAt,
        projectUpdatedAt: projectUpdatedAt,
      ));
    }
    for (final l in labels) {
      if (chainedIds.contains(l.id)) continue;
      features.add(_pointFeature(
        l,
        projectCreatedAt: projectCreatedAt,
        projectUpdatedAt: projectUpdatedAt,
      ));
    }

    return {
      'type': 'FeatureCollection',
      'ovimap_georef': {
        'projection': 'OVIMAP_SPHERICAL_TM',
        'source_crs': 'WGS84',
        'origin_lat': center[0],
        'origin_lon': center[1],
        'central_meridian': center[1],
        'scale_factor': 1.0,
        'false_easting': 0.0,
        'false_northing': 0.0,
        'radius': SphericalMercator.radius,
        'units': 'metre',
      },
      'ovimap_meta': {
        'schema_version': '1.0',
        'exporter': 'ovimap',
        'exported_at':
            (exportedAt ?? DateTime.now()).toUtc().toIso8601String(),
        'source_collection_id': sourceCollectionId ?? '',
        'source_collection_name': name,
        'delete_mode': 'none',
      },
      'ovimap_deletes': const <String>[],
      'features': features,
    };
  }

  /// 构建并序列化（`jsonEncode` 可直接写盘；Dart `jsonEncode` 对 double
  /// 用最短往返表示，满足 §2.8 全精度要求）。
  static String buildString({
    required String name,
    required List<MapLabel> labels,
    String? sourceCollectionId,
    DateTime? projectCreatedAt,
    DateTime? projectUpdatedAt,
    DateTime? exportedAt,
  }) =>
      jsonEncode(buildDocument(
        name: name,
        labels: labels,
        sourceCollectionId: sourceCollectionId,
        projectCreatedAt: projectCreatedAt,
        projectUpdatedAt: projectUpdatedAt,
        exportedAt: exportedAt,
      ));

  /// 导出到导出目录（与 KML 导出同一落点），返回文件。
  static Future<File> export(
    String name,
    List<MapLabel> labels, {
    String? sourceCollectionId,
    DateTime? projectCreatedAt,
    DateTime? projectUpdatedAt,
    DateTime? exportedAt,
  }) async {
    final dir = await LabelStore.instance.exportDir();
    final f = File('${dir.path}/${sanitizeName(name)}.ovimap.geojson');
    await robustWriteAsString(
        f,
        buildString(
          name: name,
          labels: labels,
          sourceCollectionId: sourceCollectionId,
          projectCreatedAt: projectCreatedAt,
          projectUpdatedAt: projectUpdatedAt,
          exportedAt: exportedAt,
        ));
    return f;
  }

  // ---- 要素 ----

  /// 单点要素：marker | label（文字）。
  static Map<String, dynamic> _pointFeature(
    MapLabel l, {
    required DateTime? projectCreatedAt,
    required DateTime? projectUpdatedAt,
  }) {
    final kind = _kindOf(l);
    final type = LabelType.fromId(l.typeId);
    final props = <String, dynamic>{
      'ovimap_id': l.id,
      'name': l.typeId == 'text'
          ? l.name
          : (l.name.isNotEmpty ? l.name : type.name),
      'note': l.note,
      'kind': kind,
      'type': l.typeId,
      'symbol': type.symbol,
      'created_at': _createdAtOf(l, projectCreatedAt),
      'updated_at': _updatedAtOf(l, projectUpdatedAt),
      'photos': _photosOf(l),
    };
    _writeBusinessProps(props, l);
    return {
      'type': 'Feature',
      'properties': props,
      'geometry': {
        'type': 'Point',
        'coordinates': [l.lon, l.lat],
      },
    };
  }

  /// 轨迹要素：LineString + `vertices[]`；闭合链 `closed: true` 且坐标首尾重复。
  static Map<String, dynamic> _trackFeature(
    List<MapLabel> chain, {
    required String projectName,
    required DateTime? projectCreatedAt,
    required DateTime? projectUpdatedAt,
  }) {
    final first = chain.first;
    // 闭合：链首点 closedArea 为真（§2.5.2），此时坐标首尾重复。
    final closed = first.closedArea;
    final coords = [
      for (final p in chain) [p.lon, p.lat],
    ];
    final verts = [for (final p in chain) _vertexOf(p)];
    if (closed) {
      coords.add([first.lon, first.lat]);
      // vertices 与坐标一一对齐：闭合点重复首顶点对象。
      verts.add(_vertexOf(first));
    }
    final props = <String, dynamic>{
      'ovimap_id': first.lineGroupId,
      'name': first.name.isNotEmpty ? first.name : projectName,
      'note': first.note,
      'kind': 'track',
      'type': 'track',
      'seq': first.seq,
      'line_group': first.lineGroupId,
      'closed': closed,
      'timestamps': null,
      'vertices': verts,
      'created_at': _createdAtOf(first, projectCreatedAt),
      'updated_at': _updatedAtOf(first, projectUpdatedAt),
    };
    return {
      'type': 'Feature',
      'properties': props,
      'geometry': {
        'type': 'LineString',
        'coordinates': coords,
      },
    };
  }

  /// 轨迹顶点对象（§2.5.2）：与坐标一一对齐，承载顶点身份与业务字段。
  static Map<String, dynamic> _vertexOf(MapLabel p) {
    final v = <String, dynamic>{
      'ovimap_id': p.id,
      'name': p.name,
      'type': p.typeId,
      'note': p.note,
      'seq': p.seq,
      'photos': _photosOf(p),
    };
    _writeBusinessProps(v, p);
    return v;
  }

  // ---- 字段 ----

  /// kind 推导（§2.5.1）：链成员不单独成要素；
  /// `typeId == 'text'` → label；其余 → marker。
  /// （主线的 photo kind 依赖 `extra` 透传袋，ovimap-mod 无此字段，不导出。）
  static String _kindOf(MapLabel l) {
    if (l.typeId == 'text') return 'label';
    return 'marker';
  }

  /// 原生可选业务字段（§2.3.2）：仅当值非默认时写出。
  static void _writeBusinessProps(Map<String, dynamic> props, MapLabel l) {
    props['seq'] = l.seq;
    // distanceM 只写有限正数：NaN 会让 jsonEncode 直接抛错，
    // ≤0 与段距口径（视为未填）一致不写。
    if (l.distanceM != null && l.distanceM!.isFinite && l.distanceM! > 0) {
      props['distanceM'] = l.distanceM;
    }
    if (l.distLabel.isNotEmpty) props['distLabel'] = l.distLabel;
    if (l.segKind != 0) props['segKind'] = l.segKind;
    if (l.segCable.isNotEmpty) props['segCable'] = l.segCable;
    if (l.slackM > 0) props['slackM'] = l.slackM;
    if (l.holes > 0) props['holes'] = l.holes;
    if (l.usedHoles > 0) props['usedHoles'] = l.usedHoles;
    if (l.splitterRatio.isNotEmpty) props['splitterRatio'] = l.splitterRatio;
    if (l.topoParentId.isNotEmpty) props['topoParentId'] = l.topoParentId;
    if (l.cableSpec.isNotEmpty) props['cableSpec'] = l.cableSpec;
    if (l.cableCores > 0) props['cableCores'] = l.cableCores;
    // v3.57 通信表单字段透传（附件只带元数据，二进制永不进文件）
    if (l.poleHeightM > 0) props['poleHeightM'] = l.poleHeightM;
    if (l.guyCount > 0) props['guyCount'] = l.guyCount;
    if (l.guyKind.isNotEmpty) props['guyKind'] = l.guyKind;
    if (l.jointModel.isNotEmpty) props['jointModel'] = l.jointModel;
    if (l.jointCores > 0) props['jointCores'] = l.jointCores;
    if (l.portTotal > 0) props['portTotal'] = l.portTotal;
    if (l.portUsed > 0) props['portUsed'] = l.portUsed;
    if (l.attachments.isNotEmpty) {
      props['attachments'] = [
        for (final a in l.attachments)
          {
            'file': a.file.split(RegExp(r'[\\/]')).last,
            'kind': a.kind,
            'caption': a.caption,
            'ts': a.ts,
          }
      ];
    }
  }

  /// `photos[]`：仅 basename（取 photoPaths 的最后一段；照片二进制永不进文件）。
  static List<String> _photosOf(MapLabel l) {
    final out = <String>[];
    for (final p in l.photoPaths) {
      final base = p.split(RegExp(r'[\\/]')).last;
      if (base.isEmpty || base == '..') continue;
      if (!out.contains(base)) out.add(base);
    }
    return out;
  }

  /// created_at / updated_at（§2.7）：用工程级时间，缺失则 null；
  /// 绝不逐要素编造。（主线 CadCraft 原生要素的保存值依赖 `extra`，
  /// ovimap-mod 无此字段，不适用。）
  static String? _createdAtOf(MapLabel l, DateTime? projectCreatedAt) =>
      projectCreatedAt?.toUtc().toIso8601String();

  static String? _updatedAtOf(MapLabel l, DateTime? projectUpdatedAt) =>
      projectUpdatedAt?.toUtc().toIso8601String();
}
