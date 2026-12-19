import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import 'platform_caps.dart';

/// 「把生成好的文件交付给用户」的统一出口。
///
/// - **桌面（Windows）**：`file_picker.saveFile` 弹「另存为」，把 [file] 拷贝到
///   用户所选绝对路径（桌面没有「分享目标」语义）。
/// - **移动端**：`share_plus.shareXFiles`（现状不变）。
///
/// 业务代码**禁止**在 UI 里直接调用 `Share.*` 或 `FilePicker.saveFile`，
/// 一律经本类。返回 `true` 表示已成功交付；用户取消或失败返回 `false`。
class ExportSaver {
  ExportSaver._();

  /// 把 [file] 交付给用户。
  ///
  /// [suggestedName] 为「另存为」对话框的默认文件名；缺省取 [file] 的文件名。
  static Future<bool> saveOrShare(
    BuildContext context,
    File file, {
    String? suggestedName,
  }) async {
    // 在异步间隙之前拿到 messenger，避免跨 await 使用 BuildContext。
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (!file.existsSync()) {
      _notify(messenger, '文件不存在，无法导出');
      return false;
    }
    final name = resolveSuggestedName(file, suggestedName);

    if (PlatformCaps.supportsFileSaveDialog) {
      return _saveAs(messenger, file, name);
    }
    return _share(messenger, file, name, _shareOrigin(context));
  }

  /// 计算交付用的默认文件名（纯函数，便于零插件单测）。
  ///
  /// [suggestedName] 为空 / 全空白时，回退到 [file] 的文件名。
  static String resolveSuggestedName(File file, String? suggestedName) {
    if (suggestedName == null || suggestedName.trim().isEmpty) {
      return file.uri.pathSegments.last;
    }
    return suggestedName.trim();
  }

  /// 若 [path] 不以 `.<ext>` 结尾，则补齐扩展名（个别平台不自动补）。
  ///
  /// [ext] 为空时原样返回。
  static String ensureExtension(String path, String ext) {
    if (ext.isEmpty) return path;
    if (path.toLowerCase().endsWith('.${ext.toLowerCase()}')) return path;
    return '$path.$ext';
  }

  /// 在系统文件管理器中打开目录（T21 批量导出后揭示产物位置）。
  ///
  /// - 桌面（Windows/macOS/Linux）：用系统命令打开资源管理器/Finder；
  /// - 移动端：无「打开文件夹」语义，返回 `false`（调用方仅展示路径）。
  ///
  /// 全程 `dart:io`，**零新增依赖**；失败一律静默返回 `false`（不抛）。
  static Future<bool> revealDirectory(Directory dir) async {
    try {
      if (!dir.existsSync()) return false;
      final String cmd;
      if (Platform.isWindows) {
        // explorer 对目录以「打开该文件夹」处理；返回码非 0 属正常，忽略。
        cmd = 'explorer';
      } else if (Platform.isMacOS) {
        cmd = 'open';
      } else if (Platform.isLinux) {
        cmd = 'xdg-open';
      } else {
        return false;
      }
      await Process.run(cmd, <String>[dir.path]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 从文件名中取扩展名（无扩展名返回空串）。
  static String extensionOf(String name) {
    final dot = name.lastIndexOf('.');
    return (dot > 0 && dot < name.length - 1) ? name.substring(dot + 1) : '';
  }

  /// 桌面「另存为」：弹系统保存对话框 → 拷贝到目标路径。
  static Future<bool> _saveAs(
      ScaffoldMessengerState? messenger, File file, String name) async {
    try {
      final ext = extensionOf(name);
      final String? target = await FilePicker.platform.saveFile(
        dialogTitle: '另存为',
        fileName: name,
        type: ext.isEmpty ? FileType.any : FileType.custom,
        allowedExtensions: ext.isEmpty ? null : <String>[ext],
      );
      // 用户取消：target == null → 静默返回，不报错。
      if (target == null || target.trim().isEmpty) return false;

      // 个别平台不自动补扩展名，这里补齐，保证双击可用。
      final path = ensureExtension(target, ext);
      await file.copy(path);
      _notify(messenger, '已保存到：$path');
      return true;
    } catch (e) {
      _notify(messenger, '保存失败：$e');
      return false;
    }
  }

  /// iPad 分享弹窗锚点：iPad 上 sharePositionOrigin 必须是非零矩形，
  /// 否则 PlatformException「argument must be set」（用户 iPad 导出 DXF
  /// 实测报错）。取当前控件的全局矩形，拿不到就用屏幕中心小矩形。
  static Rect _shareOrigin(BuildContext context) {
    // 直接用屏幕中心小矩形：调用方 context 可能是列表项（RenderSliverList
    // 不是 RenderBox，强转会崩——用户 iPad 导出实测）。中心锚点永远合法。
    final size = MediaQuery.sizeOf(context);
    return Rect.fromCenter(
        center: Offset(size.width / 2, size.height / 2), width: 2, height: 2);
  }

  /// 文件名 → MIME（分享时带类型标识；未知扩展名返回 null）。
  static String? mimeOf(String name) {
    switch (extensionOf(name).toLowerCase()) {
      case 'dxf':
        return 'application/dxf';
      case 'kml':
        return 'application/vnd.google-earth.kml+xml';
      case 'kmz':
        return 'application/vnd.google-earth.kmz';
      case 'csv':
        return 'text/csv';
      case 'json':
        return 'application/json';
      case 'geojson':
        return 'application/geo+json';
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'txt':
        return 'text/plain';
      case 'zip':
        return 'application/zip';
      case 'ovimap':
        return 'application/octet-stream';
      case 'pdf':
        return 'application/pdf';
      default:
        return null;
    }
  }

  /// 多文件一次交付（CadCraft GeoJSON+DXF）：移动端一次分享面板传全部，
  /// 桌面逐个另存为。任一取消/失败返回 false。
  static Future<bool> saveOrShareFiles(
      BuildContext context, List<File> files) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final existing = files.where((f) => f.existsSync()).toList();
    if (existing.isEmpty) {
      _notify(messenger, '文件不存在，无法导出');
      return false;
    }
    if (PlatformCaps.supportsFileSaveDialog) {
      var ok = true;
      for (final f in existing) {
        ok = await _saveAs(
                messenger, f, resolveSuggestedName(f, null)) &&
            ok;
      }
      return ok;
    }
    try {
      final result = await Share.shareXFiles(
        existing
            .map((f) => XFile(f.path,
                mimeType: mimeOf(resolveSuggestedName(f, null))))
            .toList(),
        sharePositionOrigin: _shareOrigin(context),
      );
      return result.status != ShareResultStatus.dismissed;
    } catch (e) {
      _notify(messenger, '分享失败：$e');
      return false;
    }
  }

  /// 移动端「分享」。
  static Future<bool> _share(ScaffoldMessengerState? messenger, File file,
      String name, Rect origin) async {
    try {
      final result = await Share.shareXFiles(
          <XFile>[XFile(file.path, mimeType: mimeOf(name))],
          subject: name,
          sharePositionOrigin: origin);
      return result.status != ShareResultStatus.dismissed;
    } catch (e) {
      _notify(messenger, '分享失败：$e');
      return false;
    }
  }

  static void _notify(ScaffoldMessengerState? messenger, String msg) {
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration: const Duration(milliseconds: 2200),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(24, 0, 24, 120),
      ));
  }
}
