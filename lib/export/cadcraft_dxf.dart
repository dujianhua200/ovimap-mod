import 'dart:io';

import '../geo/mercator.dart';
import '../models/label_type.dart';
import '../models/map_label.dart';
import '../services/store.dart';
import 'dxf_validate.dart';
import 'dxf_version.dart';
import 'gbk_util.dart';
import 'geojson.dart';

/// CadCraft 联动 DXF 写出器（独立路径，见 `docs/cadcraft-link.md` §4）。
///
/// **与 ovimap 现有 DXF 出图（`DxfExporter`，等距圆柱近似）是两条不同的路径，
/// 不得混用（§3.6）：** 本写出器全部坐标用 §3 球面横轴墨卡托正算
/// （原点 = 工程包围盒中心，与 GeoJSON 导出同口径），现有 DXF 出图不含
/// 地理参照、不用本写出器；本写出器不画路由图/配线图/图框/底图，只写
/// 联动实体（POINT / TEXT / MTEXT / LWPOLYLINE）+ 地理参照。
///
/// 结构（R2000 / AC1015）：
/// - HEADER：`$INSUNITS = 6`（米）；
/// - TABLES：LAYER（`OVIMAP_MARKER/TRACK/LABEL/PHOTO` + `0`）+
///   APPID（`OVIMAP`，必须在任何 xdata 使用之前）+ STYLE（SimSun）；
/// - BLOCKS：仅 `*Model_Space`；
/// - ENTITIES：标记 → POINT + TEXT；轨迹 → LWPOLYLINE；标签 → TEXT/MTEXT；
///   照片 → POINT + TEXT 提示；每个联动实体末尾挂 xdata
///   （`1001 OVIMAP` + `1000 ovimap_id/name/kind/type`，§4.4）；
/// - OBJECTS：根字典 → `OVIMAP_GEOREF` 字典 → `GEOREF` XRECORD
///   （组码顺序固定，§4.3）+ 每个轨迹一条 `VERTICES_<lineGroupId>` XRECORD
///   （1070 顶点数 + 1000×N 顶点 id，按 LWPOLYLINE 顶点顺序）。
///
/// 写出前用 [DxfStructureValidator] 自检，结构不合法即抛错，绝不产出非法文件。
/// 文字用 GBK 字节写盘（中文 CAD 默认 ANSI_936 代码页）。
class CadcraftDxfExporter {
  CadcraftDxfExporter._();

  static String _fmt(double v) => v.toStringAsFixed(6);

