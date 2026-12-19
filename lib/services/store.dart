import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../geo/geo_util.dart';
import '../models/map_label.dart';
import 'app_paths.dart';

/// 收藏项索引元数据。
class CollectionMeta {
  String id;
  String name;
  String kind;
  int count;
  String folder;
  String editMode;
  int createdAt;
  int color;
  double width;
  String desc;

  /// 以下为云同步元数据（**纯加法**，旧版忽略即可）。服务端 `rev` 为唯一权威，
  /// 客户端权威存于 `labels/sync_state.json`；这里仅作可选镜像，`toJson` 仅在
  /// 非零/非空时输出，因此不影响既有索引文件。
  int rev;
  int updatedAt;
  String lastDeviceId;
  String lastDeviceName;

  /// 回收站删除时间（毫秒，v3.55；0 = 未删除，仅 trash.json 条目携带）。
  int deletedAt;

  CollectionMeta({
    required this.id,
    this.name = '',
    this.kind = 'label',
    this.count = 0,
    this.folder = '',
    this.editMode = 'design',
    this.createdAt = 0,
    this.color = 0,
    this.width = 0,
    this.desc = '',
    this.rev = 0,
    this.updatedAt = 0,
    this.lastDeviceId = '',
    this.lastDeviceName = '',
    this.deletedAt = 0,
  });

  // 字段容错强转：一字段类型错（如旧版/远端把数字写成字符串、把字符串
  // 写成数字）只回退该字段默认值，绝不整条抛错导致整个索引列表消失。
  static String _asString(Object? v, [String fallback = '']) {
    if (v is String) return v;
    if (v is num || v is bool) return '$v';
    return fallback;
  }

  static int _asInt(Object? v) {
    if (v is num) return v.toInt();
    if (v is String) {
      return int.tryParse(v.trim()) ??
          double.tryParse(v.trim())?.toInt() ??
          0;
    }
    if (v is bool) return v ? 1 : 0;
    return 0;
  }

  static double _asDouble(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim()) ?? 0;
    return 0;
  }

  factory CollectionMeta.fromJson(Map<String, dynamic> o) => CollectionMeta(
        id: _asString(o['id']),
        name: _asString(o['name']),
        kind: _asString(o['kind'], 'label').isEmpty
            ? 'label'
            : _asString(o['kind'], 'label'),
        count: _asInt(o['count']),
        folder: _asString(o['folder']).isNotEmpty
            ? _asString(o['folder'])
            : _asString(o['folderId']),
        editMode: _asString(o['editMode'], 'design').isEmpty
            ? 'design'
            : _asString(o['editMode'], 'design'),
        createdAt: _asInt(o['createdAt']),
        color: _asInt(o['color']),
        width: _asDouble(o['width']),
        desc: _asString(o['desc']),
        rev: _asInt(o['rev']),
        updatedAt: _asInt(o['updatedAt']),
        lastDeviceId: _asString(o['lastDeviceId']),
        lastDeviceName: _asString(o['lastDeviceName']),
        deletedAt: _asInt(o['deletedAt']),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind,
        'count': count,
        'folder': folder,
        'folderId': folder,
        'editMode': editMode,
        'createdAt': createdAt,
        if (color != 0) 'color': color,
        if (width > 0) 'width': width,
        if (desc.isNotEmpty) 'desc': desc,
        if (rev != 0) 'rev': rev,
        if (updatedAt != 0) 'updatedAt': updatedAt,
        if (lastDeviceId.isNotEmpty) 'lastDeviceId': lastDeviceId,
        if (lastDeviceName.isNotEmpty) 'lastDeviceName': lastDeviceName,
        if (deletedAt != 0) 'deletedAt': deletedAt,
      };
}

class Folder {
  final String id;
  final String name;
  final String parentId;
  const Folder(this.id, this.name, [this.parentId = '']);
}

class DraftMeta {
  String projectName = '';
  String folderId = '';
  String editMode = 'design';
}

/// 收藏内容文件存在但损坏（JSON 解析失败 / 结构不对 / 标签条目坏）。
///
/// 与「文件不存在 / 真空工程（labels 为空列表）」严格区分：后两者
/// [LabelStore.loadCollection] 返回空列表；损坏时抛本异常，调用方
/// 绝不能把空列表当真空工程再覆写回去（那会把可抢救的数据清掉）。
class CollectionCorruptException implements Exception {
  final String cid;
  final Object? cause;
  const CollectionCorruptException(this.cid, [this.cause]);
  @override
  String toString() => 'CollectionCorruptException($cid): $cause';
}

