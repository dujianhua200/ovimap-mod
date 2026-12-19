import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'app_paths.dart';

/// 现场取证照片存储：照片统一拷贝到照片目录下，
/// 文件名 = `<labelId>_<时间戳>.<ext>`，MapLabel.photoPaths 只存相对文件名。
/// 删除标签不删照片文件（撤销恢复后照片仍可用；孤儿文件可在设置里清理）。
///
/// 目录跨平台收口于 [AppPaths.photosDir]：Android 保持原路径（应用文档目录/photos），
/// Windows 落 `%APPDATA%\ovimap\photos`。
class PhotoService {
  static Directory? _dir;

  static Future<Directory> dir() async {
    if (_dir != null) return _dir!;
    final d = await AppPaths.photosDir();
    _dir = d;
    return d;
  }

  /// 测试专用：清掉目录缓存（注入新的基础目录后必须重置）。
  @visibleForTesting
  static void resetDirForTest() => _dir = null;

  /// 只取文件名部分，防相对名里混入 `../` 穿越出照片目录。
  static String _baseName(String name) =>
      name.replaceAll('\\', '/').split('/').last;

  /// 把拍摄/选择的图片拷贝进 photos/，返回相对文件名；失败返回 null。
  static Future<String?> importFile(String labelId, String srcPath) async {
    try {
      final src = File(srcPath);
      if (!src.existsSync()) return null;
      var ext = srcPath.contains('.')
          ? srcPath.substring(srcPath.lastIndexOf('.')).toLowerCase()
          : '.jpg';
      // 扩展名只保留字母数字，防 srcPath 尾部混入路径分隔符穿越目录。
      ext = '.${ext.substring(1).replaceAll(RegExp(r'[^a-z0-9]'), '')}';
      if (ext == '.') ext = '.jpg';
      final safeId = labelId.replaceAll(RegExp(r'[/\\\x00]'), '_');
      final name =
          '${safeId}_${DateTime.now().millisecondsSinceEpoch}$ext';
      await src.copy('${(await dir()).path}/$name');
      return name;
    } catch (_) {
      return null;
    }
  }

  /// 相对文件名 → 绝对路径（文件不存在也返回路径，由展示层处理）。
  static Future<String> absPath(String relName) async =>
      '${(await dir()).path}/${_baseName(relName)}';

  /// 按扩展名推断附件类型（v3.57）：photo | doc | audio | other。
  static String attachmentKind(String path) {
    final ext = path.contains('.')
        ? path.substring(path.lastIndexOf('.') + 1).toLowerCase()
        : '';
    const photo = {'jpg', 'jpeg', 'png', 'heic', 'heif', 'webp', 'gif', 'bmp'};
    const doc = {'pdf', 'doc', 'docx', 'xls', 'xlsx', 'txt', 'md', 'csv'};
    const audio = {'mp3', 'm4a', 'wav', 'aac', 'ogg'};
    if (photo.contains(ext)) return 'photo';
    if (doc.contains(ext)) return 'doc';
    if (audio.contains(ext)) return 'audio';
    return 'other';
  }

  static Future<void> deleteFile(String relName) async {
    try {
      final f = File('${(await dir()).path}/${_baseName(relName)}');
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  }

  /// 从一份已解码 JSON 里递归收集照片/附件引用文件名：
  /// `photoPaths[]`、`photos[]`（字符串列表）与 `attachments[].file`。
  static void _collectRefs(Object? node, Set<String> out) {
    if (node is Map) {
      for (final entry in node.entries) {
        final key = entry.key;
        final v = entry.value;
        if ((key == 'photoPaths' || key == 'photos') && v is List) {
          for (final e in v) {
            if (e is String && e.isNotEmpty) out.add(_baseName(e));
          }
        } else if (key == 'attachments' && v is List) {
          for (final e in v) {
            if (e is Map && e['file'] is String &&
                (e['file'] as String).isNotEmpty) {
              out.add(_baseName(e['file'] as String));
            } else if (e is String && e.isNotEmpty) {
              out.add(_baseName(e));
            }
          }
        }
        _collectRefs(v, out);
      }
    } else if (node is List) {
      for (final e in node) {
        _collectRefs(e, out);
      }
    }
  }

  /// 全量扫描磁盘上的引用：labels 顶层全部 JSON（草稿/收藏/回收站收藏/
  /// 各双份备份/索引等）+ auto_backup 每日备份里的 JSON。
  ///
  /// 任一应含 labels 的文件（draft/collection_*/trash_collection_*，
  /// 含其 _backup）解析失败或结构不对 → 返回 null 表示「引用集不可信」，
  /// 调用方必须中止清理：宁可不清，也不能把仍被引用的照片删掉。
  /// 其余 JSON（index/trash/folders/sync_* 等）解析失败同样中止——
  /// 无法确认它不含引用时不冒险。
  static Future<Set<String>?> _scanDiskRefs() async {
    final refs = <String>{};
    try {
      final labels = await AppPaths.labelsDir();
      final files = <File>[];
      for (final e in labels.listSync()) {
        if (e is File && e.path.endsWith('.json')) files.add(e);
      }
      final autoBackup = Directory('${labels.path}/auto_backup');
      if (autoBackup.existsSync()) {
        for (final e in autoBackup.listSync(recursive: true)) {
          if (e is File && e.path.endsWith('.json')) files.add(e);
        }
      }
      final needsLabels = RegExp(
          r'^(draft|collection_|trash_collection_).+\.json$|^draft(_backup)?\.json$');
      for (final f in files) {
        final name = f.uri.pathSegments.last;
        final Object? decoded;
        try {
          decoded = jsonDecode(await f.readAsString());
        } catch (_) {
          return null; // 有文件读不懂 → 引用集不可信，中止清理
        }
        if (needsLabels.hasMatch(name)) {
          if (decoded is! Map || decoded['labels'] is! List) return null;
        }
        _collectRefs(decoded, refs);
      }
    } catch (_) {
      return null;
    }
    return refs;
  }

  /// 清理孤儿照片（没有任何标签引用的文件），返回删除数量。设置页入口用。
  ///
  /// 引用集 = 调用方传入的 [referencedGroups]（内存中未落盘的草稿等）
  /// ∪ 服务层全量扫描磁盘（草稿/全部收藏/**回收站收藏**/双份备份/
  /// 每日备份，含 `photoPaths` 与 **`attachments[].file`**）。
  /// 因此调用方只传 photoPaths 也不会误删附件与回收站照片。
  ///
  /// 磁盘扫描不可信（任一工程文件损坏）时中止清理并返回 **-1**
  /// （与「清了 0 个」区分，UI 应提示稍后再试而非显示「无」）。
  static Future<int> purgeOrphans(
      Iterable<Iterable<String>> referencedGroups) async {
    final referenced = <String>{};
    for (final g in referencedGroups) {
      for (final name in g) {
        if (name.isNotEmpty) referenced.add(_baseName(name));
      }
    }
    final diskRefs = await _scanDiskRefs();
    if (diskRefs == null) return -1;
    referenced.addAll(diskRefs);
    var n = 0;
    final d = await dir();
    for (final f in d.listSync()) {
      if (f is File && !referenced.contains(f.uri.pathSegments.last)) {
        try {
          await f.delete();
          n++;
        } catch (_) {}
      }
    }
    return n;
  }
}