  /// 构建 DXF 文本（纯函数，便于单测；不写盘）。
  static CadcraftDxfBuild build({
    required String name,
    required List<MapLabel> labels,
  }) {
    if (labels.isEmpty) throw Exception('杆路为空');
    final warnings = <String>[];

    // 地理参照原点 = 工程包围盒中心（与 GeoJSON 导出 centerOf 同口径）。
    final center = GeojsonExporter.centerOf(labels);
    final originLat = center[0];
    final originLon = center[1];

    // 句柄分配器（与现有 DXF 写出器同规则：起始 0x30，*Model_Space 固定 1F）。
    var handle = 0x30;
    String nextHandle() => (handle++).toRadixString(16).toUpperCase();

    List<double> toXY(double lat, double lon) =>
        SphericalMercator.forward(lat, lon,
            originLat: originLat, originLon: originLon);

    // ---- 收集实体（先算全部 XY，再写 HEADER 范围）----
    final entities = StringBuffer();
    var minX = double.infinity,
        minY = double.infinity,
        maxX = -double.infinity,
        maxY = -double.infinity;
    void track(double x, double y) {
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }

    // 轨迹链（统一口径 buildLabelChains，与地图/KML/GeoJSON 一致）。
    final chains = buildLabelChains(labels);
    final chainedIds = <String>{};
    for (final chain in chains) {
      // 单点链不成线：LWPOLYLINE 至少 2 个顶点，1 顶点是非法实体。
      // 单点按普通标记（POINT + TEXT）写出，与 GeoJSON 口径一致。
      if (chain.length < 2) continue;
      for (final p in chain) {
        chainedIds.add(p.id);
      }
    }

    // 校验 lineGroupId 可作 DXF 字典键（§4.3 / R2）：含非法字符 → 报错失败，
    // 不得静默改名（改名会破坏键 ↔ 轨迹的连接，导入时无法还原顶点 ID）。
    for (final chain in chains) {
      if (chain.length < 2) continue; // 单点链不写轨迹，无字典键
      final gid = chain.first.lineGroupId;
      if (_invalidDictKeyChars.hasMatch(gid)) {
        throw StateError(
            '轨迹 lineGroupId 含 DXF 字典键非法字符，无法导出联动 DXF：$gid');
      }
    }

    // ---- 标记 / 标签 / 照片钉 ----
    for (final l in labels) {
      if (chainedIds.contains(l.id)) continue;
      final xy = toXY(l.lat, l.lon);
      track(xy[0], xy[1]);
      // ovimap-mod 无 CadCraft 原生照片钉（无 extra 透传袋），kind 只分
      // label / marker；照片仍以 PHOTO: TEXT 提示附在标记旁（见下）。
      final kind = l.typeId == 'text' ? 'label' : 'marker';
      final xdata = _xdata(
        id: l.id,
        name: l.name,
        kind: kind,
        type: l.typeId,
        warnings: warnings,
      );
      if (kind == 'label') {
        // 标签：TEXT（内容 = 标签文本；含换行时用 MTEXT）。
        _appendLabelText(entities, nextHandle, xy, l.name, xdata);
        continue;
      }
      // 标记：POINT + TEXT（内容 = name，非空则用它，否则用类型符号）。
      _appendPoint(entities, nextHandle, 'OVIMAP_MARKER', xy, xdata);
      final type = LabelType.fromId(l.typeId);
      final text =
          l.name.isNotEmpty ? l.name : type.symbol;
      _appendText(
          entities, nextHandle, 'OVIMAP_MARKER', xy[0], xy[1] + 5, text, xdata);
      // 标记/顶点附带的照片：附加 TEXT 提示（内容 = PHOTO: <b1>, <b2>，位于要素下方）。
      final photoNames = _photoNames(l);
      if (photoNames.isNotEmpty) {
        _appendText(
          entities,
          nextHandle,
          'OVIMAP_PHOTO',
          xy[0],
          xy[1] - 5,
          'PHOTO: ${photoNames.join(', ')}',
          xdata,
        );
      }
    }

    // ---- 轨迹：LWPOLYLINE（顶点 = §3 正算 XY，按链顺序）----
    final trackVertexIds = <String, List<String>>{};
    for (final chain in chains) {
      if (chain.length < 2) continue; // 单点链已按标记写出
      final gid = chain.first.lineGroupId;
      var pts = [for (final p in chain) toXY(p.lat, p.lon)];
      var ids = [for (final p in chain) p.id];
      final closed = chain.first.closedArea;
      if (closed) {
        // 闭合：70 bit 1 且首尾点重复（§5.2）；VERTICES 同样重复首顶点 id。
        pts = [...pts, pts.first];
        ids = [...ids, ids.first];
      }
      for (final p in pts) {
        track(p[0], p[1]);
      }
      trackVertexIds[gid] = ids;
      final xdata = _xdata(
        id: gid,
        name: chain.first.name.isNotEmpty ? chain.first.name : name,
        kind: 'track',
        type: 'track',
        warnings: warnings,
      );
      _appendLwPolyline(
          entities, nextHandle, pts, closed: closed, xdata: xdata);
    }

    // ---- 组装全文 ----
    final sb = StringBuffer();
    sb.write('0\nSECTION\n2\nHEADER\n');
    sb.write('9\n\$ACADVER\n1\nAC1015\n');
    sb.write('9\n\$DWGCODEPAGE\n3\nANSI_936\n');
    sb.write('9\n\$INSBASE\n10\n0.000\n20\n0.000\n30\n0.000\n');
    sb.write('9\n\$INSUNITS\n70\n6\n');
    sb.write('9\n\$LIMMIN\n10\n${_fmt(minX - 10)}\n20\n${_fmt(minY - 10)}\n');
    sb.write('9\n\$LIMMAX\n10\n${_fmt(maxX + 10)}\n20\n${_fmt(maxY + 10)}\n');
    sb.write('9\n\$EXTMIN\n10\n${_fmt(minX)}\n20\n${_fmt(minY)}\n30\n0.000\n');
    sb.write('9\n\$EXTMAX\n10\n${_fmt(maxX)}\n20\n${_fmt(maxY)}\n30\n0.000\n');
    sb.write('9\n\$HANDSEED\n5\n@@HANDSEED@@\n');
    sb.write('0\nENDSEC\n');
    sb.write(_classesSection);
    _appendTables(sb, nextHandle);
    _appendBlocks(sb, nextHandle);
    sb.write('0\nSECTION\n2\nENTITIES\n');
    sb.write(entities.toString());
    sb.write('0\nENDSEC\n');
    _appendObjects(sb, nextHandle,
        originLat: originLat,
        originLon: originLon,
        trackVertexIds: trackVertexIds);

    sb.write('0\nEOF\n');
    var text = sb.toString();
    text = text.replaceFirst(
        '@@HANDSEED@@', handle.toRadixString(16).toUpperCase());

    final problems =
        DxfStructureValidator.validate(text, version: DxfVersion.r2000);
    if (problems.isNotEmpty) {
      throw StateError('联动 DXF 结构校验未通过，已阻止写出非法文件：\n- ${problems.join('\n- ')}');
    }
    return CadcraftDxfBuild(text: text, warnings: warnings);
  }

