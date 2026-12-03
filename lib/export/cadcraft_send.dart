import 'dart:io';

import '../models/map_label.dart';
import 'cadcraft_dxf.dart';
import 'geojson.dart';

/// “发送到 CadCraft”：选工程/收藏夹 → 同时生成两份文件，走现有文件分享
///（桌面「另存为」/ 移动端 Share，与其他导出同一出口 `ExportSaver`）。
///
/// - `<工程名>.ovimap.geojson`：主通道（规范路径，完整 ID 与属性），
///   CadCraft 侧 `GEOJSONIMPORT` / 控制通道 `ovimap.import` 读取；
/// - `<工程名>.ovimap.dxf`（带地理参照，独立联动 DXF 路径，
///   见 `CadcraftDxfExporter`）：CadCraft 侧直接打开，读 `OVIMAP_GEOREF`
///   还原投影原点，读实体 xdata 还原 ID。
///
/// 不新造同步协议，不做实时同步（Phase 2 见 `docs/cadcraft-link.md` §8）。
/// DXF 不含矢量底图/路由图/配线图（联动 DXF 只写联动实体，与现有 DXF
/// 出图是两条路径，§3.6）。
class CadcraftSend {
  CadcraftSend._();

  /// 同时生成两份文件（先 GeoJSON，后 DXF；任一失败即抛错，不产出半份）。
  ///
  /// [projectCreatedAt]/[projectUpdatedAt] 为工程级时间（缺失则 GeoJSON
  /// 的 `created_at`/`updated_at` 写 `null`，绝不编造，§2.7）。
  static Future<CadcraftSendResult> generate({
    required String name,
    required List<MapLabel> labels,
    String? sourceCollectionId,
    DateTime? projectCreatedAt,
    DateTime? projectUpdatedAt,
    DateTime? exportedAt,
  }) async {
    if (labels.isEmpty) throw Exception('杆路为空');
    final geojsonFile = await GeojsonExporter.export(
      name,
      labels,
      sourceCollectionId: sourceCollectionId,
      projectCreatedAt: projectCreatedAt,
      projectUpdatedAt: projectUpdatedAt,
      exportedAt: exportedAt,
    );
    final dxfResult = await CadcraftDxfExporter.export(
      name: name,
      labels: labels,
    );
    return CadcraftSendResult(
      geojsonFile: geojsonFile,
      dxfFile: dxfResult.file,
      warnings: dxfResult.warnings,
    );
  }
}

/// “发送到 CadCraft”的产物（一对文件 + DXF 警告）。
class CadcraftSendResult {
  final File geojsonFile;
  final File dxfFile;
  final List<String> warnings;
  const CadcraftSendResult({
    required this.geojsonFile,
    required this.dxfFile,
    this.warnings = const [],
  });
}
