/// 符号库用户层：批量删除（隐藏）+ 用户导入符号的持久化。
///
/// ## 删除口径
/// 删除 = 隐藏：符号从符号库/符号条消失、不可新选，但已有工程里已用该
/// 符号的标记照常渲染、导出 DXF 照常出真几何（[LabelType.fromId] 不过滤
/// 隐藏集）。隐藏集存 SharedPreferences，重启不恢复；「恢复默认」清空。
///
/// ## 导入口径
/// 导入 DXF 文件里的图块（复用 [DxfBlockParser]），归一化几何序列化为
/// JSON 存应用数据目录 `symbols/imported_symbols.json`，重启自动装回。
/// 重名：与预置/图例库撞名自动改名（`原名_导入`、`原名_导入2`…），
/// 与已导入符号同名视为更新、覆盖旧几何。
library;

import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/label_type.dart';
import '../services/app_paths.dart';
import 'dxf_block_parser.dart';
import 'symbol_catalog.dart';

/// 一次导入的结果（UI 提示用）。
class SymbolImportResult {
  /// 成功导入的符号 id（改名后）。
  final List<String> addedIds;

  /// 改名记录：原块名 → 新 id。
  final Map<String, String> renamed;

  /// 跳过的块名及原因（空几何/过大等）。
  final List<String> skipped;

  const SymbolImportResult(this.addedIds, this.renamed, this.skipped);
}

class SymbolLibraryStore {
  SymbolLibraryStore._();

  static const String hiddenKey = 'symbolHiddenIdsV1';
  static const String _fileName = 'imported_symbols.json';