  /// 导出到导出目录，返回文件 + 警告。
  static Future<CadcraftDxfResult> export({
    required String name,
    required List<MapLabel> labels,
  }) async {
    final built = build(name: name, labels: labels);
    final dir = await LabelStore.instance.exportDir();
    final f = File('${dir.path}/${sanitizeName(name)}.ovimap.dxf');
    await robustWriteBytes(f, _gbkEncode(built.text));
    return CadcraftDxfResult(file: f, warnings: built.warnings);
  }

  // ---- 实体 ----

  static void _appendPoint(
      StringBuffer sb, String Function() nextHandle, String layer,
      List<double> xy, String xdata) {
    sb.write('0\nPOINT\n5\n${nextHandle()}\n330\n1F\n100\nAcDbEntity\n'
        '8\n$layer\n100\nAcDbPoint\n'
        '10\n${_fmt(xy[0])}\n20\n${_fmt(xy[1])}\n30\n0\n');
    sb.write(xdata);
  }

  static void _appendText(StringBuffer sb, String Function() nextHandle,
      String layer, double x, double y, String content, String xdata) {
    final t = content.replaceAll('\r', ' ').replaceAll('\n', ' ');
    sb.write('0\nTEXT\n5\n${nextHandle()}\n330\n1F\n100\nAcDbEntity\n'
        '8\n$layer\n100\nAcDbText\n'
        '7\nSimSun\n'
        '10\n${_fmt(x)}\n20\n${_fmt(y)}\n30\n0\n40\n2.500\n'
        '1\n$t\n');
    sb.write(xdata);
  }

  /// 标签文字：含换行时用 MTEXT（换行写 `\P`），否则 TEXT。
  static void _appendLabelText(StringBuffer sb,
      String Function() nextHandle, List<double> xy, String content,
      String xdata) {
    if (content.contains('\n')) {
      final t = content
          .replaceAll('\r', '')
          .replaceAll('\n', r'\P');
      sb.write('0\nMTEXT\n5\n${nextHandle()}\n330\n1F\n100\nAcDbEntity\n'
          '8\nOVIMAP_LABEL\n100\nAcDbMText\n'
          '7\nSimSun\n'
          '10\n${_fmt(xy[0])}\n20\n${_fmt(xy[1])}\n30\n0\n40\n2.500\n'
          '41\n100.000\n71\n1\n72\n1\n'
          '1\n$t\n');
      sb.write(xdata);
    } else {
      _appendText(sb, nextHandle, 'OVIMAP_LABEL', xy[0], xy[1], content, xdata);
    }
  }

  static void _appendLwPolyline(StringBuffer sb,
      String Function() nextHandle, List<List<double>> pts,
      {required bool closed, required String xdata}) {
    sb.write('0\nLWPOLYLINE\n5\n${nextHandle()}\n330\n1F\n100\nAcDbEntity\n'
        '8\nOVIMAP_TRACK\n100\nAcDbPolyline\n'
        '90\n${pts.length}\n70\n${closed ? 1 : 0}\n');
    for (final p in pts) {
      sb.write('10\n${_fmt(p[0])}\n20\n${_fmt(p[1])}\n');
    }
    sb.write(xdata);
  }