/// 数据持久化：草稿、收藏（标签/轨迹/测量数据）、文件夹。
/// 与旧版 Java 应用共用同一数据目录（同 applicationId），实现数据无缝迁移：
///   `<external-files>/ovimap/labels/`  draft.json / collection_*.json / index.json / folders.json
class LabelStore {
  LabelStore._();
  static final LabelStore instance = LabelStore._();

  static const kindLabel = 'label';
  static const kindTrack = 'track';
  static const kindData = 'data';
  static const kindArea = 'area';

  /// 测试专用：注入基础目录，绕过 path_provider 插件依赖（flutter_test 无插件）。
  /// 注入后本实例所有读写都落在该目录下的 labels/ 等子目录。
  /// 现转调 [AppPaths.setBaseForTest]（唯一磁盘注入点），既有 49 个用例的注入点不破。
  void setBaseDirForTest(Directory dir) {
    AppPaths.setBaseForTest(dir);
  }

  /// 权威数据根目录：委托 [AppPaths]（Android=`<外部存储>/ovimap`，Windows=`%APPDATA%\ovimap`）。
  Future<Directory> baseDir() => AppPaths.baseDir();

  Future<Directory> labelsDir() => AppPaths.labelsDir();

  Future<Directory> tilesDir() => AppPaths.tilesDir();

  Future<Directory> exportDir() => AppPaths.exportDir();

  /// 项目级底图缓存目录 `${labelsDir}/basemap`（跨草稿/跨次长期复用）。
  Future<Directory> basemapDir() => AppPaths.basemapDir();

  // ---- 数据防丢（安卓现场数据最重要，多重保险）----
  // ① 每次保存原子写（见 robustWriteAsString）；
  // ② 草稿/索引双份备份：主文件损坏或丢失时自动从备份恢复；
  // ③ 每日自动备份全部工程 JSON，保留最近 7 天。

  File _backupOf(File f) =>
      File(f.path.replaceAll(RegExp(r'\.json$'), '_backup.json'));

  Future<void> _writeWithBackup(File f, String content) async {
    await robustWriteAsString(f, content);
    try {
      await robustWriteAsString(_backupOf(f), content);
    } catch (_) {}
  }

  static bool _isMapList(Object? v) =>
      v is List && v.every((e) => e is Map);

  /// 草稿结构：对象且含 labels 列表（条目须为对象）。
  /// 仅 JSON 可解析不够——`{}`/`[]` 这类结构错文件若当好文件返回，
  /// 上层会把空当真空并在下一次保存时覆写掉备份里的数据。
  static bool _validDraft(Object? o) =>
      o is Map && _isMapList(o['labels']);

  /// 索引/回收站结构：对象且含 items 列表；兼容旧版纯数组格式。
  /// 条目不必全是对象——单条坏在读取层跳过，不因此整表回退备份。
  static bool _validItems(Object? o) =>
      o is List || (o is Map && o['items'] is List);

  /// 文件夹结构：纯数组（单条坏在读取层跳过，同上）。
  static bool _validFolders(Object? o) => o is List;

  /// 读主文件；损坏/缺失/结构错但备份完好时，用备份恢复主文件并返回备份内容。
  /// [validate] 对解码后的结构做校验，不通过与解析失败同等对待（走备份恢复）。
  Future<String?> _readWithRecovery(File f,
      {bool Function(Object? decoded)? validate}) async {
    bool ok(String s) {
      final decoded = jsonDecode(s); // 校验可解析
      return validate == null || validate(decoded);
    }

    try {
      if (f.existsSync()) {
        final s = await f.readAsString();
        if (ok(s)) return s;
      }
    } catch (_) {}
    final bak = _backupOf(f);
    try {
      if (bak.existsSync()) {
        final s = await bak.readAsString();
        if (ok(s)) {
          await robustWriteAsString(f, s); // 恢复主文件
          return s;
        }
      }
    } catch (_) {}
    return null;
  }

  /// id → 文件名片段净化：去掉路径分隔符与 NUL，防 `../` 穿越出 labels 目录。
  /// 其余字符原样保留（旧工程 id 含中文等字符时文件名不变、不孤儿化）。
  /// 文件名恒带 `collection_` 前缀与 `.json` 后缀，净化后必落在 labels 内。
  static String _fileId(String cid) =>
      cid.replaceAll(RegExp(r'[/\\\x00]'), '_');

  File _collectionFile(Directory dir, String cid, {bool trash = false}) =>
      File('${dir.path}/${trash ? 'trash_collection' : 'collection'}_'
          '${_fileId(cid)}.json');