  /// 启动装载：隐藏集 + 已导入符号。失败静默（符号库不能拖垮启动）。
  static Future<void> loadAll({SharedPreferences? prefs, Directory? dir}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      LabelType.setHiddenIds((p.getStringList(hiddenKey) ?? const []).toSet());
    } catch (_) {}
    try {
      final defs = await _readImported(dir: dir);
      if (defs.isNotEmpty) LabelType.installImported(defs);
    } catch (_) {}
  }

  /// 批量删除（隐藏）[ids] 并持久化。受保护的功能符号自动忽略。
  static Future<void> hideSymbols(Set<String> ids,
      {SharedPreferences? prefs}) async {
    final next = {...LabelType.hiddenIds, ...ids};
    LabelType.setHiddenIds(next);
    await _persistHidden(prefs);
  }

  /// 恢复默认：全部被删符号重新显示（导入符号保留）。
  static Future<void> restoreDefault({SharedPreferences? prefs}) async {
    LabelType.setHiddenIds(const {});
    await _persistHidden(prefs);
  }

  static Future<void> _persistHidden(SharedPreferences? prefs) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    await p.setStringList(hiddenKey, LabelType.hiddenIds.toList()..sort());
  }

  /// 导入一份 DXF 文本里的全部可用图块。
  ///
  /// 无可用图块抛 [FormatException]（中文原因，UI 直接提示，不崩）。
  static Future<SymbolImportResult> importDxfText(String text,
      {Directory? dir}) async {
    final parsed = DxfBlockParser.parse(text);
    final labelOf = <String, String>{};
    for (final e in parsed.legend) {
      if (e.label.trim().isNotEmpty) {
        labelOf.putIfAbsent(e.block, () => e.label.trim());
      }
    }
    final existing = await _readImported(dir: dir);
    final importedIds = {for (final d in existing) d.blockId};
    final taken = {
      for (final t in LabelType.allIncludingHidden)
        if (!importedIds.contains(t.id)) t.id,
    };
    final added = <String>[];
    final renamed = <String, String>{};
    final skipped = <String>[];
    final newDefs = <SymbolDef>[];
    for (final entry in parsed.blocks.entries) {
      final id = entry.key;
      final block = entry.value;
      if (block.isEmpty) {
        skipped.add('$id（空几何）');
        continue;
      }
      if (block.maxSide > 500) {
        skipped.add('$id（尺寸过大，不是点符号）');
        continue;
      }
      var newId = id;
      if (taken.contains(newId)) {
        newId = '${id}_导入';
        var i = 2;
        while (taken.contains(newId) || importedIds.contains(newId)) {
          newId = '${id}_导入${i++}';
        }
        renamed[id] = newId;
      }
      taken.add(newId);
      newDefs.add(SymbolDef(
        blockId: newId,
        name: labelOf[id] ?? id,
        block: block,
        group: '导入',
      ));
      added.add(newId);
    }
    if (newDefs.isEmpty) {
      throw const FormatException('文件里没有可用图块：请确认是含 BLOCK 定义的 DXF（DWG 需先另存为 DXF）');
    }
    // 同名已导入 = 更新覆盖；其余保留。
    final byId = {for (final d in existing) d.blockId: d};
    for (final d in newDefs) {
      byId[d.blockId] = d;
    }
    await _writeImported(byId.values.toList(), dir: dir);
    LabelType.installImported(newDefs);
    // 导入的符号若此前被隐藏过，重新显示。
    if (LabelType.hiddenIds.any(added.contains)) {
      LabelType.setHiddenIds(
          LabelType.hiddenIds.where((e) => !added.contains(e)).toSet());
      await _persistHidden(null);
    }
    return SymbolImportResult(added, renamed, skipped);
  }

  // ---- 导入符号 JSON 持久化 ----

  static Future<File> _file(Directory? dir) async {
    final d = dir ?? await AppPaths.symbolsDir();
    if (!d.existsSync()) await d.create(recursive: true);
    return File('${d.path}/$_fileName');
  }

  static Future<List<SymbolDef>> _readImported({Directory? dir}) async {
    final f = await _file(dir);
    if (!f.existsSync()) return const [];
    final raw = jsonDecode(await f.readAsString());
    if (raw is! List) return const [];
    return [for (final e in raw) if (e is Map) _defFromJson(e.cast())];
  }

  static Future<void> _writeImported(List<SymbolDef> defs,
      {Directory? dir}) async {
    final f = await _file(dir);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode([for (final d in defs) _defToJson(d)]));
    await tmp.rename(f.path);
  }

  static Map<String, Object?> _defToJson(SymbolDef d) => {
        'id': d.blockId,
        'name': d.name,
        'group': d.group,
        'bbox': [d.block.minX, d.block.minY, d.block.maxX, d.block.maxY],
        'strokes': [for (final s in d.block.strokes) _strokeToJson(s)],
      };

  static List<Object?> _strokeToJson(SymbolStroke s) => switch (s) {
        SymbolLine() => ['L', s.x1, s.y1, s.x2, s.y2],
        SymbolArc() => ['A', s.cx, s.cy, s.r, s.a0, s.a1],
        SymbolCircle() => ['C', s.cx, s.cy, s.r],
        SymbolPoly() => ['P', s.closed ? 1 : 0, s.pts],
        SymbolText() => ['T', s.x, s.y, s.h, s.angle, s.text],
        _ => ['?'],
      };

  static SymbolDef _defFromJson(Map<String, Object?> j) {
    final bbox = (j['bbox'] as List).cast<num>();
    final strokes = <SymbolStroke>[];
    for (final e in (j['strokes'] as List? ?? const [])) {
      if (e is! List || e.isEmpty) continue;
      double n(int i) => (e[i] as num).toDouble();
      switch (e[0]) {
        case 'L':
          strokes.add(SymbolLine(n(1), n(2), n(3), n(4)));
        case 'A':
          strokes.add(SymbolArc(n(1), n(2), n(3), n(4), n(5)));
        case 'C':
          strokes.add(SymbolCircle(n(1), n(2), n(3)));
        case 'P':
          strokes.add(SymbolPoly(
            [
              for (final p in (e[2] as List))
                [(p[0] as num).toDouble(), (p[1] as num).toDouble()]
            ],
            closed: e[1] == 1,
          ));
        case 'T':
          strokes.add(SymbolText(n(1), n(2), n(3), e[5] as String,
              angle: n(4)));
      }
    }
    final id = j['id'] as String;
    return SymbolDef(
      blockId: id,
      name: (j['name'] as String?) ?? id,
      group: (j['group'] as String?) ?? '导入',
      block: DxfBlock(
        name: id,
        strokes: strokes,
        minX: bbox[0].toDouble(),
        minY: bbox[1].toDouble(),
        maxX: bbox[2].toDouble(),
        maxY: bbox[3].toDouble(),
        nested: const {},
      ),
    );
  }
}