  // ---- 表 / 块 / 对象 ----

  static const String _classesSection =
      '0\nSECTION\n2\nCLASSES\n'
      '0\nCLASS\n1\nHATCH\n2\nAcDbHatch\n3\nObjectDBX Classes\n'
      '90\n0\n280\n0\n281\n0\n'
      '0\nENDSEC\n';

  static void _appendTables(
      StringBuffer sb, String Function() nextHandle) {
    sb.write('0\nSECTION\n2\nTABLES\n');
    // LAYER 表：0 + 4 个联动图层（颜色仅显示建议，§4.5）。
    final layerTableH = nextHandle();
    const layers = [
      ('0', 7),
      ('OVIMAP_MARKER', 7),
      ('OVIMAP_TRACK', 3),
      ('OVIMAP_LABEL', 2),
      ('OVIMAP_PHOTO', 6),
    ];
    sb.write('0\nTABLE\n2\nLAYER\n5\n$layerTableH\n330\n0\n'
        '100\nAcDbSymbolTable\n70\n${layers.length}\n');
    for (final layer in layers) {
      sb.write('0\nLAYER\n5\n${nextHandle()}\n330\n$layerTableH\n'
          '100\nAcDbSymbolTableRecord\n100\nAcDbLayerTableRecord\n'
          '2\n${layer.$1}\n70\n0\n62\n${layer.$2}\n6\nContinuous\n');
    }
    sb.write('0\nENDTAB\n');
    // APPID 表：OVIMAP（xdata 的 APPID 必须先声明，§4.3）。
    final appidTableH = nextHandle();
    sb.write('0\nTABLE\n2\nAPPID\n5\n$appidTableH\n330\n0\n'
        '100\nAcDbSymbolTable\n70\n1\n');
    sb.write('0\nAPPID\n5\n${nextHandle()}\n330\n$appidTableH\n'
        '100\nAcDbSymbolTableRecord\n100\nAcDbAppIdTableRecord\n'
        '2\nOVIMAP\n70\n0\n');
    sb.write('0\nENDTAB\n');
    // STYLE 表：SimSun（TEXT 引用）。
    final styleTableH = nextHandle();
    sb.write('0\nTABLE\n2\nSTYLE\n5\n$styleTableH\n330\n0\n'
        '100\nAcDbSymbolTable\n70\n1\n');
    sb.write('0\nSTYLE\n5\n${nextHandle()}\n330\n$styleTableH\n'
        '100\nAcDbSymbolTableRecord\n100\nAcDbTextStyleTableRecord\n'
        '2\nSimSun\n70\n0\n40\n0\n41\n1\n50\n0\n71\n0\n42\n3\n'
        '3\nSimSun.ttf\n4\n\n');
    sb.write('0\nENDTAB\n0\nENDSEC\n');
  }

  static void _appendBlocks(
      StringBuffer sb, String Function() nextHandle) {
    sb.write('0\nSECTION\n2\nBLOCKS\n');
    sb.write('0\nBLOCK\n5\n1F\n330\n0\n100\nAcDbEntity\n8\n0\n'
        '100\nAcDbBlockBegin\n2\n*Model_Space\n70\n0\n'
        '10\n0.000\n20\n0.000\n30\n0.000\n3\n*Model_Space\n1\n\n');
    sb.write('0\nENDBLK\n5\n${nextHandle()}\n330\n0\n100\nAcDbEntity\n8\n0\n'
        '100\nAcDbBlockEnd\n');
    sb.write('0\nENDSEC\n');
  }