  Future<void>? _dailyBackupInFlight;
  static int _dailyTmpSeq = 0;

  /// 每日自动备份：把 labels 下全部工程 JSON 复制到
  /// labels/auto_backup/<日期>/，保留最近 7 份。启动时调用，
  /// 同一天重复调用直接跳过。失败静默（绝不阻塞启动）。
  ///
  /// 先全部复制到同目录下的临时目录，全部成功才改名为日期目录：
  /// 复制中途失败/断电只会留下临时目录（下次启动清掉重做），
  /// 绝不留一个不完整的日期目录冒充完整备份、导致当天不再重试。
  Future<void> ensureDailyBackup() {
    return _dailyBackupInFlight ??= _ensureDailyBackup().whenComplete(() {
      _dailyBackupInFlight = null;
    });
  }

  Future<void> _ensureDailyBackup() async {
    try {
      final dir = await labelsDir();
      final now = DateTime.now();
      final stamp =
          '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      final root = Directory('${dir.path}/auto_backup');
      final today = Directory('${root.path}/$stamp');
      if (!root.existsSync()) await root.create(recursive: true);
      // 清掉上次中断留下的临时目录（不完整备份，绝不当完整份保留）。
      for (final e in root.listSync()) {
        if (e is Directory &&
            e.uri.pathSegments.where((x) => x.isNotEmpty).last
                .startsWith('.tmp-')) {
          try {
            await e.delete(recursive: true);
          } catch (_) {}
        }
      }
      if (!today.existsSync()) {
        final tmp =
            Directory('${root.path}/.tmp-$stamp-${_dailyTmpSeq++}');
        try {
          await tmp.create(recursive: true);
          final files = dir
              .listSync()
              .whereType<File>()
              .where((e) => e.path.endsWith('.json'))
              .toList();
          for (final e in files) {
            final name = e.uri.pathSegments.last;
            await e.copy('${tmp.path}/$name');
          }
          try {
            await tmp.rename(today.path);
          } catch (_) {
            // 改名失败（如并发下 today 已出现）：删临时份，不留半成品。
            try {
              await tmp.delete(recursive: true);
            } catch (_) {}
            rethrow;
          }
        } catch (_) {
          try {
            if (tmp.existsSync()) await tmp.delete(recursive: true);
          } catch (_) {}
          rethrow;
        }
      }
      // 只按日期目录保留最近 7 份（临时目录不计入、不误删）。
      final dateRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');
      final days = root
          .listSync()
          .whereType<Directory>()
          .where((d) => dateRe.hasMatch(
              d.uri.pathSegments.where((x) => x.isNotEmpty).last))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));
      for (final d in days.skip(7)) {
        await d.delete(recursive: true);
      }
    } catch (_) {}
  }

  // ---- 草稿 ----

  Future<void> _draftQueue = Future<void>.value();

  Future<void> saveDraft(List<MapLabel> labels,
      [String projectName = '', String folderId = '', String editMode = 'design']) {
    // 调用时同步序列化（防引用被后续编辑改掉）+ 串行队列
    // （防快速打点并发写互相覆盖、旧内容回滚新数据）
    final content = jsonEncode(<String, dynamic>{
      'labels': labels.map((l) => l.toJson()).toList(),
      'projectName': projectName,
      'folderId': folderId,
      'editMode': editMode,
    });
    _draftQueue = _draftQueue.then((_) async {
      try {
        final dir = await labelsDir();
        await _writeWithBackup(File('${dir.path}/draft.json'), content);
      } catch (_) {}
    });
    return _draftQueue;
  }

  Future<DraftMeta> loadDraftMeta() async {
    final meta = DraftMeta();
    try {
      final dir = await labelsDir();
      final raw = await _readWithRecovery(File('${dir.path}/draft.json'),
          validate: _validDraft);
      if (raw == null) return meta;
      final o = jsonDecode(raw) as Map<String, dynamic>;
      meta.projectName = CollectionMeta._asString(o['projectName']);
      meta.folderId = CollectionMeta._asString(o['folderId']);
      meta.editMode = CollectionMeta._asString(o['editMode'], 'design');
    } catch (_) {}
    return meta;
  }

  Future<List<MapLabel>> loadDraft() async {
    List<MapLabel> parse(String raw) {
      final o = jsonDecode(raw) as Map<String, dynamic>;
      return (o['labels'] as List)
          .map((e) => MapLabel.fromJson(
              Map<String, dynamic>.from(e as Map)))
          .toList();
    }

    try {
      final dir = await labelsDir();
      final f = File('${dir.path}/draft.json');
      final raw = await _readWithRecovery(f, validate: _validDraft);
      if (raw == null) return [];
      try {
        return parse(raw);
      } catch (_) {
        // 结构对但标签字段坏（如 lat 写成字符串）：再试双份备份，
        // 备份能解析则恢复主文件，绝不直接把空草稿交出去被覆写。
        final bak = _backupOf(f);
        if (bak.existsSync()) {
          final bakRaw = await bak.readAsString();
          final labels = parse(bakRaw);
          await robustWriteAsString(f, bakRaw);
          return labels;
        }
        rethrow;
      }
    } catch (_) {
      return [];
    }
  }

  Future<void> clearDraft() async {
    try {
      final dir = await labelsDir();
      final f = File('${dir.path}/draft.json');
      if (f.existsSync()) f.deleteSync();
      final bak = _backupOf(f);
      if (bak.existsSync()) bak.deleteSync();
    } catch (_) {}
  }

  // ---- 文件夹 ----

  Future<List<Folder>> loadFolders() async {
    final list = <Folder>[const Folder('', '默认')];
    try {
      final dir = await labelsDir();
      // 主文件损坏/结构错时从双份备份恢复（与草稿/索引同一模式）。
      final raw = await _readWithRecovery(File('${dir.path}/folders.json'),
          validate: _validFolders);
      if (raw == null) return list;
      final arr = jsonDecode(raw) as List;
      for (final e in arr) {
        if (e is! Map) continue; // 单条坏不拖垮整表
        final o = Map<String, dynamic>.from(e);
        list.add(Folder(
          CollectionMeta._asString(o['id']),
          CollectionMeta._asString(o['name'], '文件夹'),
          CollectionMeta._asString(o['parentId']),
        ));
      }
    } catch (_) {}
    return list;
  }

  Future<Folder> addFolder(String name, [String parentId = '']) async {
    var nm = name.trim();
    if (nm.isEmpty) nm = '文件夹';
    final folder = Folder(MapLabel().id, nm, parentId);
    final list = await loadFolders();
    final updated = [...list, folder];
    await _saveFolders(updated);
    return folder;
  }

  Future<void> renameFolder(String fid, String newName) async {
    final nm = newName.trim();
    if (nm.isEmpty) return;
    final list = await loadFolders();
    final updated = [
      for (final f in list)
        if (f.id == fid) Folder(f.id, nm, f.parentId) else f,
    ];
    await _saveFolders(updated);
  }

  /// 改文件夹的父级（拖拽移动）。目标是自己或自己后代时忽略（防环）。
  Future<void> setFolderParent(String fid, String parentId) async {
    if (fid == parentId) return;
    final list = await loadFolders();
    var p = parentId;
    final seen = <String>{};
    while (p.isNotEmpty && seen.add(p)) {
      if (p == fid) return; // 目标是自己的后代 → 拒绝
      final hit = list.where((e) => e.id == p).toList();
      p = hit.isEmpty ? '' : hit.first.parentId;
    }
    await _saveFolders([
      for (final f in list)
        if (f.id == fid) Folder(f.id, f.name, parentId) else f,
    ]);
  }

  /// 删除文件夹：**级联删整棵子树**（用户口径：删父文件夹连内部子文件夹
  /// 一起删），其中的工程上移到被删目录的父级——工程数据不丢。
  ///
  /// 返回 (被删文件夹数, 上移的工程数)，供 UI 弹窗与提示用。
  Future<(int, int)> deleteFolder(String fid) async {
    final list = await loadFolders();
    var parentId = '';
    for (final f in list) {
      if (f.id == fid) {
        parentId = f.parentId;
        break;
      }
    }

    // 收集整棵子树的 id（含自己）。
    final doomed = <String>{fid};
    var grew = true;
    while (grew) {
      grew = false;
      for (final f in list) {
        if (f.id.isNotEmpty && doomed.contains(f.parentId) && doomed.add(f.id)) {
          grew = true;
        }
      }
    }

    await _saveFolders([for (final f in list) if (!doomed.contains(f.id)) f]);

    // 子树内的工程上移到最外层被删目录的父级。
    var moved = 0;
    try {
      final items = await _loadIndexItems();
      for (final o in items) {
        final itemFolder = CollectionMeta._asString(o['folder']).isNotEmpty
            ? CollectionMeta._asString(o['folder'])
            : CollectionMeta._asString(o['folderId']);
        if (doomed.contains(itemFolder)) {
          o['folder'] = parentId;
          o['folderId'] = parentId;
          moved++;
        }
      }
      if (moved > 0) await _saveIndexItems(items);
    } catch (_) {}
    return (doomed.length, moved);
  }

  Future<void> _saveFolders(List<Folder> list) async {
    try {
      final dir = await labelsDir();
      final arr = list
          .where((f) => f.id.isNotEmpty)
          .map((f) => {'id': f.id, 'name': f.name, 'parentId': f.parentId})
          .toList();
      await _writeWithBackup(File('${dir.path}/folders.json'), jsonEncode(arr));
    } catch (_) {}
  }

  // ---- 收藏索引 ----

  Future<List<CollectionMeta>> loadIndex() async {
    try {
      final items = await _loadIndexItems();
      return items.map(CollectionMeta.fromJson).toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    } catch (_) {
      return [];
    }
  }

  Future<List<Map<String, dynamic>>> _loadIndexItems() async {
    final dir = await labelsDir();
    final raw = await _readWithRecovery(File('${dir.path}/index.json'),
        validate: _validItems);
    if (raw == null) return [];
    final s = raw.trim();
    final dynamic decoded = jsonDecode(s);
    final List<dynamic> items;
    if (decoded is List) {
      items = decoded; // 兼容旧格式（纯数组）
    } else {
      final v = (decoded as Map)['items'];
      if (v is! List) return [];
      items = v;
    }
    // 单条非对象只跳过该条，不整表消失。
    return [
      for (final e in items)
        if (e is Map) Map<String, dynamic>.from(e),
    ];
  }

  Future<void> _saveIndexItems(List<Map<String, dynamic>> items) async {
    final dir = await labelsDir();
await _writeWithBackup(
        File('${dir.path}/index.json'), jsonEncode({'items': items}));
  }

  // ---- 收藏内容 ----

  /// 仅更新收藏文件中的 labels（拓扑连接编辑保存用），不动索引元数据。
  Future<void> saveCollectionLabels(String cid, List<MapLabel> labels) async {
    final dir = await labelsDir();
    final f = _collectionFile(dir, cid);
    if (!f.existsSync()) return;
    try {
      final o =
          Map<String, dynamic>.from(jsonDecode(await f.readAsString()) as Map);
      o['labels'] = labels.map((l) => l.toJson()).toList();
      await robustWriteAsString(f, jsonEncode(o));
    } catch (_) {}
  }

  /// 读取收藏标签。
  ///
  /// - 文件不存在 / labels 为空列表（真空工程）→ 返回 `[]`；
  /// - 文件存在但损坏（解析失败、结构不对、条目坏）→ 抛
  ///   [CollectionCorruptException]。**绝不把损坏伪装成空工程**：
  ///   调用方（打开编辑、标记追加、导入箱体等）拿到空列表后会再
  ///   保存覆写，把原本可抢救的数据彻底清掉。只读展示类调用方
  ///   若不想处理异常，用 [tryLoadCollection]。
  Future<List<MapLabel>> loadCollection(String cid) async {
    final dir = await labelsDir();
    final f = _collectionFile(dir, cid);
    if (!f.existsSync()) return [];
    try {
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map || decoded['labels'] is! List) {
        throw const FormatException('collection 缺少 labels 列表');
      }
      return [
        for (final e in decoded['labels'] as List)
          if (e is Map)
            MapLabel.fromJson(Map<String, dynamic>.from(e))
          else
            throw const FormatException('labels 条目不是对象'),
      ];
    } catch (e) {
      throw CollectionCorruptException(cid, e);
    }
  }

  /// [loadCollection] 的容错版：损坏返回 `null`（与真空 `[]` 区分），
  /// 供只读展示/叠加层等不回写数据的调用方使用。
  Future<List<MapLabel>?> tryLoadCollection(String cid) async {
    try {
      return await loadCollection(cid);
    } on CollectionCorruptException {
      return null;
    }
  }

  Future<String> loadCollectionKind(String cid) async {
    try {
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid);
      if (!f.existsSync()) return kindLabel;
      final o = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final k = CollectionMeta._asString(o['kind']);
      return k.isEmpty ? kindLabel : k;
    } catch (_) {
      return kindLabel;
    }
  }

  Future<String> loadCollectionName(String cid) async {
    try {
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid);
      if (!f.existsSync()) return '';
      final o = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return CollectionMeta._asString(o['name']);
    } catch (_) {
      return '';
    }
  }

  Future<void> deleteCollection(String cid) async {
    try {
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid);
      if (f.existsSync()) f.deleteSync();
      final items = await _loadIndexItems();
      final out = items.where((m) => cid != CollectionMeta._asString(m['id'])).toList();
      await _saveIndexItems(out);
    } catch (_) {}
  }

  // ---- 回收站（v3.55：用户主动删除走软删除，可恢复；同步远端删除仍硬删） ----

  Future<List<Map<String, dynamic>>> _loadTrashItems() async {
    final dir = await labelsDir();
    try {
      // 主文件损坏/结构错时从双份备份恢复（回收站条目丢了=工程找不回）。
      final raw = await _readWithRecovery(File('${dir.path}/trash.json'),
          validate: _validItems);
      if (raw == null) return [];
      final decoded = jsonDecode(raw.trim());
      final items = decoded is Map ? decoded['items'] : decoded;
      if (items is! List) return [];
      return [
        for (final e in items)
          if (e is Map) Map<String, dynamic>.from(e),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveTrashItems(List<Map<String, dynamic>> items) async {
    final dir = await labelsDir();
    await _writeWithBackup(
        File('${dir.path}/trash.json'), jsonEncode({'items': items}));
  }

  /// 把收藏移入回收站：索引条目移出、内容文件改名保留。找不到返回 false。
  Future<bool> trashCollection(String cid) async {
    try {
      final items = await _loadIndexItems();
      final idx = items.indexWhere((m) => cid == CollectionMeta._asString(m['id']));
      if (idx < 0) return false;
      final entry = Map<String, dynamic>.from(items.removeAt(idx));
      entry['deletedAt'] = DateTime.now().millisecondsSinceEpoch;
      final trash = await _loadTrashItems();
      trash.removeWhere((m) => cid == CollectionMeta._asString(m['id']));
      trash.add(entry);
      await _saveIndexItems(items);
      await _saveTrashItems(trash);
      final dir = await labelsDir();
      final src = _collectionFile(dir, cid);
      final dst = _collectionFile(dir, cid, trash: true);
      if (dst.existsSync()) dst.deleteSync();
      if (src.existsSync()) src.renameSync(dst.path);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 回收站列表（按删除时间倒序）。
  Future<List<CollectionMeta>> listTrash() async {
    final items = await _loadTrashItems();
    return items.map(CollectionMeta.fromJson).toList()
      ..sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
  }

  /// 从回收站恢复收藏到索引（内容文件改回原名）。找不到返回 false。
  Future<bool> restoreCollection(String cid) async {
    try {
      final trash = await _loadTrashItems();
      final idx = trash.indexWhere((m) => cid == CollectionMeta._asString(m['id']));
      if (idx < 0) return false;
      final entry = Map<String, dynamic>.from(trash.removeAt(idx))
        ..remove('deletedAt');
      final items = await _loadIndexItems();
      if (!items.any((m) => cid == CollectionMeta._asString(m['id']))) {
        items.add(entry);
        await _saveIndexItems(items);
      }
      await _saveTrashItems(trash);
      final dir = await labelsDir();
      final src = _collectionFile(dir, cid, trash: true);
      final dst = _collectionFile(dir, cid);
      if (src.existsSync()) {
        if (dst.existsSync()) dst.deleteSync();
        src.renameSync(dst.path);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 彻底删除回收站里的收藏（内容文件一并删除，不可恢复）。
  Future<void> purgeCollection(String cid) async {
    try {
      final trash = await _loadTrashItems();
      trash.removeWhere((m) => cid == CollectionMeta._asString(m['id']));
      await _saveTrashItems(trash);
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid, trash: true);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  // ---- 云同步（T13/T16）：原文读写 + 远端落盘。均为**纯加法**，不改既有语义。

  /// 读取 `collection_<cid>.json` 原文（云同步上传的 `payload`）。不存在 → `null`。
  ///
  /// 上传时**整文件原文**上云（含 `labels`、`distances` 等），保证跨端逐字一致。
  Future<String?> readCollectionRaw(String cid) async {
    try {
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid);
      if (!f.existsSync()) return null;
      return await f.readAsString();
    } catch (_) {
      return null;
    }
  }

  /// 在 `collection_<cid>.json` 顶层写入/更新旁路对象 `_sync`
  /// （`saveCollectionLabels` 只覆盖 `labels` 键，故该键对旧版天然保留，见 §4.3）。
  Future<void> writeSyncTag(String cid, Map<String, dynamic> syncTag) async {
    try {
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid);
      if (!f.existsSync()) return;
      final o =
          Map<String, dynamic>.from(jsonDecode(await f.readAsString()) as Map);
      o['_sync'] = syncTag;
      await robustWriteAsString(f, jsonEncode(o));
    } catch (_) {}
  }

  /// 把远端快照落盘为本地工程（云同步拉取/冲突覆盖用）。
  ///
  /// - `collection_<cid>.json`：以 [payload] 原文为基底，写入 [meta] 的业务字段
  ///   （name/kind/folder/editMode）与旁路对象 `_sync`（便于调试 + 旧版天然保留）。
  /// - `index.json`：仅更新**业务字段**（name/kind/count/folder/editMode），
  ///   **绝不写入 `rev`/`updatedAt`/`lastDevice*`**——同步元数据权威在
  ///   `sync_state.json` 旁路（架构文档 §4.3 / §5，旧版兼容）。
  Future<void> applyRemoteCollection(
    String cid,
    String payload, {
    required CollectionMeta meta,
    Map<String, dynamic>? syncTag,
  }) async {
    // 先校验后落盘：payload 解析失败/无 labels 列表时中止并抛错，
    // 绝不把空对象写进本地工程文件（会清掉本地数据），也不动索引。
    // 调用方（SyncController）已有 catch，抛错可避免误标 synced。
    final Map<String, dynamic> o;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map || decoded['labels'] is! List ||
          !(decoded['labels'] as List).every((e) => e is Map)) {
        throw const FormatException('远端 payload 缺少 labels 列表');
      }
      o = Map<String, dynamic>.from(decoded);
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('远端 payload 解析失败: $e');
    }
    final dir = await labelsDir();
    o['id'] = cid;
    if (meta.name.isNotEmpty) o['name'] = meta.name;
    o['kind'] = meta.kind;
    o['folderId'] = meta.folder;
    o['editMode'] = meta.editMode;
    o['finished'] = true;
    o['createdAt'] = CollectionMeta._asInt(o['createdAt']) != 0
        ? CollectionMeta._asInt(o['createdAt'])
        : DateTime.now().millisecondsSinceEpoch;
    if (syncTag != null) o['_sync'] = syncTag;
    final count = (o['labels'] as List).length;
    await robustWriteAsString(_collectionFile(dir, cid), jsonEncode(o));

    // 索引条目：保留既有业务附加字段（color/width/desc/createdAt），不注入同步字段。
    final items = await _loadIndexItems();
    Map<String, dynamic>? existing;
    for (final it in items) {
      if (cid == CollectionMeta._asString(it['id'])) {
        existing = it;
        break;
      }
    }
    final entry = <String, dynamic>{
      'id': cid,
      'name': meta.name.isEmpty ? (existing?['name'] ?? '') : meta.name,
      'kind': meta.kind,
      'count': count,
      'folder': meta.folder,
      'folderId': meta.folder,
      'editMode': meta.editMode,
      'createdAt': CollectionMeta._asInt(existing?['createdAt']) != 0
          ? CollectionMeta._asInt(existing?['createdAt'])
          : DateTime.now().millisecondsSinceEpoch,
    };
    if (existing != null) {
      if (existing['color'] != null) entry['color'] = existing['color'];
      if (existing['width'] != null) entry['width'] = existing['width'];
      final d = existing['desc'];
      if (d is String && d.isNotEmpty) entry['desc'] = d;
    }
    final updated =
        items.where((m) => cid != CollectionMeta._asString(m['id'])).toList()..add(entry);
    await _saveIndexItems(updated);
  }

  Future<void> moveCollection(String cid, String folderId) async {
    try {
      final items = await _loadIndexItems();
      for (final o in items) {
        if (cid == CollectionMeta._asString(o['id'])) o['folder'] = folderId;
      }
      await _saveIndexItems(items);
    } catch (_) {}
  }

  /// 重命名收藏项目（同时更新 collection 文件内的 name）。
  Future<void> renameCollection(String cid, String newName) async {
    try {
      final items = await _loadIndexItems();
      for (final o in items) {
        if (cid == CollectionMeta._asString(o['id'])) o['name'] = newName;
      }
      await _saveIndexItems(items);
      final dir = await labelsDir();
      final f = _collectionFile(dir, cid);
      if (f.existsSync()) {
        final o =
            Map<String, dynamic>.from(jsonDecode(await f.readAsString()) as Map);
        o['name'] = newName;
        await robustWriteAsString(f, jsonEncode(o));
      }
    } catch (_) {}
  }

  /// 收藏项目线样式（颜色 ARGB / 宽度 dp），存入索引。
  Future<void> setCollectionStyle(String cid, int color, double widthDp) async {
    try {
      final items = await _loadIndexItems();
      for (final o in items) {
        if (cid == CollectionMeta._asString(o['id'])) {
          o['color'] = color;
          o['width'] = widthDp;
        }
      }
      await _saveIndexItems(items);
    } catch (_) {}
  }

  /// 更新索引中的点数（导入节点后同步）
  Future<void> setCollectionCount(String cid, int count) async {
    try {
      final items = await _loadIndexItems();
      for (final o in items) {
        if (cid == CollectionMeta._asString(o['id'])) o['count'] = count;
      }
      await _saveIndexItems(items);
    } catch (_) {}
  }

  Future<void> setCollectionDesc(String cid, String desc) async {
    try {
      final items = await _loadIndexItems();
      for (final o in items) {
        if (cid == CollectionMeta._asString(o['id'])) o['desc'] = desc;
      }
      await _saveIndexItems(items);
    } catch (_) {}
  }

  /// 保存收藏（新建或更新）。
  ///
  /// [clearDraftNow] 默认 true（正常保存收藏后清空草稿，行为不变）。
  /// 传 false 用于「临时点直接入收藏」等不经过草稿的保存场景——
  /// 保留用户正在编辑的草稿不被误清。
  Future<String> finishCollection({
    String existingId = '',
    required String name,
    required String kind,
    required String folderId,
    required String editMode,
    required List<MapLabel> labels,
    bool clearDraftNow = true,
  }) async {
    final cid = existingId.isEmpty ? MapLabel().id : existingId;
    final o = <String, dynamic>{
      'id': cid,
      'name': name,
      'kind': kind,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'finished': true,
      'folderId': folderId,
      'editMode': editMode,
      'labels': labels.map((l) => l.toJson()).toList(),
    };
    if (kindData == kind) {
      final segs = <Map<String, dynamic>>[];
      for (var i = 0; i < labels.length - 1; i++) {
        final p1 = labels[i];
        final p2 = labels[i + 1];
        final d = p2.distanceM ??
            GeoUtil.haversine(p1.lat, p1.lon, p2.lat, p2.lon);
        segs.add({'from': i, 'to': i + 1, 'dist': d});
      }
      o['distances'] = segs;
    }
    final dir = await labelsDir();
    await robustWriteAsString(_collectionFile(dir, cid), jsonEncode(o));

    final items = await _loadIndexItems();
    final updated =
        items.where((old) => cid != CollectionMeta._asString(old['id'])).toList();
    updated.add(CollectionMeta(
      id: cid,
      name: name,
      kind: kind,
      count: labels.length,
      folder: folderId,
      editMode: editMode,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    ).toJson());
    await _saveIndexItems(updated);
    if (clearDraftNow) await clearDraft();
    return cid;
  }

  static double haversineQuick(double la1, double lo1, double la2, double lo2) {
    const r = 6371000.0;
    double rad(double d) => d * math.pi / 180;
    final dLat = rad(la2 - la1);
    final dLon = rad(lo2 - lo1);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(rad(la1)) * math.cos(rad(la2)) *
            math.sin(dLon / 2) * math.sin(dLon / 2);
    return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  }
}


/// 健壮写文件：目标文件可能属主异常（旧版本/文件管理器创建，root:644）
/// 导致覆盖写 Permission denied。此时删除重建（目录可写即可）。
/// 原子写：先写临时文件再 rename 覆盖。程序意外退出/断电恰好发生在
/// 写入瞬间时，目标文件要么是旧版完整内容、要么是新版完整内容，
/// 绝不会是写一半的坏文件（草稿每次打点都存，这是防丢的最后一环）。
int _tmpSeq = 0;
Future<void> _atomicWrite(File f, Future<void> Function(File) write) async {
  // tmp 名唯一：并发保存不共用同一临时文件互相截断
  final tmp = File('${f.path}.${_tmpSeq++}.tmp');
  try {
    await write(tmp);
  } catch (_) {
    // 写 tmp 失败（磁盘满/IO 错）：目标好文件绝不能动，删半截 tmp 后抛错
    try {
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
    rethrow;
  }
  try {
    await tmp.rename(f.path);
  } catch (_) {
    // rename 失败（如目标属主异常 root:644）：删目标后重试一次，
    // 再不行退回直接写（目录可写即可）。
    try {
      if (f.existsSync()) f.deleteSync();
      await tmp.rename(f.path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      await write(f);
    }
  }
}

Future<void> robustWriteAsString(File f, String content) =>
    _atomicWrite(f, (t) => t.writeAsString(content, flush: true));

Future<void> robustWriteBytes(File f, List<int> bytes) =>
    _atomicWrite(f, (t) => t.writeAsBytes(bytes, flush: true));

/// 文件名清洗。
String sanitizeName(String? name) {
  var s = (name ?? 'export').trim();
  s = s.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  if (s.isEmpty) s = 'export';
  return s;
}