  /// OBJECTS 段：根字典 → OVIMAP_GEOREF 字典 → GEOREF XRECORD +
  /// VERTICES_* XRECORD（组码顺序固定，§4.3）。
  static void _appendObjects(
    StringBuffer sb,
    String Function() nextHandle, {
    required double originLat,
    required double originLon,
    required Map<String, List<String>> trackVertexIds,
  }) {
    final root = nextHandle();
    final group = nextHandle();
    final georefDict = nextHandle();
    final georefXrec = nextHandle();
    final verticesXrecs = <String, String>{
      for (final gid in trackVertexIds.keys) gid: nextHandle(),
    };
    sb.write('0\nSECTION\n2\nOBJECTS\n');
    sb.write('0\nDICTIONARY\n5\n$root\n330\n0\n100\nAcDbDictionary\n281\n1\n'
        '3\nACAD_GROUP\n350\n$group\n'
        '3\nOVIMAP_GEOREF\n350\n$georefDict\n');
    sb.write('0\nDICTIONARY\n5\n$group\n330\n$root\n100\nAcDbDictionary\n281\n1\n');
    sb.write('0\nDICTIONARY\n5\n$georefDict\n330\n$root\n100\nAcDbDictionary\n'
        '280\n1\n281\n1\n'
        '3\nGEOREF\n350\n$georefXrec\n');
    for (final gid in trackVertexIds.keys) {
      sb.write('3\nVERTICES_$gid\n350\n${verticesXrecs[gid]}\n');
    }
    // GEOREF XRECORD：组码顺序固定（§4.3）。
    sb.write('0\nXRECORD\n5\n$georefXrec\n330\n$georefDict\n100\nAcDbXrecord\n'
        '280\n1\n'
        '1000\nOVIMAP_SPHERICAL_TM\n'
        '1040\n$originLat\n'
        '1040\n$originLon\n'
        '1040\n$originLon\n'
        '1040\n1.0\n'
        '1040\n6378137.0\n'
        '1000\nmetre\n'
        '1000\nWGS84\n'
        '1000\n1.0\n');
    // VERTICES_* XRECORD：1070 顶点数 + 1000×N 顶点 id（按 LWPOLYLINE 顶点顺序）。
    for (final e in trackVertexIds.entries) {
      sb.write('0\nXRECORD\n5\n${verticesXrecs[e.key]}\n330\n$georefDict\n'
          '100\nAcDbXrecord\n280\n1\n'
          '1070\n${e.value.length}\n');
      for (final id in e.value) {
        sb.write('1000\n$id\n');
      }
    }
    sb.write('0\nENDSEC\n');
  }

  // ---- 辅助 ----

  /// DXF 字典键非法字符（`<>/"\:;?*|=,` + 控制字符；含任一 → 报错失败，§4.3/R2）。
  static final RegExp _invalidDictKeyChars =
      RegExp(r'[<>/"\\:;?*|=,\x00-\x1F]');

  static List<String> _photoNames(MapLabel l) {
    final out = <String>[];
    for (final p in l.photoPaths) {
      final base = p.split(RegExp(r'[\\/]')).last;
      if (base.isEmpty || base == '..') continue;
      if (!out.contains(base)) out.add(base);
    }
    return out;
  }

  /// 实体 xdata（§4.4）：1001 OVIMAP + 1000 ovimap_id/name/kind/type（顺序固定）。
  /// 1000 单条最长 255 字符（DXF 规范）：超长截断并告警，完整名以 GeoJSON 为准。
  static String _xdata({
    required String id,
    required String name,
    required String kind,
    required String type,
    required List<String> warnings,
  }) {
    String clean(String s, String field) {
      var v = s.replaceAll('\r', ' ').replaceAll('\n', ' ');
      if (v.length > 255) {
        warnings.add('DXF xdata $field 超长（${v.length} 字符），已截断为 255 字符');
        v = v.substring(0, 255);
      }
      return v;
    }

    return '1001\nOVIMAP\n'
        '1000\n${clean(id, 'ovimap_id')}\n'
        '1000\n${clean(name, 'name')}\n'
        '1000\n${clean(kind, 'kind')}\n'
        '1000\n${clean(type, 'type')}\n';
  }

  /// GBK 编码（带一次幂等重试，见 `gbk_util.dart`）。
  static List<int> _gbkEncode(String text) => gbkEncodeBytes(text);
}

/// 联动 DXF 构建结果（文本 + 警告）。
class CadcraftDxfBuild {
  final String text;
  final List<String> warnings;
  const CadcraftDxfBuild({required this.text, required this.warnings});
}

/// 联动 DXF 导出结果（文件 + 警告）。
class CadcraftDxfResult {
  final File file;
  final List<String> warnings;
  const CadcraftDxfResult({required this.file, required this.warnings});
}
