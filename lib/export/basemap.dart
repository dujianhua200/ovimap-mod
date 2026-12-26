import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../geo/geo_util.dart';
import '../models/map_label.dart';
import '../services/amap.dart';
import '../services/store.dart';
import '../services/tianditu.dart';
import 'bundled_basemap.dart';
import 'overpass.dart';

// ===================== 数据模型 =====================

/// 道路等级（分级制图依据）。
enum RoadGrade { trunk, primary, secondary, tertiary, residential, service, other }

/// 地名级别（注记字号依据）。
enum PlaceLevel { city, suburb, neighbourhood, town, village, hamlet, residential }

/// 数据集抓取状态（失败三态）。
enum FetchState { ok, cached, failed }

/// 建筑轮廓图源（v3.50，用户开关）。
///
/// 底图建筑有两个来源，精度与覆盖完全不同，混在一起就是密集区
/// "两套轮廓叠着画"的根源。让用户自己选：
///  · [auto]        自动（网络优先，默认）：联网建筑 ≥5 栋就只用
///                  网络，绝不并入内置旧粗矩形（双源叠加、旧民房
///                  小方块压新社区的根源）；联网 <5 栋（为空/失败/
///                  稀疏）才用内置兜底补白（去重 + 抑制 + 过滤）；
///  · [networkOnly] 只用网络（Overpass/OSM 精细轮廓）：图面最干净、
///                  与道路同源不打架，但 OSM 建筑覆盖低的区域会稀疏；
///  · [bundledOnly] 只用内置离线包（粗矩形）：覆盖最全、无网可用，
///                  但轮廓是 AI 提取的矩形，精度低一档。
/// 只影响建筑，道路/地名各按其自动口径走。内置不可用（超出覆盖
/// 范围或资源缺失）时 [bundledOnly] 回落网络，避免整图无建筑。
enum BuildingSource {
  auto,
  networkOnly,
  bundledOnly;

  /// 持久化名 → 枚举；未知/空回落 [auto]（旧版本无此设置时行为不变）。
  static BuildingSource fromName(String? name) {
    for (final v in values) {
      if (v.name == name) return v;
    }
    return BuildingSource.auto;
  }
}

/// 道路图源三档开关（v3.53，照 [BuildingSource] 镜像）。
///
/// 道路同样是双源：联网 OSM 与内置离线包（高德矢量瓦片）。两源
/// 同一条路中心线可偏数米到十几米，旧自动合并靠去重兜底，但短段/
/// 碎片仍会漏网（98989/7777.dxf 实测）。让用户自己选：
///  · [auto]        自动（网络优先，默认）：先按端点判据 + 全段
///                  重叠率去重评估内置的独有贡献——去重后新增长度
///                  占合并总长 ≤10% 说明内置基本是双源重复（错位
///                  线束根源），只用网络；独有占比 >10%（村道等
///                  联网稀疏区）才合并补白；
///  · [networkOnly] 只用网络（Overpass/OSM）：图面最干净、与建筑
///                  精细轮廓同源，但 OSM 覆盖低的区域小路会少；
///  · [bundledOnly] 只用内置离线包：覆盖最全、无网可用，但精度
///                  低一档；内置为空时回落网络，避免整图无路。
/// 只影响道路，地名合并行为不动；端点延伸接路在合并路径上保留。
enum RoadSource {
  auto,
  networkOnly,
  bundledOnly;

  /// 持久化名 → 枚举；未知/空回落 [auto]（旧版本无此设置时行为不变）。
  static RoadSource fromName(String? name) {
    for (final v in values) {
      if (v.name == name) return v;
    }
    return RoadSource.auto;
  }
}

/// 道路要素：`pts = [[lat, lon], ...]`（WGS84）。
class RoadPoly {
  final List<List<double>> pts;
  final RoadGrade grade;
  final String name;
  const RoadPoly(this.pts, this.grade, this.name);
}

/// 建筑要素：`rings[0]` 为外环，其余为孔（内环）。
/// 每个环为 `[[lat, lon], ...]`（WGS84）。**每个外环对应一个 [BuildingPoly]**。
class BuildingPoly {
  final List<List<List<double>>> rings;
  final String name;
  const BuildingPoly(this.rings, this.name);

  /// 外环（rings[0]）；无环时返回空列表。
  List<List<double>> get outer => rings.isEmpty ? const [] : rings.first;

  /// 孔（内环）列表（rings[1..]）。
  List<List<List<double>>> get holes =>
      rings.length <= 1 ? const [] : rings.sublist(1);
}

/// 地名要素（点；`place=*` 或具名 `landuse=residential`）。
class PlaceFeature {
  final String name;
  final double lat;
  final double lon;
  final PlaceLevel level;
  final bool isArea;
  final List<List<double>>? ring;
  const PlaceFeature({
    required this.name,
    required this.lat,
    required this.lon,
    required this.level,
    this.isArea = false,
    this.ring,
  });
}

/// 单个数据集的抓取结果。
class DatasetReport {
  final FetchState state;
  final String source;
  final String? error;
  final int count;

  /// **数据源本身返回了空集**（`"elements": []`）——区别于"该范围确实没有数据"。
  ///
  /// 背景（第二十批 P0）：存在返回 `elements: []` 的故障镜像（如 `overpass.osm.ch`，
  /// 数据库时间戳为非法值 "34"），它 200 且最快，会让上层以为"抓取成功、范围没数据"，
  /// 实为**镜像故障**。置位后 UI 明确提示"疑似底图镜像故障，建议重试"，
  /// 不再误导用户是自己的线路范围选小了。
  final bool emptyAnswer;

  const DatasetReport(
    this.state, {
    this.source = '',
    this.error,
    this.count = 0,
    this.emptyAnswer = false,
  });

  /// 实际使用图源的中文名（导出对话框「底图抓取结果」展示用）：
  /// 网络 / 网络缓存 / 内置离线 / 网络+内置合并，让用户看清这次
  /// 到底画的是哪个源，不再猜双源叠加。未知/空返回空串。
  String get sourceLabel {
    final s = source;
    if (s.isEmpty) return '';
    if (s.contains('合并')) return s;
    if (s == '内置') return '内置离线';
    if (s.contains('+内置')) {
      return s.contains('cache') ? '网络缓存+内置合并' : '网络+内置合并';
    }
    if (s.contains('cache')) return '网络缓存';
    if (s.contains('+amap')) return '网络+高德地名';
    if (s.contains('+tdt')) return '网络+天地图地名';
    if (s.contains('overpass')) return '网络';
    return s;
  }
}

/// 底图抓取三态汇总 + 中文可操作指引。
class BasemapFetchReport {
  final DatasetReport roads;
  final DatasetReport buildings;
  final DatasetReport places;

  /// 周边要素（电力/水系）报告；不传视为「未抓取」，不参与成败判定。
  final DatasetReport extras;
  const BasemapFetchReport({
    required this.roads,
    required this.buildings,
    required this.places,
    this.extras = const DatasetReport(FetchState.failed, error: '未抓取'),
  });

  bool get anyFailed =>
      roads.state == FetchState.failed ||
      buildings.state == FetchState.failed ||
      places.state == FetchState.failed;

  bool get allFailed =>
      roads.state == FetchState.failed &&
      buildings.state == FetchState.failed &&
      places.state == FetchState.failed;

  bool get anyCached =>
      roads.state == FetchState.cached ||
      buildings.state == FetchState.cached ||
      places.state == FetchState.cached;

  /// 单条数据集的提示行（`null` = 无提示）。
  ///
  /// **降噪（O2）**：`cached` 命中属正常路径（同一范围复用、可离线出图），
  /// 仅当本次确实发生了降级（[degraded] = 存在 failed 数据集），才把"来自本地缓存"
  /// 作为解释性信息给出；纯正常缓存命中（无失败）不再产生 warning、不弹提示。
  /// `cached` 且带 [DatasetReport.error]（联网失败后回退旧缓存）仍属降级，照常提示。
  static String? _line(DatasetReport r, String label, {required bool degraded}) {
    switch (r.state) {
      case FetchState.ok:
        if (r.count > 0) return null;
        // "成功但空"必须说清是**范围无数据**还是**数据源返回空/疑似故障**（P1）
        return r.emptyAnswer
            ? '底图$label：数据源返回空（疑似底图镜像故障），请点「刷新底图」重试'
            : '底图$label：本次该范围内无$label';
      case FetchState.cached:
        if (!degraded && r.error == null) return null; // 正常缓存命中：降噪，不提示
        final base = '底图$label：使用本地缓存（可离线复用），${r.count} 项';
        return r.error == null ? base : '$base；本次联网失败：${r.error}';
      case FetchState.failed:
        return '底图$label：未获取（${r.error ?? '网络不可达且无本地缓存'}），'
            '本次图面缺$label';
    }
  }

  /// 一行汇总（导出前给用户的"抓到了什么"）：
  /// `道路 128 项 / 建筑 96 项 / 地名 12 项`。
  String get summaryLine =>
      '道路 ${roads.count} 项 / 建筑 ${buildings.count} 项 / 地名 ${places.count} 项';

  /// 道路或建筑任一有数据（DXF 矢量底图"有东西"的判据）。
  bool get hasVector => roads.count > 0 || buildings.count > 0;

  /// 存在"数据源返回空集"（疑似底图镜像故障）——UI 据此给出重试建议，
  /// 而不是让用户以为"这条线路周围真的没路没房"。
  bool get anyEmptyAnswer =>
      roads.emptyAnswer || buildings.emptyAnswer || places.emptyAnswer;

  /// 逐数据集状态行（含失败原因），供 DXF 导出选项对话框直接展示。
  ///
  /// 与 [toWarnings] 的区别：这里**无条件**给出三行（正常路径也展示），
  /// 便于用户在导出前确认"这次到底抓到了什么"，而不是导出后才发现是空的。
  List<String> statusLines() =>
      [_statusLine(roads, '道路'), _statusLine(buildings, '建筑'), _statusLine(places, '地名')];

  static String _statusLine(DatasetReport r, String label) {
    final reason = (r.error == null || r.error!.isEmpty)
        ? '网络不可达且无本地缓存'
        : r.error!;
    switch (r.state) {
      case FetchState.ok:
        if (r.count > 0) {
          final src = r.sourceLabel;
          return src.isEmpty
              ? '$label ${r.count} 项'
              : '$label ${r.count} 项（来源：$src）';
        }
        // P1 语义修正：count=0 必须区分"范围没数据"与"数据源返回空（疑似镜像故障）"
        return r.emptyAnswer
            ? '$label 0 项（数据源返回空，疑似底图镜像故障，请点「重试抓取」）'
            : '$label 0 项（该范围内无数据）';
      case FetchState.cached:
        final base = '$label ${r.count} 项（本地缓存）';
        return r.error == null ? base : '$base；本次联网失败：$reason';
      case FetchState.failed:
        return '$label 未获取（$reason）';
    }
  }

  /// 结构化中文指引（供对话框展示；正常路径返回空列表 → 不弹提示）。
  ///
  /// 仅当存在失败（真正降级：部分失败/失败）时，才输出含"缓存解释"在内的完整三态说明；
  /// 全部 ok/cached 的正常路径不产生任何 warning（O2 降噪）。
  List<String> toWarnings() {
    final out = <String>[];
    final degraded = anyFailed;
    final l1 = _line(roads, '道路矢量', degraded: degraded);
    final l2 = _line(buildings, '建筑轮廓', degraded: degraded);
    final l3 = _line(places, '地名', degraded: degraded);
    if (l1 != null) out.add(l1);
    if (l2 != null) out.add(l2);
    if (l3 != null) out.add(l3);
    if (anyFailed) {
      out.add('提示：可先联网后点「刷新底图」重试；已成功的部分会自动长期缓存。');
    }
    return out;
  }
}

/// 底图数据集（道路 + 建筑 + 地名 + 报告）。
/// 周边要素（第二十八批新增）：电力线 / 水系沟渠。
///
/// 通信线路设计必须与**电力杆线**的相对关系一起看（交越、平行间距），
/// 过河过沟也要有参照——OSM 里这两类覆盖比建筑好得多，加上它们能显著
/// 缓解"导出的矢量数据太少"。
class ExtraPoly {
  final List<List<double>> pts;
  final String kind; // 'power' | 'water'
  final String name;
  const ExtraPoly(this.pts, this.kind, this.name);
}

class BasemapData {
  final List<RoadPoly> roads;
  final List<BuildingPoly> buildings;
  final List<PlaceFeature> places;

  /// 周边要素（电力线 / 水系）；老代码不传即为空，行为不变。
  final List<ExtraPoly> extras;
  final BasemapFetchReport report;
  const BasemapData({
    required this.roads,
    required this.buildings,
    required this.places,
    this.extras = const [],
    required this.report,
  });

  /// 空底图（未抓取）。
  static BasemapData empty() => const BasemapData(
        roads: [],
        buildings: [],
        places: [],
        extras: [],
        report: BasemapFetchReport(
          roads: DatasetReport(FetchState.failed, error: '未抓取底图'),
          buildings: DatasetReport(FetchState.failed, error: '未抓取底图'),
          places: DatasetReport(FetchState.failed, error: '未抓取底图'),
        ),
      );
}

// ===================== 项目级缓存 =====================

/// 项目级底图缓存：一次抓取、跨草稿/跨次长期复用（离线可出图）。
///
/// 目录：`${labelsDir}/basemap/`（`roads/ buildings/ places/` + `index.json`）。
/// 命中：请求 bbox **被某条已缓存 bbox 包含**且 `age < [defaultMaxAgeDays]`（近乎永久）
/// （或 [read] 指定上限）。
class BasemapCache {
  /// 缓存根目录。
  final Directory root;

  BasemapCache(this.root);

  /// 打开默认缓存目录（`LabelStore.basemapDir()`）。
  static Future<BasemapCache> open() async {
    final d = await LabelStore.instance.basemapDir();
    return BasemapCache(d);
  }

  /// 默认有效期：**项目级、近乎永久复用**（100 年），不随 7 天过期。
  /// 一次抓取后长期离线可出图；仅「刷新底图」才主动失效。
  static const int defaultMaxAgeDays = 36500;

  File get _indexFile => File('${root.path}/index.json');

  Directory _kindDir(String kind) {
    final d = Directory('${root.path}/$kind');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  List<Map<String, dynamic>> _loadIndex() {
    try {
      if (!_indexFile.existsSync()) return [];
      final s = _indexFile.readAsStringSync().trim();
      if (s.isEmpty) return [];
      final decoded = jsonDecode(s);
      if (decoded is List) {
        return decoded
            .cast<Map<String, dynamic>>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  void _saveIndex(List<Map<String, dynamic>> items) {
    try {
      if (!root.existsSync()) root.createSync(recursive: true);
      _indexFile.writeAsStringSync(jsonEncode(items), flush: true);
    } catch (_) {}
  }

  /// 稳定缓存键：FNV-1a 64bit（无需 crypto 依赖）。
  static String fnv1a(String s) {
    var hash = 0xcbf29ce484222325;
    for (final c in utf8.encode(s)) {
      hash ^= c;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  static String _keyOf(String kind, List<double> bbox) {
    final q = bbox.map((v) => (v * 10000).round()).join('_');
    return fnv1a('$kind|$q');
  }

  static bool _covers(List<double> a, List<double> b) =>
      a[0] <= b[0] + 1e-9 &&
      a[1] <= b[1] + 1e-9 &&
      a[2] >= b[2] - 1e-9 &&
      a[3] >= b[3] - 1e-9;

  /// 命中复用：返回被缓存覆盖的 JSON 原文；未命中返回 null。
  Future<String?> read(
    String kind,
    List<double> bbox, {
    int maxAgeDays = defaultMaxAgeDays,
  }) async {
    final now = DateTime.now();
    for (final e in _loadIndex()) {
      if ((e['dataset'] as String?) != kind) continue;
      final minLat = (e['minLat'] as num?)?.toDouble();
      final minLon = (e['minLon'] as num?)?.toDouble();
      final maxLat = (e['maxLat'] as num?)?.toDouble();
      final maxLon = (e['maxLon'] as num?)?.toDouble();
      if (minLat == null || minLon == null || maxLat == null || maxLon == null) {
        continue;
      }
      if (!_covers([minLat, minLon, maxLat, maxLon], bbox)) continue;
      final savedAt = (e['savedAt'] as num?)?.toInt() ?? 0;
      if (savedAt > 0) {
        final age = now.difference(DateTime.fromMillisecondsSinceEpoch(savedAt));
        if (age.inDays > maxAgeDays) continue;
      }
      final file = (e['file'] as String?) ?? '';
      if (file.isEmpty) continue;
      final f = File('${_kindDir(kind).path}/$file');
      if (!f.existsSync()) continue;
      try {
        return f.readAsStringSync();
      } catch (_) {}
    }
    return null;
  }

  /// 写入数据集原文，并更新索引。
  Future<void> write(String kind, List<double> bbox, String json) async {
    final key = _keyOf(kind, bbox);
    final fileName = '$key.json';
    final dir = _kindDir(kind);
    final f = File('${dir.path}/$fileName');
    try {
      f.writeAsStringSync(json, flush: true);
    } catch (_) {
      return;
    }
    final items = _loadIndex();
    items.removeWhere(
        (e) => (e['dataset'] as String?) == kind && (e['file'] as String?) == fileName);
    items.add({
      'dataset': kind,
      'minLat': bbox[0],
      'minLon': bbox[1],
      'maxLat': bbox[2],
      'maxLon': bbox[3],
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'file': fileName,
    });
    _saveIndex(items);
  }

  /// 刷新底图：删除覆盖该 bbox 的全部条目与文件。
  Future<void> invalidate(List<double> bbox) async {
    final items = _loadIndex();
    final kept = <Map<String, dynamic>>[];
    for (final e in items) {
      final minLat = (e['minLat'] as num?)?.toDouble();
      final minLon = (e['minLon'] as num?)?.toDouble();
      final maxLat = (e['maxLat'] as num?)?.toDouble();
      final maxLon = (e['maxLon'] as num?)?.toDouble();
      if (minLat == null || minLon == null || maxLat == null || maxLon == null) {
        continue;
      }
      if (_covers([minLat, minLon, maxLat, maxLon], bbox)) {
        final kind = (e['dataset'] as String?) ?? '';
        final file = (e['file'] as String?) ?? '';
        if (kind.isNotEmpty && file.isNotEmpty) {
          try {
            final f = File('${root.path}/$kind/$file');
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
        continue;
      }
      kept.add(e);
    }
    _saveIndex(kept);
  }
}

// ===================== 抓取编排 =====================

/// 泛型抓取结果（内部用）。
class _LoadResult<T> {
  final DatasetReport report;
  final List<T> items;
  _LoadResult(this.report, this.items);
}

/// 底图抓取编排：缓存优先 → Overpass 竞速（仅未命中/刷新时）→ 失败乐观降级到旧缓存。
class BasemapFetcher {
  BasemapFetcher._();

  /// 道路去重键：名称 + 首尾点（精确匹配才算重复）。
  ///
  /// 用于"联网结果 + 内置兜底"合并时避免同一条路画两遍。
  static String _roadKey(RoadPoly r) {
    if (r.pts.isEmpty) return r.name;
    final f = r.pts.first, l = r.pts.last;
    return '${r.name}|${f[0]}|${f[1]}|${l[0]}|${l[1]}';
  }

  /// 内置地名的 `kind` → [PlaceLevel]（v3.39）。
  ///
  /// ## 为什么必须映射
  /// 旧实现把所有内置地名一律当成 [PlaceLevel.village] —— 这意味着
  /// `city`（信阳 8 个县市）、`town`（190 个乡镇）、`suburb`（33 个片区）
  /// 全部按村名级别排到最低优先级、最小字号，然后在注记避让里被路名
  /// 挤掉。用户看到的正是"市县镇名也常常不出现"。
  ///
  /// 映射依据：行政级别优先，其余（学校/医院/商场等 POI）按"居民点"
  /// 待遇处理，字号小、级别低，让位给行政地名。
  static PlaceLevel _bundledPlaceLevel(String kind) {
    switch (kind) {
      case 'city':
        return PlaceLevel.city;
      case 'county':
      case 'district':
        return PlaceLevel.city;
      case 'town':
      case 'townhall':
        return PlaceLevel.town;
      case 'suburb':
      case 'quarter':
        return PlaceLevel.suburb;
      case 'neighbourhood':
        return PlaceLevel.neighbourhood;
      case 'village':
        return PlaceLevel.village;
      case 'hamlet':
        return PlaceLevel.hamlet;
      case 'residential':
        return PlaceLevel.residential;
      default:
        // 学校/医院/商场/加油站等设施名：并入居民点级别，
        // 排在行政地名之后，不与村名争位置。
        return PlaceLevel.residential;
    }
  }

  /// 新路 [r] 是否与已收路网的某条**几何重合**（v3.39）。
  ///
  /// 判据：端点对端点最近距离 < 12m 且两段方向夹角 < 25°。
  /// 双向都试（数据源的折线走向可能相反），命中即视为同一条路。
  /// 12m 是实测出来的：OSM 与高德同名道路端点中位偏差 2.8m、
  /// P90 10.1m；取 12m 能压住绝大多数重复，又不会误伤并行的辅路
  /// （辅路与主路中心距一般 ≥ 8m，但**端点**几乎不会同时落在 12m 内
  /// 且方向一致，方向判据把这类误判挡住）。
  static bool _hasCoincident(
    Map<String, List<RoadPoly>> near,
    String Function(double lat, double lon) gk,
    RoadPoly r,
  ) {
    final a0 = r.pts.first, a1 = r.pts.last;
    final la0 = a0[0], lo0 = a0[1], la1 = a1[0], lo1 = a1[1];
    final dx = lo1 - lo0, dy = la1 - la0;
    final lenA = math.sqrt(dx * dx + dy * dy);
    if (lenA < 1e-9) return false;

    const tolDeg = 12.0 / 111320.0; // 12 米
    final cj = (la0 * 500).floor(), ci = (lo0 * 500).floor();
    for (var dj = -1; dj <= 1; dj++) {
      for (var di = -1; di <= 1; di++) {
        final bucket = near['${cj + dj}|${ci + di}'];
        if (bucket == null) continue;
        for (final o in bucket) {
          if (o.pts.length < 2) continue;
          final b0 = o.pts.first, b1 = o.pts.last;
          // 端点匹配（两种走向都试）
          final same = (b0[0] - la0).abs() < tolDeg &&
                  (b0[1] - lo0).abs() < tolDeg &&
                  (b1[0] - la1).abs() < tolDeg &&
                  (b1[1] - lo1).abs() < tolDeg;
          final rev = (b1[0] - la0).abs() < tolDeg &&
              (b1[1] - lo0).abs() < tolDeg &&
              (b0[0] - la1).abs() < tolDeg &&
              (b0[1] - lo1).abs() < tolDeg;
          if (!same && !rev) continue;
          // 方向一致性
          final ex = (rev ? b0[1] - b1[1] : b1[1] - b0[1]);
          final ey = (rev ? b0[0] - b1[0] : b1[0] - b0[0]);
          final lenB = math.sqrt(ex * ex + ey * ey);
          if (lenB < 1e-9) continue;
          final cos = (dx * ex + dy * ey) / (lenA * lenB);
          if (cos < 0.906) continue; // 夹角 > 25°
          return true;
        }
      }
    }
    return false;
  }

  /// 道路**全段重叠率**去重（v3.49，密集区双源重复修复）。
  ///
  /// [_hasCoincident] 只比整条路的首末端点：两源分段方式不同时
  /// （OSM 按路口切段、内置串成长链），短段压在长路中段、长链压过
  /// 多条短段，端点永远对不上，密集区同一条路必然画两遍。
  ///
  /// 本判据改按**长度加权采样**：候选路每 ~15m 采一个点，点落在
  /// 已收路网任一线段 12m 内且方向一致（|cos| ≥ 0.85）记为重叠；
  /// 重叠长度占候选总长 ≥ 70% 即判重复（网络优先，丢内置那条）。
  /// 已收路网按**全部线段**建网格（不是只登记端点），所以分段
  /// 不一致、部分重叠都能命中；平行辅路方向虽一致但距离通常
  /// >12m，或只有一小段贴近，重叠率达不到 70%，不会误删。
  ///
  /// **两级容差（v3.52）**：6666666.dxf 实测同一条车行道两源
  /// 中心线偏 9~16m 沿路游走——12m 单档只能罩住约一半长度，
  /// 重叠率够不到 70%，重复带整段留下（信茶大道东段画出 4 带）。
  /// 第二判据：20m 内重叠率 ≥85% **且** 12m 内 ≥40% 也判重复。
  /// 恒定 18m 外的真平行辅路 12m 重叠率为 0，过不了 40% 这道
  /// 闸，不会误删；方向判据 |cos| ≥ 0.85 两档不变。
  static bool roadMostlyOverlapsFor(
    List<RoadPoly> existing,
    RoadPoly candidate, {
    double tolM = 12.0,
    double threshold = 0.70,
    double farTolM = 20.0,
    double farThreshold = 0.85,
    double farNearMin = 0.40,

    /// 采样步长强制值（米）：空 = 自动（总长 <30m 每 5m、否则
    /// 15m，见 [_RoadSegGrid.overlapFractions]）；测试用它复现
    /// v3.53 之前的 15m 单步长口径。
    double? sampleStepM,
  }) {
    if (existing.isEmpty || candidate.pts.length < 2) return false;
    final grid = _RoadSegGrid(
      cosLat: _cosLatOf(candidate.pts.first[0]),
      tolM: tolM,
      tolFarM: farTolM,
    );
    for (final r in existing) {
      grid.register(r);
    }
    final fr = grid.overlapFractions(candidate, stepOverrideM: sampleStepM);
    return fr[0] >= threshold ||
        (fr[1] >= farThreshold && fr[0] >= farNearMin);
  }

  /// 合并后**端点延伸接路**（v3.52，道路缺口修复）。
  ///
  /// 缺口机制（6666666.dxf 实测 146 个悬空端点）：支路端点挂在
  /// 被去重删掉的内置路中心线上，去重后与保留路错开 2~4.5
  /// 图纸单位（6~13.5m），边线够不着、路口差一截。
  ///
  /// 对每条路的两个端点：距异路中心线 ≤[minGapM] 视为已接上
  /// 不动；(minGapM, maxGapM] 内有异路中心线、且端点末段方向
  /// 指向该异路（夹角 ≤[maxAngleDeg]）时，把端点延长到异路
  /// 中心线上的投影点（只追加点、不动原有点，每端最多延一次，
  /// 全部按延伸前的路网快照计算，不链式延伸）。方向不指向
  /// 任何路的真断头（死胡同）不延——方向闸就是为它设的。
  static List<RoadPoly> extendRoadEndsFor(
    List<RoadPoly> roads, {
    double maxGapM = 15.0,
    double minGapM = 2.0,
    double maxAngleDeg = 35.0,
  }) {
    if (roads.length < 2) return roads;
    double? anyLat;
    for (final r in roads) {
      if (r.pts.isNotEmpty) {
        anyLat = r.pts.first[0];
        break;
      }
    }
    if (anyLat == null) return roads;
    final cosLat = _cosLatOf(anyLat);
    final mPerDegLon = 111320.0 * cosLat;
    const mPerDegLat = 110540.0;
    const cellDeg = 0.002;
    // 线段记录：[lat1, lon1, lat2, lon2, roadIdx]，按 maxGapM 外扩登记
    final grid = <String, List<List<double>>>{};
    String gk(int i, int j) => '$i|$j';

    void regSeg(List<double> a, List<double> b, int ri) {
      final dy = (b[0] - a[0]) * mPerDegLat;
      final dx = (b[1] - a[1]) * mPerDegLon;
      final lenM = math.sqrt(dx * dx + dy * dy);
      if (lenM > 400) {
        final n = (lenM / 200).ceil();
        for (var s = 0; s < n; s++) {
          final t0 = s / n, t1 = (s + 1) / n;
          regSeg(
            [a[0] + (b[0] - a[0]) * t0, a[1] + (b[1] - a[1]) * t0],
            [a[0] + (b[0] - a[0]) * t1, a[1] + (b[1] - a[1]) * t1],
            ri,
          );
        }
        return;
      }
      final dLat = maxGapM / mPerDegLat;
      final dLon = maxGapM / mPerDegLon;
      final la0 = math.min(a[0], b[0]) - dLat;
      final la1 = math.max(a[0], b[0]) + dLat;
      final lo0 = math.min(a[1], b[1]) - dLon;
      final lo1 = math.max(a[1], b[1]) + dLon;
      final i0 = (la0 / cellDeg).floor(), i1 = (la1 / cellDeg).floor();
      final j0 = (lo0 / cellDeg).floor(), j1 = (lo1 / cellDeg).floor();
      final seg = [a[0], a[1], b[0], b[1], ri.toDouble()];
      for (var i = i0; i <= i1; i++) {
        for (var j = j0; j <= j1; j++) {
          (grid[gk(i, j)] ??= <List<double>>[]).add(seg);
        }
      }
    }

    for (var i = 0; i < roads.length; i++) {
      for (var k = 1; k < roads[i].pts.length; k++) {
        regSeg(roads[i].pts[k - 1], roads[i].pts[k], i);
      }
    }

    final cosLimit = math.cos(maxAngleDeg * math.pi / 180.0);

    /// 端点 [end]（相邻内点 [inner] 定外延方向）可延伸到的投影点；
    /// 已接上 / 无异路在射程内 / 方向不对 → null。
    List<double>? extensionFor(
        List<double> end, List<double> inner, int selfIdx) {
      final ex = (end[1] - inner[1]) * mPerDegLon;
      final ey = (end[0] - inner[0]) * mPerDegLat;
      final el = math.sqrt(ex * ex + ey * ey);
      if (el < 1e-9) return null;
      final ux = ex / el, uy = ey / el;
      final px = end[1] * mPerDegLon, py = end[0] * mPerDegLat;
      final bucket =
          grid[gk((end[0] / cellDeg).floor(), (end[1] / cellDeg).floor())];
      if (bucket == null) return null;
      var dMin = double.infinity;
      var bestD = double.infinity;
      List<double>? bestProj;
      for (final sg in bucket) {
        if (sg[4].toInt() == selfIdx) continue;
        final ax = sg[1] * mPerDegLon, ay = sg[0] * mPerDegLat;
        final bx = sg[3] * mPerDegLon, by = sg[2] * mPerDegLat;
        final dx = bx - ax, dy = by - ay;
        final l2 = dx * dx + dy * dy;
        var t = 0.0;
        if (l2 > 1e-12) {
          t = ((px - ax) * dx + (py - ay) * dy) / l2;
          if (t < 0) t = 0;
          if (t > 1) t = 1;
        }
        final qx = ax + dx * t, qy = ay + dy * t;
        final vx = qx - px, vy = qy - py;
        final d = math.sqrt(vx * vx + vy * vy);
        if (d < dMin) dMin = d;
        if (d > maxGapM || d < 1e-9) continue;
        final cos = (ux * vx + uy * vy) / d;
        if (cos < cosLimit) continue;
        if (d < bestD) {
          bestD = d;
          bestProj = [qy / mPerDegLat, qx / mPerDegLon];
        }
      }
      if (dMin <= minGapM) return null; // 已接上异路，不动
      return bestProj;
    }

    final out = <RoadPoly>[];
    for (var i = 0; i < roads.length; i++) {
      final r = roads[i];
      if (r.pts.length < 2) {
        out.add(r);
        continue;
      }
      final extS = extensionFor(r.pts.first, r.pts[1], i);
      final extE = extensionFor(r.pts.last, r.pts[r.pts.length - 2], i);
      if (extS == null && extE == null) {
        out.add(r);
        continue;
      }
      out.add(RoadPoly(
        [
          ?extS,
          ...r.pts,
          ?extE,
        ],
        r.grade,
        r.name,
      ));
    }
    return out;
  }

  static double _cosLatOf(double lat) =>
      math.cos(lat * math.pi / 180).abs().clamp(0.05, 1.0);

  /// 内置建筑并入前的几何去重（v3.45）。
  ///
  /// 背景：v3.39 起图幅模式恒并入内置底图，而 OSM 与高德两套建筑数据对
  /// 同一栋楼的**位置差 0.2~2m、轮廓几乎一致**。旧代码直接
  /// `for (final ring in rings) BuildingPoly([ring], '')` 全量叠加，
  /// 用户看到的就是"建筑矢量到处是重复的双轮廓"。
  ///
  /// 实测（用户 2026-11-29 的 DXF，以 bbox IoU ≥0.9 为金标准）：
  /// 122 栋里 **50 对**真重复，顶点数差**全部为 0**、面积比 ≥0.985，
  /// 但中心距跨度 0~1.33 图纸单位（1:3000 → 0~4m），不是固定小偏移。
  ///
  /// **不能用绝对中心距判据**：实测「距 ≤2m」只命中 12/50（24%），
  /// 放到 12m 才能到 94% 且开始误判。改用三个判据：
  ///   1. 顶点数差 ≤1（真重复 100% 相等，这条最硬）；
  ///   2. 面积比 ≥0.90（挡住"大楼 vs 裙房/门房"）；
  ///   3. bbox IoU ≥0.7（命中 50/50 = 100%，误判 0~2 对）。
  /// 联排建筑 bbox 只部分重叠（IoU <0.7），不会被误删。
  static List<List<List<double>>> _dedupeBuildingRings(
    List<BuildingPoly> existing,
    List<List<List<double>>> incoming,
  ) {
    const gcell = 0.0002; // 约 22m 网格（按 bbox 覆盖的所有格登记）
    final grid = <String, List<int>>{};
    // 每条记录：[minLa, minLo, maxLa, maxLo, area, nPts]
    final recs = <List<double>>[];

    String gk(int i, int j) => '$i|$j';

    // 超大环（实测 p100 = 3438m，超过 500m 的仅 214/1721771 个）若逐格登记
    // 会铺满上万个格。这里把登记与查询**对称截断**到 65×65 格：
    // 真重复的两份 bbox 偏移 <12m（<1 格），截断窗口最多错开 1 格，
    // 仍有 64/65 的格重合，不影响判定，但把最坏开销钉住了。
    const spanCap = 64;

    /// 生成环的判重指纹；顶点数 <3 视为非建筑，返回 null。
    List<double>? fingerprint(List<List<double>> r) {
      if (r.length < 3) return null;
      var la0 = double.infinity, lo0 = double.infinity;
      var la1 = -double.infinity, lo1 = -double.infinity;
      var acc = 0.0;
      for (var i = 0; i < r.length; i++) {
        final la = r[i][0], lo = r[i][1];
        if (la < la0) la0 = la;
        if (la > la1) la1 = la;
        if (lo < lo0) lo0 = lo;
        if (lo > lo1) lo1 = lo;
        final pj = r[i == 0 ? r.length - 1 : i - 1];
        acc += pj[1] * r[i][0] - r[i][1] * pj[0];
      }
      if (la1 <= la0 || lo1 <= lo0) return null;
      return [la0, lo0, la1, lo1, acc.abs() / 2, r.length.toDouble()];
    }

    void register(List<double> fp) {
      final idx = recs.length;
      recs.add(fp);
      final i0 = (fp[0] / gcell).floor(), i1 = (fp[2] / gcell).floor();
      final j0 = (fp[1] / gcell).floor(), j1 = (fp[3] / gcell).floor();
      final ni = math.min(i1 - i0, spanCap), nj = math.min(j1 - j0, spanCap);
      for (var i = i0; i <= i0 + ni; i++) {
        for (var j = j0; j <= j0 + nj; j++) {
          (grid[gk(i, j)] ??= <int>[]).add(idx);
        }
      }
    }

    for (final b in existing) {
      final fp = fingerprint(b.outer);
      if (fp != null) register(fp);
    }

    /// [a] 与已注册的 [recs] 里是否有几何重复。
    bool isDuplicate(List<double> a) {
      final nA = a[5], areaA = a[4];
      final ax0 = a[0], ay0 = a[1], ax1 = a[2], ay1 = a[3];
      final aBody = (ax1 - ax0) * (ay1 - ay0);
      final i0 = (ax0 / gcell).floor(), i1 = (ax1 / gcell).floor();
      final j0 = (ay0 / gcell).floor(), j1 = (ay1 / gcell).floor();
      final ni = math.min(i1 - i0, spanCap), nj = math.min(j1 - j0, spanCap);
      final seen = <int>{};
      for (var i = i0; i <= i0 + ni; i++) {
        for (var j = j0; j <= j0 + nj; j++) {
          final bucket = grid[gk(i, j)];
          if (bucket == null) continue;
          for (final k in bucket) {
            if (!seen.add(k)) continue;
            final b = recs[k];
            final bx0 = b[0], by0 = b[1], bx1 = b[2], by1 = b[3];
            final iw = math.min(ax1, bx1) - math.max(ax0, bx0);
            final ih = math.min(ay1, by1) - math.max(ay0, by0);
            if (iw <= 0 || ih <= 0) continue;
            final bBody = (bx1 - bx0) * (by1 - by0);
            final denom = aBody + bBody - iw * ih;
            if (denom <= 0) continue;
            final iou = iw * ih / denom;
            final hi = math.max(b[4], areaA), lo = math.min(b[4], areaA);
            if (hi <= 0) continue;
            final areaRatio = lo / hi;
            final vDiff = (b[5] - nA).abs();
            // 路径一（同精度，v3.45 原判据）：顶点数几乎相同 +
            // 面积相当 + bbox IoU ≥0.7。实测同源真重复顶点数差
            // 全部为 0，这条最硬，不能放松（会误删 3m 外邻楼）。
            if (vDiff <= 1 && areaRatio >= 0.90 && iou >= 0.7) {
              return true;
            }
            // 路径二（跨精度，v3.49）：网络精细轮廓（8~12 点）与
            // 内置粗矩形（4~5 点）画同一栋楼时，顶点数差必然 >1，
            // 路径一永远命中不了——这正是密集区"两套轮廓叠着画"
            // 的漏判口。跨精度时改看：面积比 ≥0.50（粗矩形面积
            // 与精细轮廓面积本就差一截，不能再卡 0.90）+ bbox
            // IoU ≥0.50 + 一方 bbox 中心落在另一方 bbox 内。
            // 只在 vDiff > 1 时启用，同精度邻楼（vDiff ≤1）仍走
            // 路径一的严判据，不受影响；联排邻楼 bbox IoU 低，
            // 也不会被这条误伤。
            if (vDiff > 1 && areaRatio >= 0.50 && iou >= 0.50) {
              final aCx = (ax0 + ax1) / 2, aCy = (ay0 + ay1) / 2;
              final bCx = (bx0 + bx1) / 2, bCy = (by0 + by1) / 2;
              final aInB = aCx >= bx0 && aCx <= bx1 && aCy >= by0 && aCy <= by1;
              final bInA = bCx >= ax0 && bCx <= ax1 && bCy >= ay0 && bCy <= ay1;
              if (aInB || bInA) return true;
            }
          }
        }
      }
      return false;
    }

    final out = <List<List<double>>>[];
    for (final r in incoming) {
      final fp = fingerprint(r);
      if (fp == null) continue;
      if (isDuplicate(fp)) continue;
      out.add(r);
      register(fp);
    }
    return out;
  }

  /// 测试/诊断入口：把 [incoming] 里与 [existing] 或彼此**几何重合**的环剔除。
  ///
  /// 与 [coverageBboxFor] 同一约定：私有实现 + 公开薄封装，供单元测试直接
  /// 断言去重行为（`_dedupeBuildingRings` 是库私有的，测试无法直接调用）。
  static List<List<List<double>>> dedupeBuildingRingsFor(
    List<BuildingPoly> existing,
    List<List<List<double>>> incoming,
  ) =>
      _dedupeBuildingRings(existing, incoming);

  /// 内置建筑**邻域抑制**（v3.47）：网络数据已经覆盖到的地方，不再补内置。
  ///
  /// ## 为什么需要这一层（与 [_dedupeBuildingRings] 分工不同）
  ///
  /// 去重只处理"同一栋楼被画两遍"。但用户实际看到的问题是更根本的一种：
  /// **同一片场地里同时存在两套精度完全不同的建筑库** —— 用户原话
  /// "2 个矢量程度不一样，看着是没重复，实际上是一个地方"。
  ///
  /// 实测（用户 2026-11-30 的 DXF，`98989.dxf`，68 栋建筑）：
  ///   - 粗族 56 栋：4 点矩形，填充率 0.917，21% 严格轴对齐；
  ///   - 精族 12 栋：8~12 点精细轮廓，填充率 0.684；
  ///   - 两族**在空间上互补**：20×20 网格下 coarse 占 50 格、fine 占 12 格，
  ///     **共有格只有 1 个（8%）**。
  ///
  /// 也就是说两族画的**本来就不是同一栋楼**：内置库（`.ovbld`）铺满全域、
  /// 以 4 点小矩形为主（该区域 955 环、面积中位数 107 ㎡），网络数据
  /// （Overpass/OSM）只在少数位置给出精细轮廓（68 栋、面积中位数 395 ㎡）。
  /// 这种情况下 bboxIoU / 中心距 / 形状指纹 / 整体平移 **全部 0 命中**
  /// （见 `_dedupeBuildingRings` 的注释），去重救不了观感问题。
  ///
  /// ## 判据：以网络建筑为"已覆盖"锚点，半径内不补内置
  ///
  /// 商业地形图的做法是"一个图幅只出一套建筑"。这里按**距离网络建筑的
  /// 远近**决定是否补内置：
  ///   - 距任一网络建筑 ≤ [radiusM] → 认为该处网络已有权威数据，丢弃内置环；
  ///   - 更远 → 网络没覆盖，内置用来补白。
  ///
  /// 半径取值依据（`98989.dxf` 该区域实测，网络 68 栋 / 内置 955 环）：
  ///   - 10m → 内置保留 94%；15m → 85%；20m → 77%；
  ///   - **25m → 70%；30m → 60%**；
  ///   - 40m → 46%；50m → 33%。
  /// 取 30m：既能把与网络建筑贴在一起的内置副本清掉，又不会在城市里
  /// 把内置库挖空（保留 60%，空白区域仍有建筑可画）。
  ///
  /// [existing] 是**已经确定的**建筑（网络数据 + 先前的内置批次），
  /// [incoming] 是本批待并入的内置环（每环是 `[[lat, lon], ...]`）。
  static List<List<List<double>>> _suppressBundledNearNet(
    List<BuildingPoly> existing,
    List<List<List<double>>> incoming, {
    double radiusM = 30.0,
  }) {
    if (existing.isEmpty || incoming.isEmpty) return incoming;

    // 参考纬度：取已有建筑的第一个点，缺失时按信阳（32.13°）兜底。
    var cosLat = math.cos(32.13 * math.pi / 180).abs();
    for (final b in existing) {
      final o = b.outer;
      if (o.isEmpty) continue;
      cosLat = math.cos(o.first[0] * math.pi / 180).abs();
      break;
    }
    cosLat = cosLat.clamp(0.05, 1.0);

    // 度 → 米（局部平面近似；30m 量级足够准）
    const mPerDegLat = 110540.0;
    final mPerDegLon = 111320.0 * cosLat;

    // **两个方向的格边长都取 radiusM**，查询时看 3×3 邻域才能保证覆盖
    // 半径内的全部候选。若经度共用纬度格（30m ≈ 0.00027°，在 32°N 只有
    // 22.9m），经度方向 23~30m 的副本会落到隔一格被漏判。
    final cellLat = radiusM / mPerDegLat;
    final cellLon = radiusM / mPerDegLon;
    final grid = <String, List<List<double>>>{};

    String gk(int i, int j) => '$i|$j';
    int gi(double lat) => (lat / cellLat).floor();
    int gj(double lon) => (lon / cellLon).floor();

    void register(double lat, double lon) {
      (grid[gk(gi(lat), gj(lon))] ??= <List<double>>[]).add([lat, lon]);
    }

    for (final b in existing) {
      final o = b.outer;
      if (o.isEmpty) continue;
      var la = 0.0, lo = 0.0;
      for (final p in o) {
        la += p[0];
        lo += p[1];
      }
      register(la / o.length, lo / o.length);
    }
    if (grid.isEmpty) return incoming;

    final out = <List<List<double>>>[];
    for (final r in incoming) {
      if (r.length < 3) continue;
      var la = 0.0, lo = 0.0;
      for (final p in r) {
        la += p[0];
        lo += p[1];
      }
      la /= r.length;
      lo /= r.length;

      var hit = false;
      final i0 = gi(la), j0 = gj(lo);
      outer:
      for (var i = i0 - 1; i <= i0 + 1 && !hit; i++) {
        for (var j = j0 - 1; j <= j0 + 1; j++) {
          final bucket = grid[gk(i, j)];
          if (bucket == null) continue;
          for (final q in bucket) {
            final dLat = (la - q[0]) * mPerDegLat;
            final dLon = (lo - q[1]) * mPerDegLon;
            if (dLat * dLat + dLon * dLon <= radiusM * radiusM) {
              hit = true;
              break outer;
            }
          }
        }
      }
      if (!hit) out.add(r);
    }
    return out;
  }

  /// 测试/诊断入口：内置建筑邻域抑制（与 [dedupeBuildingRingsFor] 同一约定）。
  static List<List<List<double>>> suppressBundledNearNetFor(
    List<BuildingPoly> existing,
    List<List<List<double>>> incoming, {
    double radiusM = 30.0,
  }) =>
      _suppressBundledNearNet(existing, incoming, radiusM: radiusM);

  /// 密集格抑制（v3.49）：网络建筑已经成片的格子，不再补内置粗矩形。
  ///
  /// [_suppressBundledNearNet] 的 30m 质心半径只能清掉"贴着网络
  /// 建筑"的内置环；密集区里网络建筑之间留下的空隙仍会被内置
  /// 4 点矩形填满，两套精度交错铺满同一片场地，图面就是用户说的
  /// "密集区处理得和垃圾一样"。商业地形图的做法是"一片区域只出
  /// 一套建筑"：这里按 [cellM] 米网格计数，某格里已有 ≥
  /// [minNetPerCell] 栋网络建筑，说明该格网络覆盖已经成片，
  /// 该格的内置环整格丢弃；网络稀疏的格子不受影响，内置仍补白。
  ///
  /// 只在 fetchFor 并入内置时串联在邻域抑制之后，不改变
  /// [_suppressBundledNearNet] 本身的半径语义（v3.47 测试锁定）。
  static List<List<List<double>>> _suppressBundledInDenseCells(
    List<BuildingPoly> existing,
    List<List<List<double>>> incoming, {
    double cellM = 100.0,
    int minNetPerCell = 3,
  }) {
    if (existing.isEmpty || incoming.isEmpty) return incoming;
    var cosLat = math.cos(32.13 * math.pi / 180).abs();
    for (final b in existing) {
      final o = b.outer;
      if (o.isEmpty) continue;
      cosLat = _cosLatOf(o.first[0]);
      break;
    }
    const mPerDegLat = 110540.0;
    final mPerDegLon = 111320.0 * cosLat;
    final cellLat = cellM / mPerDegLat;
    final cellLon = cellM / mPerDegLon;
    String gk(double lat, double lon) =>
        '${(lat / cellLat).floor()}|${(lon / cellLon).floor()}';

    // 用 bbox 中心而不是顶点平均：闭合环首点重复会让平均值偏向
    // 起点角，bbox 中心与环的记录方式无关，格归属更稳定。
    List<double>? centroid(List<List<double>> ring) {
      if (ring.length < 3) return null;
      var la0 = double.infinity, lo0 = double.infinity;
      var la1 = -double.infinity, lo1 = -double.infinity;
      for (final p in ring) {
        if (p[0] < la0) la0 = p[0];
        if (p[0] > la1) la1 = p[0];
        if (p[1] < lo0) lo0 = p[1];
        if (p[1] > lo1) lo1 = p[1];
      }
      return [(la0 + la1) / 2, (lo0 + lo1) / 2];
    }

    final counts = <String, int>{};
    for (final b in existing) {
      final c = centroid(b.outer);
      if (c == null) continue;
      counts[gk(c[0], c[1])] = (counts[gk(c[0], c[1])] ?? 0) + 1;
    }
    if (counts.isEmpty) return incoming;
    final out = <List<List<double>>>[];
    for (final r in incoming) {
      final c = centroid(r);
      if (c == null) continue;
      if ((counts[gk(c[0], c[1])] ?? 0) >= minNetPerCell) continue;
      out.add(r);
    }
    return out;
  }

  /// 测试/诊断入口：密集格抑制（与 [suppressBundledNearNetFor] 同一约定）。
  static List<List<List<double>>> suppressBundledInDenseCellsFor(
    List<BuildingPoly> existing,
    List<List<List<double>>> incoming, {
    double cellM = 100.0,
    int minNetPerCell = 3,
  }) =>
      _suppressBundledInDenseCells(existing, incoming,
          cellM: cellM, minNetPerCell: minNetPerCell);

  /// 环的实地面积（㎡，局部平面近似）。
  static double ringAreaM2For(List<List<double>> ring) {
    if (ring.length < 3) return 0;
    final cosLat = _cosLatOf(ring.first[0]);
    var sum = 0.0;
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i];
      final b = ring[(i + 1) % ring.length];
      sum += (a[1] * 111320.0 * cosLat) * (b[0] * 110540.0) -
          (b[1] * 111320.0 * cosLat) * (a[0] * 110540.0);
    }
    return sum.abs() / 2.0;
  }

  /// 道路**中心线**穿入建筑环内部的总长（米，采样近似）。
  ///
  /// 与 DXF 阶段 `_pushBuildingOffRoads` 分工不同：那边处理"建筑
  /// 贴着路边、边线蹭进建筑"的贴边问题（推开即可）；这里判的是
  /// "路直接从建筑中间穿过去"——跨源位置对不齐时内置粗矩形会
  /// 压在路上，推开救不了，只能整栋丢弃（道路为准）。
  /// 中心线在建筑外、只有边线蹭到建筑时本函数返回 0，不误伤
  /// 正常临街建筑。
  static double roadInsideBuildingMFor(
    List<List<double>> ring,
    List<RoadPoly> roads,
  ) {
    if (ring.length < 3 || roads.isEmpty) return 0;
    var la0 = double.infinity, lo0 = double.infinity;
    var la1 = -double.infinity, lo1 = -double.infinity;
    for (final p in ring) {
      if (p[0] < la0) la0 = p[0];
      if (p[0] > la1) la1 = p[0];
      if (p[1] < lo0) lo0 = p[1];
      if (p[1] > lo1) lo1 = p[1];
    }
    final cosLat = _cosLatOf((la0 + la1) / 2);
    const mPerDegLat = 110540.0;
    final mPerDegLon = 111320.0 * cosLat;
    const stepM = 2.0; // 采样步长（米）
    var insideM = 0.0;
    for (final r in roads) {
      final pts = r.pts;
      for (var k = 1; k < pts.length; k++) {
        final a = pts[k - 1], b = pts[k];
        // 段 bbox 与建筑 bbox 不交 → 跳过（绝大多数段在这里被滤掉）
        if (math.max(a[0], b[0]) < la0 || math.min(a[0], b[0]) > la1) continue;
        if (math.max(a[1], b[1]) < lo0 || math.min(a[1], b[1]) > lo1) continue;
        final segM = math.sqrt(math.pow((b[0] - a[0]) * mPerDegLat, 2) +
            math.pow((b[1] - a[1]) * mPerDegLon, 2));
        if (segM < 1e-6) continue;
        final n = math.max(1, (segM / stepM).ceil());
        for (var s = 0; s < n; s++) {
          final t = (s + 0.5) / n;
          final pt = [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];
          if (GeoUtil.pointInRingLatLon(pt, ring)) insideM += segM / n;
        }
      }
    }
    return insideM;
  }

  /// 内置建筑并入前的最后一道过滤（v3.50，v3.51 加细长碎片）：
  ///  1. 极小碎片：实地面积 < [minAreaM2]（默认 10㎡）——内置是
  ///     AI 提取，碎片比网络数据多（网络侧解析时已滤 <6㎡）；
  ///  2. 细长碎片：面积 < 60㎡ 且 bbox 长宽比 > 3.5——AI 提取的
  ///     墙线/围墙误检多是这种细条（4444.dxf 实测有 12.6×3.9m、
  ///     15×3.6m 的细条混在正常建筑里），真小房长宽比很少超 3.5；
  ///  3. 被道路中心线穿过：穿入长 > 8m 且 > 建筑 bbox 短边的
  ///     35%——路从建筑中间穿过去的整栋丢弃；大建筑只被小路
  ///     擦角（穿入短、占比低）的保留。
  static List<List<List<double>>> filterBundledBuildingsFor(
    List<List<List<double>>> rings,
    List<RoadPoly> roads, {
    double minAreaM2 = 10.0,
  }) {
    if (rings.isEmpty) return rings;
    final out = <List<List<double>>>[];
    for (final ring in rings) {
      if (ring.length < 3) continue;
      final area = ringAreaM2For(ring);
      if (area < minAreaM2) continue;
      var la0 = double.infinity, lo0 = double.infinity;
      var la1 = -double.infinity, lo1 = -double.infinity;
      for (final p in ring) {
        if (p[0] < la0) la0 = p[0];
        if (p[0] > la1) la1 = p[0];
        if (p[1] < lo0) lo0 = p[1];
        if (p[1] > lo1) lo1 = p[1];
      }
      final cosLat = _cosLatOf((la0 + la1) / 2);
      final hM = (la1 - la0) * 110540.0;
      final wM = (lo1 - lo0) * 111320.0 * cosLat;
      final shortSide = math.min(hM, wM);
      final longSide = math.max(hM, wM);
      if (area < 60.0 && shortSide > 0 && longSide / shortSide > 3.5) {
        continue;
      }
      if (roads.isNotEmpty) {
        final insideM = roadInsideBuildingMFor(ring, roads);
        if (insideM > 8.0 && shortSide > 0 && insideM > 0.35 * shortSide) {
          continue;
        }
      }
      out.add(ring);
    }
    return out;
  }

  /// 把 [incoming]（内置候选）并入 [base]（已收路网）：先按
  /// 路名+首末点精确键挡同一份数据读两遍，再按端点邻近判据
  /// [_hasCoincident]（v3.39）与全段重叠率两级判据（v3.49/v3.52）
  /// 丢掉与已收路网重合的候选（已收优先）。新收的路同步登记进
  /// 两个索引，后面的候选也跟它们比（内置内部自去重）。
  static List<RoadPoly> _mergeRoadsInto(
    List<RoadPoly> base,
    List<RoadPoly> incoming,
    double cosLat,
  ) {
    final merged = <RoadPoly>[...base];
    final seen = <String>{
      for (final r in base) _roadKey(r),
    };
    // 端点邻近网格（0.002°≈200m 格）：新路进来时查附近 3×3 格
    // 里的已有路，端点距离 <12m 且走向一致即判重合（v3.39）。
    final near = <String, List<RoadPoly>>{};
    String gk(double lat, double lon) =>
        '${(lat * 500).floor()}|${(lon * 500).floor()}';
    void register(RoadPoly r) {
      if (r.pts.isEmpty) return;
      for (final p in [r.pts.first, r.pts.last]) {
        (near[gk(p[0], p[1])] ??= <RoadPoly>[]).add(r);
      }
    }

    // v3.49：端点判据之外再加**全段重叠率**判据。端点判据
    // 只能挡住"两端都对得上"的重复；密集区分段不一致时
    // （短段压长路中段、长链压多条短段）端点永远对不上，
    // 同一条路必然画两遍。重叠率按全部线段采样，见
    // [roadMostlyOverlapsFor]。
    final segGrid = _RoadSegGrid(cosLat: cosLat);

    for (final r in base) {
      register(r);
      segGrid.register(r);
    }
    for (final rp in incoming) {
      if (rp.pts.length < 2) continue;
      if (!seen.add(_roadKey(rp))) continue;
      if (_hasCoincident(near, gk, rp)) continue;
      // v3.52 两级容差：12m 重叠率 ≥70%，或 20m ≥85%
      // 且 12m ≥40%（抓 9~16m 游走偏移的双源重复带，
      // 口径见 [roadMostlyOverlapsFor]）。
      final fr = segGrid.overlapFractions(rp);
      if (fr[0] >= 0.70 || (fr[1] >= 0.85 && fr[0] >= 0.40)) {
        continue;
      }
      merged.add(rp);
      register(rp);
      segGrid.register(rp);
    }
    return merged;
  }

  /// 建筑 auto 网络优先门槛：联网建筑达到此数即只用网络，
  /// 不并入内置旧粗矩形；低于此数视为联网为空/失败/稀疏，
  /// 才用内置兜底。5 栋是"该区域 OSM 建筑已被描过"的最低
  /// 证据——社区/村庄只要描过，远不止 5 栋；没描过则接近 0。
  static const int autoBuildingNetworkMin = 5;

  /// 道路 auto 合并门槛：去重后内置新增长度占合并总长比例
  /// 超过此值才真正合并（村道独有贡献大）；不超过说明内置
  /// 基本与网络重复，只用网络避免双源错位线束。
  static const double autoRoadBundledUniqueMinRatio = 0.10;

  /// 道路折线总长（米，局部平面近似）。
  static double _roadLengthM(RoadPoly r, double cosLat) {
    var total = 0.0;
    for (var k = 1; k < r.pts.length; k++) {
      final dy = (r.pts[k][0] - r.pts[k - 1][0]) * 110540.0;
      final dx = (r.pts[k][1] - r.pts[k - 1][1]) * 111320.0 * cosLat;
      total += math.sqrt(dx * dx + dy * dy);
    }
    return total;
  }

  /// 按 [RoadSource] 合并网络道路与内置道路（v3.53，照
  /// [mergeBundledBuildingsFor] 镜像）。
  ///
  ///  · [RoadSource.networkOnly]：原样返回 [network]；
  ///  · [RoadSource.bundledOnly]：只留内置（内部自去重）；
  ///    内置为空（或去重后为空）时回落 [network]，避免整图无路；
  ///  · [RoadSource.auto]：网络优先。先跑既有去重管线评估内置
  ///    独有贡献：新增长度占比 ≤[autoRoadBundledUniqueMinRatio]
  ///    时原样返回 [network]（内置基本是双源重复，合并只会带来
  ///    错位线束/碎片）；占比更高（村道联网稀疏）才合并补白。
  ///    网络为空时恒合并（内置兜底）。
  /// 合并路径（auto / bundledOnly）末尾保留 [extendRoadEndsFor]
  /// 端点延伸接路（v3.52）：去重删掉的路上挂着的支路端点会
  /// 悬空，合并后把够得着的端点延长接上。
  static List<RoadPoly> mergeBundledRoadsFor({
    required List<RoadPoly> network,
    required List<RoadPoly> bundled,
    required RoadSource source,
    required double cosLat,
  }) {
    switch (source) {
      case RoadSource.networkOnly:
        return network;
      case RoadSource.bundledOnly:
        // 只用内置就是只用内置：内置为空也绝不静默回落网络
        // （用户选了没效果的根因之一），空就空、报告会注明。
        if (bundled.isEmpty) return const [];
        final kept = _mergeRoadsInto(const [], bundled, cosLat);
        if (kept.isEmpty) return const [];
        return extendRoadEndsFor(kept);
      case RoadSource.auto:
        if (bundled.isEmpty) return network;
        final merged = _mergeRoadsInto(network, bundled, cosLat);
        if (network.isNotEmpty && merged.length > network.length) {
          // _mergeRoadsInto 以 network 为前缀，尾部即内置独有新增。
          var netLen = 0.0, addedLen = 0.0;
          for (var i = 0; i < merged.length; i++) {
            final len = _roadLengthM(merged[i], cosLat);
            if (i < network.length) {
              netLen += len;
            } else {
              addedLen += len;
            }
          }
          final total = netLen + addedLen;
          if (total > 0 &&
              addedLen / total <= autoRoadBundledUniqueMinRatio) {
            return network;
          }
        } else if (network.isNotEmpty) {
          return network; // 内置全部被去重，无独有贡献
        }
        return extendRoadEndsFor(merged);
    }
  }

  /// 按 [BuildingSource] 合并网络建筑与内置建筑环（v3.50）。
  ///
  ///  · [BuildingSource.networkOnly]：原样返回 [network]；
  ///  · [BuildingSource.bundledOnly]：只留内置（内部去重 + 过滤）；
  ///    内置为空时返回空（不回落网络，用户选择必须生效）；
  ///  · [BuildingSource.auto]：网络优先——联网建筑
  ///    ≥[autoBuildingNetworkMin] 栋原样返回 [network]，不并入
  ///    内置旧粗矩形；<门槛（为空/失败/稀疏）才走去重 → 邻域
  ///    抑制 → 密集格抑制 → 碎片/穿路过滤的内置兜底补白。
  /// [roads] 为合并后的最终路网，供穿路过滤用。
  static List<BuildingPoly> mergeBundledBuildingsFor({
    required List<BuildingPoly> network,
    required List<List<List<double>>> bundledRings,
    required List<RoadPoly> roads,
    required BuildingSource source,
  }) {
    switch (source) {
      case BuildingSource.networkOnly:
        return network;
      case BuildingSource.bundledOnly:
        // 只用内置就是只用内置：内置为空/全被过滤也绝不静默
        // 回落网络建筑（用户选了没效果的根因之一）。
        if (bundledRings.isEmpty) return const [];
        final deduped = _dedupeBuildingRings(const [], bundledRings);
        final kept = filterBundledBuildingsFor(deduped, roads);
        if (kept.isEmpty) return const [];
        return [for (final ring in kept) BuildingPoly([ring], '')];
      case BuildingSource.auto:
        if (network.length >= autoBuildingNetworkMin) return network;
        if (bundledRings.isEmpty) return network;
        final deduped = _dedupeBuildingRings(network, bundledRings);
        final suppressed = deduped.isEmpty
            ? deduped
            : _suppressBundledInDenseCells(
                network,
                _suppressBundledNearNet(network, deduped),
              );
        final kept = filterBundledBuildingsFor(suppressed, roads);
        if (kept.isEmpty) return network;
        return [
          ...network,
          for (final ring in kept) BuildingPoly([ring], ''),
        ];
    }
  }

  /// 给数据来源打标记（`+内置`），并避免重复叠加同一个后缀。
  static String _srcTag(String base, String tag) =>
      base.contains(tag) ? base : '$base$tag';

  /// 天地图兜底关键词枚举（OSM 地名为空或过少时）。
  static const List<String> tdtKeywords = ['小区', '村', '社区', '花园', '苑'];

  /// 按线路范围计算外扩 bbox `[minLat, minLon, maxLat, maxLon]`（±[rangeM] 米，纬度自适应）。
  static List<double> boundsOf(List<MapLabel> labels, double rangeM) {
    var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0;
    for (final l in labels) {
      if (l.lat < minLat) minLat = l.lat;
      if (l.lat > maxLat) maxLat = l.lat;
      if (l.lon < minLon) minLon = l.lon;
      if (l.lon > maxLon) maxLon = l.lon;
    }
    final midLat = (minLat + maxLat) / 2;
    final cosLat = math.cos(midLat * math.pi / 180).abs().clamp(0.05, 1.0);
    final padLat = rangeM / 110540.0;
    final padLon = rangeM / (111320.0 * cosLat);
    return [minLat - padLat, minLon - padLon, maxLat + padLat, maxLon + padLon];
  }

  /// 抓取底图（幂等、可离线复用）。

  /// 道路按 bbox **几何截断**：把折线切成落在框内的若干连续段，跨边界处用
  /// 插值交点收口（不过度外溢）。
  ///
  /// 为什么必须这样：旧实现"任一点在框内就保留整条"，于是横穿县城的国道
  /// 只要蹭到 100m 范围就被整条（可达数十公里）写进 DXF——用户反馈
  /// "导出的矢量图路超级长"。现在只留线路附近那一段。
  /// **点到线路的最短距离（米）**——沿线路缓冲裁剪的基础。
  ///
  /// 为什么不用矩形包围盒：线路常是 L 形/斜向/折返的，包围盒会把离线路很远的
  /// 角落也框进来（用户反馈"导出的矢量还是太广"）。做线路设计要的是
  /// **沿轨迹附近 N 米**，所以按到折线的距离判定。
  static double distToRouteM(List<MapLabel> labels, double lat, double lon) {
    final segs = _routeSegmentsCached(labels);
    if (segs.isEmpty) return 0;

    // **先用 bbox 粗筛**（v3.29 性能）：绝大多数建筑离线路很远，
    // 先用"线路外包框 + 500m"排除，省掉逐段的三角运算。
    if (lat < _cacheMinLat - 0.005 || lat > _cacheMaxLat + 0.005) {
      return 1e7; // 远到不可能在缓冲内（调用方只比较 <= rangeM）
    }
    if (lon < _cacheMinLon - 0.005 || lon > _cacheMaxLon + 0.005) {
      return 1e7;
    }

    var best = double.infinity;
    for (final seg in segs) {
      final d = _distToSegM(lat, lon, seg[0], seg[1], seg[2], seg[3]);
      if (d < best) best = d;
    }
    return best;
  }

  // ---- 线段表缓存（v3.29）----
  //
  // 导出一张图要对**几万个建筑顶点**算"到线路的距离"。
  // 原实现每次调用都重建线段表（遍历 + 分组 + 排序 labels），
  // 实测 300 点线路导出 8.9 秒，主要耗在这里。
  // 现在按 labels 的"指纹"缓存，同一批点只建一次。
  static List<List<double>>? _segCache;
  static String _segCacheKey = '';
  static double _cacheMinLat = 0, _cacheMaxLat = 0;
  static double _cacheMinLon = 0, _cacheMaxLon = 0;

  static List<List<double>> _routeSegmentsCached(List<MapLabel> labels) {
    // 指纹：全部点的坐标 + 线组 + 序号哈希。旧指纹只有点数+首尾 id，
    // 挪动中间点（id/点数不变）会命中旧线段表与旧外包框，裁剪结果
    // 停留在挪点前的位置。数值哈希 O(n)，与逐段距离计算同量级。
    var h = 0x811c9dc5 ^ labels.length;
    for (final l in labels) {
      h = (h ^ l.lat.hashCode) * 0x01000193;
      h = (h ^ l.lon.hashCode) * 0x01000193;
      h = (h ^ l.lineGroupId.hashCode) * 0x01000193;
      h = (h ^ l.seq) * 0x01000193;
    }
    final key = '$h';
    if (_segCache != null && key == _segCacheKey) return _segCache!;

    final segs = _routeSegments(labels);
    // 同时算出行程外包框（用于快速排除）
    var mnLa = double.infinity, mxLa = -double.infinity;
    var mnLo = double.infinity, mxLo = -double.infinity;
    for (final l in labels) {
      if (l.lat < mnLa) mnLa = l.lat;
      if (l.lat > mxLa) mxLa = l.lat;
      if (l.lon < mnLo) mnLo = l.lon;
      if (l.lon > mxLo) mxLo = l.lon;
    }
    _cacheMinLat = mnLa;
    _cacheMaxLat = mxLa;
    _cacheMinLon = mnLo;
    _cacheMaxLon = mxLo;
    _segCache = segs;
    _segCacheKey = key;
    return segs;
  }

  /// 把点按线组串成折线段 `[lat1, lon1, lat2, lon2]`（同组按 seq；无组则整条）。
  static List<List<double>> _routeSegments(List<MapLabel> labels) {
    final groups = <String, List<MapLabel>>{};
    for (final l in labels) {
      groups.putIfAbsent(l.lineGroupId, () => <MapLabel>[]).add(l);
    }
    final out = <List<double>>[];
    for (final g in groups.values) {
      final pts = List<MapLabel>.from(g)
        ..sort((a, b) => a.seq.compareTo(b.seq));
      for (var i = 1; i < pts.length; i++) {
        out.add([pts[i - 1].lat, pts[i - 1].lon, pts[i].lat, pts[i].lon]);
      }
    }
    return out;
  }

  /// 点到线段的最短距离（米，局部平面近似，50m~1km 量级足够准）。
  static double _distToSegM(double lat, double lon, double aLat, double aLon,
      double bLat, double bLon) {
    final cosLat = math.cos(lat * math.pi / 180).abs().clamp(0.05, 1.0);
    final ax = (aLon - lon) * 111320.0 * cosLat;
    final ay = (aLat - lat) * 110540.0;
    final bx = (bLon - lon) * 111320.0 * cosLat;
    final by = (bLat - lat) * 110540.0;
    final dx = bx - ax, dy = by - ay;
    final l2 = dx * dx + dy * dy;
    double t = 0;
    if (l2 > 0) t = ((-ax) * dx + (-ay) * dy) / l2;
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    final px = ax + dx * t, py = ay + dy * t;
    return math.sqrt(px * px + py * py);
  }

  /// 周边要素（电力/水系）按**沿线路缓冲**裁剪，与道路同口径。
  static List<ExtraPoly> cropExtrasToRoute(
      List<ExtraPoly> items, List<MapLabel> labels, double rangeM) {
    bool inside(double la, double lo) => distToRouteM(labels, la, lo) <= rangeM;
    // v3.48：与道路同口径，先加密再判顶点（电力/水系同样是稀疏长直段）。
    final step = math.max(2.0, rangeM * 0.35);
    final out = <ExtraPoly>[];
    for (final e0 in items) {
      final e = ExtraPoly(
          _densifyPath(e0.pts, step), e0.kind, e0.name);
      var cur = <List<double>>[];
      for (var i = 0; i < e.pts.length; i++) {
        final p = e.pts[i];
        if (inside(p[0], p[1])) {
          if (cur.isEmpty && i > 0) {
            final q = e.pts[i - 1];
            cur.add(_clipSegWith(q[0], q[1], p[0], p[1], inside) ?? p);
          }
          cur.add(p);
        } else if (cur.isNotEmpty) {
          final q = e.pts[i - 1];
          cur.add(_clipSegWith(q[0], q[1], p[0], p[1], inside) ?? q);
          if (cur.length >= 2) out.add(ExtraPoly(cur, e.kind, e.name));
          cur = <List<double>>[];
        }
      }
      if (cur.length >= 2) out.add(ExtraPoly(cur, e.kind, e.name));
    }
    return out;
  }

  /// 周边要素（电力/水系）按**矩形框**裁剪（图幅模式）。
  static List<ExtraPoly> cropExtrasToBbox(
      List<ExtraPoly> items, List<double> bbox) {
    bool inside(double la, double lo) => _inBbox(la, lo, bbox);
    // v3.48：同 cropExtrasToRoute，先按 25 米加密再判顶点。
    final out = <ExtraPoly>[];
    for (final e0 in items) {
      final e = ExtraPoly(_densifyPath(e0.pts, 25.0), e0.kind, e0.name);
      var cur = <List<double>>[];
      for (var i = 0; i < e.pts.length; i++) {
        final p = e.pts[i];
        if (inside(p[0], p[1])) {
          if (cur.isEmpty && i > 0) {
            final q = e.pts[i - 1];
            cur.add(_clipSegWith(q[0], q[1], p[0], p[1], inside) ?? p);
          }
          cur.add(p);
        } else if (cur.isNotEmpty) {
          final q = e.pts[i - 1];
          cur.add(_clipSegWith(q[0], q[1], p[0], p[1], inside) ?? q);
          if (cur.length >= 2) out.add(ExtraPoly(cur, e.kind, e.name));
          cur = <List<double>>[];
        }
      }
      if (cur.length >= 2) out.add(ExtraPoly(cur, e.kind, e.name));
    }
    return out;
  }

  /// 按 [stepM] 米把折线打断，返回加密后的点列（端点保持原样）。
  ///
  /// 只服务于裁剪判据：加密越密，缓冲带边界处的"顶点级 inside"就越接近
  /// 真实的"这一段与带是否有交集"。
  static List<List<double>> _densifyPath(List<List<double>> pts, double stepM) {
    if (pts.length < 2 || stepM <= 0) return pts;
    const mPerDegLat = 110540.0;
    final mPerDegLon = 111320.0 *
        math.cos(pts.first[0] * math.pi / 180).abs().clamp(0.05, 1.0);
    final out = <List<double>>[
      [pts.first[0], pts.first[1]]
    ];
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1], b = pts[i];
      final dy = (b[0] - a[0]) * mPerDegLat;
      final dx = (b[1] - a[1]) * mPerDegLon;
      final len = math.sqrt(dx * dx + dy * dy);
      var k = (len / stepM).ceil();
      if (k < 1) k = 1;
      if (k > 400) k = 400;
      for (var j = 1; j <= k; j++) {
        final s = j / k;
        out.add([a[0] + (b[0] - a[0]) * s, a[1] + (b[1] - a[1]) * s]);
      }
    }
    return out;
  }

  /// 道路按**到线路的距离**裁剪（缓冲带），保留落到带内的连续段，边界插值收口。
  ///
  /// ## 为什么必须先加密（v3.48）
  /// 内置路网顶点极稀疏：实测 98989.dxf 那张图对应的区域有 2560 条路，
  /// 点数 `p50` 只有 9 个，大量是 **2 点直线段**。旧实现只判**折线顶点**
  /// 是否在带内，于是一条 300 米直路的两个端点都落在 30 米缓冲带外时，
  /// **整条路直接消失** —— 哪怕它的中段正好横穿带内。
  ///
  /// 实测（该区域唯一 rid 2560 条、总长 1,127,537 米，线路取图里 GanLu 44 点）：
  ///  · 走廊 30m：旧实现只留 **8 条 / 932m**，按段细分后应有 **21 条 / 2046m**
  ///    （丢 62% 条数、54% 长度）；
  ///  · 走廊 100m：旧实现 38 条 / 5590m，细分后 48 条 / 7393m（丢 21% / 24%）。
  /// 这就是用户说的"30 米和 100 米导出来还是乱七八糟、道路不像道路"。
  ///
  /// 现在先按 [stepM]（默认 `rangeM*0.35`，最少 2 米）把长段打断，再走原来的
  /// 顶点判据，跨界处仍由 [_clipSegWith] 二分收口。
  static List<RoadPoly> cropRoadsToRoute(
      List<RoadPoly> items, List<MapLabel> labels, double rangeM) {
    bool inside(double la, double lo) => distToRouteM(labels, la, lo) <= rangeM;
    final step = math.max(2.0, rangeM * 0.35);
    final out = <RoadPoly>[];
    for (final r0 in items) {
      final r = RoadPoly(_densifyPath(r0.pts, step), r0.grade, r0.name);
      var cur = <List<double>>[];
      for (var i = 0; i < r.pts.length; i++) {
        final p = r.pts[i];
        if (inside(p[0], p[1])) {
          if (cur.isEmpty && i > 0) {
            final q = r.pts[i - 1];
            cur.add(_clipSegWith(q[0], q[1], p[0], p[1], inside) ?? p);
          }
          cur.add(p);
        } else if (cur.isNotEmpty) {
          final q = r.pts[i - 1];
          cur.add(_clipSegWith(q[0], q[1], p[0], p[1], inside) ?? q);
          if (cur.length >= 2) out.add(RoadPoly(cur, r.grade, r.name));
          cur = <List<double>>[];
        }
      }
      if (cur.length >= 2) out.add(RoadPoly(cur, r.grade, r.name));
    }
    return out;
  }

  /// 段与「inside 区域」的交点（两端须分处内外），二分逼近。
  static List<double>? _clipSegWith(double aLat, double aLon, double bLat,
      double bLon, bool Function(double, double) inside) {
    final inA = inside(aLat, aLon);
    final inB = inside(bLat, bLon);
    if (inA == inB) return null;
    var xLat = aLat, xLon = aLon, yLat = bLat, yLon = bLon;
    if (inA) {
      xLat = bLat; xLon = bLon; yLat = aLat; yLon = aLon;
    }
    var lo = 0.0, hi = 1.0;
    for (var i = 0; i < 20; i++) {
      final t = (lo + hi) / 2;
      if (inside(xLat + (yLat - xLat) * t, xLon + (yLon - xLon) * t)) {
        hi = t;
      } else {
        lo = t;
      }
    }
    return [xLat + (yLat - xLat) * hi, xLon + (yLon - xLon) * hi];
  }

  static List<RoadPoly> cropRoadsToBbox(List<RoadPoly> items, List<double> bbox) {
    final out = <RoadPoly>[];
    for (final r0 in items) {
      // v3.48：同 cropRoadsToRoute，先加密再判顶点，否则横穿整个框的
      // 2 点长段（两端都在框外）会被整段丢掉。这里没有 rangeM，
      // 取 25 米作为通用步长。
      final r = RoadPoly(_densifyPath(r0.pts, 25.0), r0.grade, r0.name);
      var cur = <List<double>>[];
      for (var i = 0; i < r.pts.length; i++) {
        final p = r.pts[i];
        if (_inBbox(p[0], p[1], bbox)) {
          if (cur.isEmpty && i > 0) {
            final q = r.pts[i - 1];
            cur.add(clipSegToBbox(q[0], q[1], p[0], p[1], bbox) ?? p);
          }
          cur.add(p);
        } else if (cur.isNotEmpty) {
          final q = r.pts[i - 1];
          cur.add(clipSegToBbox(q[0], q[1], p[0], p[1], bbox) ?? q);
          if (cur.length >= 2) out.add(RoadPoly(cur, r.grade, r.name));
          cur = <List<double>>[];
        }
      }
      if (cur.length >= 2) out.add(RoadPoly(cur, r.grade, r.name));
    }
    return out;
  }

  /// 线段 (aLat,aLon)-(bLat,bLon) 与 bbox 的边界交点（两端须分处框内外），
  /// 二分逼近。方向自适应：无论"入框"还是"出框"都能取到边界点。
  static List<double>? clipSegToBbox(
      double aLat, double aLon, double bLat, double bLon, List<double> bbox) {
    final inA = _inBbox(aLat, aLon, bbox);
    final inB = _inBbox(bLat, bLon, bbox);
    if (inA == inB) return null; // 同侧：无边界交点（调用方已按进出分好情况）
    // 统一为「x 在框外 → y 在框内」，二分求最后一个框外点之后的边界。
    var xLat = aLat, xLon = aLon, yLat = bLat, yLon = bLon;
    if (inA) {
      xLat = bLat; xLon = bLon; yLat = aLat; yLon = aLon;
    }
    var lo = 0.0, hi = 1.0;
    for (var i = 0; i < 20; i++) {
      final t = (lo + hi) / 2;
      if (_inBbox(xLat + (yLat - xLat) * t, xLon + (yLon - xLon) * t, bbox)) {
        hi = t;
      } else {
        lo = t;
      }
    }
    return [xLat + (yLat - xLat) * hi, xLon + (yLon - xLon) * hi];
  }

  static Future<BasemapData> fetchFor(
    List<MapLabel> labels, {
    double rangeM = 50,
    /// **图幅模式的外包框**（`[minLat, minLon, maxLat, maxLon]`）。
    ///
    /// 出图要的是"整幅图上都有底图"，不是"只在线路两侧 50 米有底图"。
    /// 传入图幅覆盖范围后，抓取与裁剪都按这个矩形走，图面才不会一大片空白
    /// （这正是用户反馈"建筑不全、很多道路没有、村庄名字经常没有"的根因）。
    List<double>? bboxOverride,
    /// 是否按**沿线路缓冲**裁剪。`false` = 按 [bboxOverride] 矩形裁剪（图幅模式）。
    bool corridorMode = true,
    String tdtKey = '',
    String amapKey = '',
    String overpassEndpoints = '', // 用户自定义 Overpass 端点原文（多分隔符；空=用内置）
    bool useTdt = true,
    bool convertGcj = true, // 高德/天地图检索 POI 为 GCJ-02，默认纠偏为 WGS84
    bool refresh = false,
    bool includeExtras = true, // 电力线 / 水系（导出面板可关）
    BasemapCache? cache,

    /// 建筑轮廓图源（v3.50）：默认自动（网络优先，见 [BuildingSource]）。
    /// 只影响建筑的合并口径，不影响抓取/缓存（同一份网络数据
    /// 按所选口径合并），切换后无需刷新缓存即可生效。
    BuildingSource buildingSource = BuildingSource.auto,

    /// 道路图源（v3.53）：默认自动（网络优先，见 [RoadSource]）。
    /// 只影响道路的合并口径，不影响抓取/缓存，口径同上。
    RoadSource roadSource = RoadSource.auto,
  }) async {
    if (labels.isEmpty && bboxOverride == null) return BasemapData.empty();
    final bbox = bboxOverride ?? boundsOf(labels, rangeM);
    final bboxStr = '${bbox[0]},${bbox[1]},${bbox[2]},${bbox[3]}';
    // 裁剪口径：图幅模式按矩形框裁（整幅图都有底图）；沿线模式按线路缓冲带裁。
    final corridor = corridorMode && labels.isNotEmpty;
    bool inBbox(double la, double lo) => _inBbox(la, lo, bbox);
    final c = cache ?? await BasemapCache.open();

    final overpassEps = OverpassEndpoints.resolve(overpassEndpoints);

    final roadsF = _load<RoadPoly>(
      kind: 'roads',
      query: OverpassClient.buildRoadsQuery(bboxStr),
      bbox: bbox,
      cache: c,
      refresh: refresh,
      endpoints: overpassEps,
      parse: OverpassClient.parseRoads,
      // ⚠️ 关键修复（v3.9.2）：道路必须**沿边界几何截断**，不是"点中即保留整条"。
      // 沿线路缓冲裁剪（不是矩形包围盒）：只留轨迹附近 rangeM 米内的路。
      crop: (items) => corridor
          ? cropRoadsToRoute(items, labels, rangeM)
          : cropRoadsToBbox(items, bbox),
    );
    final bldF = _load<BuildingPoly>(
      kind: 'buildings',
      query: OverpassClient.buildBuildingsQuery(bboxStr),
      bbox: bbox,
      cache: c,
      refresh: refresh,
      endpoints: overpassEps,
      parse: OverpassClient.parseBuildings,
      crop: (items) => items
          .where((b) => corridor
              ? b.outer.any(
                  (p) => distToRouteM(labels, p[0], p[1]) <= rangeM)
              : b.outer.any((p) => inBbox(p[0], p[1])))
          .toList(),
    );
    final plcF = _load<PlaceFeature>(
      kind: 'places',
      query: OverpassClient.buildPlacesQuery(bboxStr),
      bbox: bbox,
      cache: c,
      refresh: refresh,
      endpoints: overpassEps,
      parse: OverpassClient.parsePlaces,
      crop: (items) => items
          .where((p) => corridor
              ? distToRouteM(labels, p.lat, p.lon) <= rangeM
              : inBbox(p.lat, p.lon))
          .toList(),
    );

    final extrasF = includeExtras
        ? _load<ExtraPoly>(
            kind: 'extras',
            query: OverpassClient.buildExtrasQuery(bboxStr),
            bbox: bbox,
            cache: c,
            refresh: refresh,
            endpoints: overpassEps,
            parse: OverpassClient.parseExtras,
            crop: (items) => corridor
          ? cropExtrasToRoute(items, labels, rangeM)
          : cropExtrasToBbox(items, bbox),
          )
        : Future.value(_LoadResult<ExtraPoly>(
            const DatasetReport(FetchState.failed, error: '未开启'),
            const [],
          ));

    final roads = await roadsF;
    final buildings = await bldF;
    var places = await plcF;
    final extras = await extrasF;

    var placesReport = places.report;
    // 地名兜底：OSM 地名过少时按关键词枚举补名（仅补点/地名，不参与几何）。
    // **优先级（第二十批）**：高德（已配 key）> 天地图（已配 key）——
    // 高德 POI 覆盖与准确率更好；高德取不到（未配 key / 失败 / 无结果）
    // 才回落天地图，未配高德 key 时行为与第十九批完全一致。
    // [useTdt] 为导出对话框的「地名兜底」总开关：关掉则两源都不兜底（与旧版一致）。
    if (useTdt && places.items.length < 3) {
      final extra = <PlaceFeature>[];
      String suffix = '';
      if (amapKey.isNotEmpty) {
        extra.addAll(await _poiByKeywords(
            bbox, (kw) => AmapClient.poiInBounds(bbox, kw, amapKey,
                convertGcj: convertGcj)));
        if (extra.isNotEmpty) suffix = '+amap';
      }
      if (extra.isEmpty && useTdt && tdtKey.isNotEmpty) {
        extra.addAll(await _poiByKeywords(bbox,
            (kw) => TiandituClient.poiInBounds(bbox, kw, tdtKey,
                convertGcj: convertGcj)));
        if (extra.isNotEmpty) suffix = '+tdt';
      }
      final merged = _mergePlaces(places.items, extra);
      if (merged.length > places.items.length) {
        places = _LoadResult(
          DatasetReport(
            placesReport.state == FetchState.failed
                ? FetchState.ok
                : placesReport.state,
            source: '${placesReport.source}$suffix',
            error: placesReport.error,
            count: merged.length,
          ),
          merged,
        );
        placesReport = places.report;
      }
    }

    // **使用层兜底裁剪（关键，双重防线之 2）**：不论地名来自 OSM 缓存 / 网络 /
    // 天地图 / 高德兜底，出口统一按本次 bbox 再裁一次。即使命中"污染期"写入的
    // 旧地名缓存（项目级近乎永久），也不会把范围外的地名带进 DXF
    // （用户复现的"矢量图外侧很远处密密麻麻的名字"）。count 同步修正，口径一致。
    // 出口再按**沿线路缓冲**兜底裁一次（含容差），矩形包围盒不再作为最终口径。
    final finalPlaces = corridor
        ? cropPlacesToRoute(places.items, labels, rangeM + placeCropTolM)
        : cropPlaces(places.items, bbox);
    if (finalPlaces.length != places.items.length) {
      places = _LoadResult(
        DatasetReport(
          placesReport.state,
          source: placesReport.source,
          error: placesReport.error,
          count: finalPlaces.length,
          emptyAnswer: placesReport.emptyAnswer,
        ),
        finalPlaces,
      );
      placesReport = places.report;
    }

    // ---------------------------------------------------------------
    // **内置兜底底图**（离线，随包 21MB）
    //
    // 现场没信号时 Overpass/高德/天地图全都拿不到数据，出图就是空白背景。
    // 这里在"网络结果为空 / 失败"时补上随包的信阳矢量数据。
    //
    // 只在**确实缺数据**时补：联网已经抓到的东西优先（用户口径
    // "抓取什么样子就什么样子"），避免内置旧数据覆盖新数据。
    // ---------------------------------------------------------------
    var roadsOut = roads.items;
    var buildingsOut = buildings.items;
    // 只用内置：先把网络结果清掉再并内置。内置不可用/不覆盖/
    // 为空时结果就是空并在报告注明，绝不静默回落网络
    // （用户选「只用内置」感觉没效果的根因）。
    if (roadSource == RoadSource.bundledOnly) roadsOut = const [];
    if (buildingSource == BuildingSource.bundledOnly) {
      buildingsOut = const [];
    }
    var placesOut = places.items;
    var roadsReport = roads.report;
    var bldReport = buildings.report;
    // 只用内置的报告先归零归源，后续并入内置成功再更新计数；
    // 内置无数据时报告如实写「内置 0 项」，不冒充网络条数。
    if (roadSource == RoadSource.bundledOnly) {
      roadsReport = const DatasetReport(FetchState.ok,
          source: '内置', count: 0);
    }
    if (buildingSource == BuildingSource.bundledOnly) {
      bldReport = const DatasetReport(FetchState.ok,
          source: '内置', count: 0);
    }

    if (BundledBasemap.enabled) {
      // 判据不是"是否为空"，而是"**是否少到不够用**"。
      //
      // 用户实测：他那边 Overpass 抓到了 4 条道路、0 栋建筑、0 个地名，
      // 于是 `isEmpty` 判据全部跳过 → 兜底底图没生效（原话"地图包好像没起作用"）。
      // 但 4 条路画不出一张勘察图：现场要的是成片的建筑轮廓与路网。
      //
      // 所以改成数量门槛：少于这些条数就**补全**（取并集，不是替换），
      // 既保证图面够用，又不会把联网抓到的新数据丢掉。
      const minRoads = 40; // 一张 A3 勘察图至少要这个量级的道路
      const minPlaces = 5;

      // **图幅口径下必修（v3.39）**：Overpass 在国内只覆盖主路 + 部分小路，
      // 而随包内置的是高德矢量瓦片全量路网（20.5 万条，含村道/小区内部路）。
      // 旧逻辑只在"联网结果少于 40 条"时才补内置 —— 只要 Overpass 回了几十
      // 上百条主路，内置那几千条小路就永远不进来，这正是用户反复反馈
      // "道路太少/小路出不来"的根因。
      //
      // 图幅模式要的是"整幅图都有底图"，所以这里改为**始终并入内置**，
      // 网络结果优先、内置只补缺（按路名+首末点去重）。走廊模式下仍走旧门槛
      // （走廊只要贴着线路那几十条，补 7000 条反而画乱）。
      final frameMode = bboxOverride != null;
      // 道路图源开关（v3.53）：只用网络时永不并入内置；只用内置
      // 时恒并入（哪怕网络已经抓够）；自动沿用原门槛/图幅口径。
      final needRoads = switch (roadSource) {
        RoadSource.networkOnly => false,
        RoadSource.bundledOnly => true,
        RoadSource.auto => frameMode || roadsOut.length < minRoads,
      };
      // 建筑图源开关（v3.50）：只用网络时永不并入内置；只用内置时
      // 恒并入（哪怕网络已经抓够）；自动=网络优先：联网建筑
      // ≥autoBuildingNetworkMin 栋就不碰内置旧粗矩形（图幅模式
      // 也不再强制合并——双源叠加根源），<门槛才内置兜底。
      final needBld = switch (buildingSource) {
        BuildingSource.networkOnly => false,
        BuildingSource.bundledOnly => true,
        BuildingSource.auto =>
          buildingsOut.length < autoBuildingNetworkMin,
      };
      final needPlaces = frameMode || placesOut.length < minPlaces;
      if ((needRoads || needBld || needPlaces) &&
          BundledBasemap.covers(
              /* lonMin */ bbox[1],
              /* latMin */ bbox[0],
              /* lonMax */ bbox[3],
              /* latMax */ bbox[2])) {
        try {
          final bundled = await BundledBasemap.instance;
          if (needRoads && bundled.roadsLoaded) {
            final br = bundled.roadsIn(bbox[1], bbox[0], bbox[3], bbox[2]);
            // 道路合并管线（v3.39 端点判据 → v3.49 全段重叠率 →
            // v3.52 两级容差 + 端点延伸接路）与图源开关统一收
            // 在 [mergeBundledRoadsFor] 里，口径见其文档。
            final bundledPolys = <RoadPoly>[
              for (final r in br)
                if (r.pts.length >= 2)
                  RoadPoly(r.pts, OverpassClient.gradeOf(r.highway), r.name),
            ];
            final netBefore = roadsOut;
            roadsOut = mergeBundledRoadsFor(
              network: roadsOut,
              bundled: bundledPolys,
              source: roadSource,
              cosLat: _cosLatOf((bbox[0] + bbox[2]) / 2),
            );
            // mergeBundledRoadsFor 未实际合并/替换时原样返回
            // 网络列表（同一对象）；换了数据才更新报告来源与计数。
            if (!identical(roadsOut, netBefore) ||
                roadSource == RoadSource.bundledOnly) {
              roadsReport = DatasetReport(
                FetchState.ok,
                // 来源写清实际图源：只用内置/网络为空兜底=「内置」，
                // 真合并=「网络+内置合并」（对话框直接展示）。
                source: (roadSource == RoadSource.bundledOnly ||
                        netBefore.isEmpty)
                    ? '内置'
                    : _srcTag(roadsReport.source, '+内置'),
                count: roadsOut.length,
              );
            }
          }
          if (needBld && bundled.buildingsLoaded) {
            final rings = bundled.buildingsIn(bbox[1], bbox[0], bbox[3], bbox[2]);
            // 建筑合并管线（v3.45 去重 → v3.47 邻域抑制 → v3.49
            // 密集格抑制 → v3.50 碎片/穿路过滤）与图源开关统一收
            // 在 [mergeBundledBuildingsFor] 里，口径见其文档。
            // **建筑名留空**：兜底数据没有建筑名，写占位文字会在
            // 图上出现满屏"内置兜底"（用户反馈"全是乱码"）。
            final netBefore = buildingsOut;
            buildingsOut = mergeBundledBuildingsFor(
              network: buildingsOut,
              bundledRings: rings,
              roads: roadsOut,
              source: buildingSource,
            );
            // mergeBundledBuildingsFor 未实际合并/替换时原样返回
            // 网络列表（同一对象）；换了数据才更新报告来源与计数。
            if (!identical(buildingsOut, netBefore) ||
                buildingSource == BuildingSource.bundledOnly) {
              bldReport = DatasetReport(
                FetchState.ok,
                source: (buildingSource == BuildingSource.bundledOnly ||
                        netBefore.isEmpty)
                    ? '内置'
                    : _srcTag(bldReport.source, '+内置'),
                count: buildingsOut.length,
              );
            }
          }
          if (needPlaces && bundled.placesLoaded) {
            final bp = bundled.placesIn(bbox[1], bbox[0], bbox[3], bbox[2]);
            if (bp.isNotEmpty) {
              final merged = <PlaceFeature>[...placesOut];
              final seen = <String>{
                for (final p in placesOut) '${p.name}|${p.lat.toStringAsFixed(4)}',
              };
              for (final p in bp) {
                if (seen.add('${p.name}|${p.lat.toStringAsFixed(4)}')) {
                  merged.add(PlaceFeature(
                    name: p.name,
                    lat: p.lat,
                    lon: p.lon,
                    level: _bundledPlaceLevel(p.kind),
                    isArea: false,
                  ));
                }
              }
              placesOut = merged;
              placesReport = DatasetReport(
                FetchState.ok,
                source: _srcTag(placesReport.source, '+内置'),
                count: placesOut.length,
              );
            }
          }
        } catch (_) {
          // 内置数据读不出来（资源缺失/解压失败）不应阻断导出。
        }
      }
    }

    return BasemapData(
      roads: roadsOut,
      buildings: buildingsOut,
      extras: extras.items,
      places: placesOut,
      report: BasemapFetchReport(
        roads: roadsReport,
        buildings: bldReport,
        places: placesReport,
        extras: extras.report,
      ),
    );
  }

  /// 按 [tdtKeywords] 枚举取 POI；单个关键词失败不影响其它关键词。
  ///
  /// **范围硬裁剪（关键修复）**：天地图 v2/search 的 `mapBound` **不是硬过滤**
  /// （实测信阳小范围搜「小区」8 条有 5 条落在几十公里外的息县/光山/罗山/潢川/商城），
  /// 高德 polygon 虽严格限范围但同走一遍裁剪更稳妥。故对**每个关键词的每条返回**
  /// 都按本次导出 [bbox]（含 [placeCropTolM] 容差）过滤，绝不把范围外的地名
  /// 塞进 DXF（用户复现的「矢量图外侧很远处密密麻麻的名字」根因）。
  static Future<List<PlaceFeature>> _poiByKeywords(List<double> bbox,
      Future<List<SearchResult>> Function(String kw) query) async {
    final extra = <PlaceFeature>[];
    for (final kw in tdtKeywords) {
      try {
        final res = await query(kw);
        for (final r in res) {
          if (!_inBboxTol(r.lat, r.lon, bbox, placeCropTolM)) continue;
          extra.add(PlaceFeature(
            name: r.name,
            lat: r.lat,
            lon: r.lon,
            level: PlaceLevel.residential,
          ));
        }
      } catch (_) {
        // 单个关键词失败不影响其它关键词
      }
    }
    return extra;
  }

  static Future<_LoadResult<T>> _load<T>({
    required String kind,
    required String query,
    required List<double> bbox,
    required BasemapCache cache,
    required bool refresh,
    required List<String> endpoints,
    required List<T> Function(String json) parse,
    required List<T> Function(List<T> items) crop,
  }) async {
    if (!refresh) {
      final cached = await cache.read(kind, bbox);
      if (cached != null) {
        try {
          final items = crop(parse(cached));
          return _LoadResult(
            DatasetReport(FetchState.cached,
                source: 'cache', count: items.length),
            items,
          );
        } catch (_) {}
      }
    }
    try {
      // **网络整体不可达时快速失败**（v3.29 导出提速）。
      //
      // 一次导出要取 4 个数据集，每个默认 `12s 超时 × 2 轮`。用户网络
      // 若完全连不上 Overpass（实测本机所有端点超时/521），四路并行也要
      // 等 24 秒以上 —— 这是"导出很慢"的最大单项。
      //
      // 这里在第一次真正发查询前花最多 2.5 秒探一次；不通就立刻失败，
      // 由上层用内置底图（信阳全域 176 万栋建筑 + 道路 + 地名）补全。
      //
      // ⚠️ 测试/离线场景可用 [OverpassClient.quickReachableEnabled] 关闭，
      // 避免单元测试真的发起网络请求（否则会被 2.5s 超时拖垮）。
      if (OverpassClient.quickReachableEnabled &&
          (OverpassClient.inHardFailCooldown ||
              !await OverpassClient.quickReachable(endpoints))) {
        return _LoadResult(
          DatasetReport(FetchState.failed,
              error: '网络不可达（已快速跳过，改用内置底图）'),
          const [],
        );
      }
      // 端点列表：用户自定义优先、内置兜底（[BasemapFetcher.fetchFor] 已由
      // [OverpassEndpoints.resolve] 解析好）；空答案闸门/重试/竞速语义均不变。
      final got =
          await OverpassClient.fetchRawDetailed(query, endpoints: endpoints);
      final raw = got.body;
      final items = crop(parse(raw));
      // **空结果不落缓存**（第二十批关键修复）：
      // 镜像偶发返回 200 但 `elements` 为空（数据滞后/限流/区域未覆盖），若把空结果
      // 写进"近乎永久"的项目级缓存，后续导出会一直复用这份空底图——这正是
      // "建筑/道路怎么都导不出来"的隐形元凶。空结果不写盘，下次导出自动重抓。
      if (items.isNotEmpty) {
        await cache.write(kind, bbox, raw);
      }
      return _LoadResult(
        DatasetReport(
          FetchState.ok,
          source: 'overpass',
          count: items.length,
          // 所有端点都返回空集（非"范围无数据"）→ 标记，UI 提示疑似镜像故障
          emptyAnswer: got.emptyFallback && items.isEmpty,
        ),
        items,
      );
    } catch (e) {
      // 乐观降级：联网失败时用更旧的缓存（离线可出图）。
      final cached =
          await cache.read(kind, bbox, maxAgeDays: 3650);
      if (cached != null) {
        try {
          final items = crop(parse(cached));
          return _LoadResult(
            DatasetReport(FetchState.cached,
                source: 'cache(offline)', error: '$e', count: items.length),
            items,
          );
        } catch (_) {}
      }
      return _LoadResult(
        DatasetReport(FetchState.failed,
            source: 'overpass', error: '$e', count: 0),
        <T>[],
      );
    }
  }

  static 
bool _inBbox(double lat, double lon, List<double> bbox) =>
      lat >= bbox[0] && lat <= bbox[2] && lon >= bbox[1] && lon <= bbox[3];

  /// 地名裁剪容差（米）。
  ///
  /// 裁剪比较发生在**纠偏之后**——`TiandituClient` / `AmapClient` 出口已把 POI 从
  /// GCJ-02 纠偏为 **WGS-84** 才装入 `SearchResult.lat/lon`，故 `_inBboxTol` 拿到的是
  /// WGS-84 与 WGS-84 bbox 的**同系比较**（纠偏器残差为米级）。本容差仅作
  /// **边界/量化余量**（避免恰在 bbox 线上、浮点量化后的正常 POI 被误杀）。
  /// 用户复现的「几十公里外」地名与线路相距 3~4 个数量级，必被剔除
  /// （如信阳 bbox 外的息县/光山/罗山/潢川/商城，直线 20~80km）。
  static const double placeCropTolM = 100.0;

  /// 带容差的范围判定（WGS84）。
  ///
  /// 经度方向按中心纬度做 cos 修正（与 [boundsOf] 同口径），保证 [tolM] 容差
  /// 在地理意义上各方向近似等距。
  static bool _inBboxTol(
      double lat, double lon, List<double> bbox, double tolM) {
    final midLat = (bbox[0] + bbox[2]) / 2;
    final cosLat = math.cos(midLat * math.pi / 180).abs().clamp(0.05, 1.0);
    final dLat = tolM / 110540.0;
    final dLon = tolM / (111320.0 * cosLat);
    return lat >= bbox[0] - dLat &&
        lat <= bbox[2] + dLat &&
        lon >= bbox[1] - dLon &&
        lon <= bbox[3] + dLon;
  }

  /// 按 [bbox]（含 [placeCropTolM] 容差）裁剪地名列表（**纯函数**，供各来源统一调用）。
  ///
  /// 用于「使用层兜底」：无论地名来自 OSM 缓存 / 网络 / 天地图 / 高德兜底，
  /// 出口再裁一次，确保即使命中污染期写入的旧缓存，范围外的地名也不进 DXF。
  static List<PlaceFeature> cropPlaces(
          List<PlaceFeature> places, List<double> bbox) =>
      places
          .where((p) => _inBboxTol(p.lat, p.lon, bbox, placeCropTolM))
          .toList();

  /// 按**沿线路缓冲**（米）裁剪地名（纯函数，出口兜底用）。
  static List<PlaceFeature> cropPlacesToRoute(
          List<PlaceFeature> places, List<MapLabel> labels, double rangeM) =>
      places
          .where((p) => distToRouteM(labels, p.lat, p.lon) <= rangeM)
          .toList();

  /// 合并 OSM 与天地图地名，按「名称相同 + 50m 内」去重（OSM 优先）。
  static List<PlaceFeature> _mergePlaces(
      List<PlaceFeature> osm, List<PlaceFeature> extra) {
    final out = List<PlaceFeature>.from(osm);
    for (final p in extra) {
      var dup = false;
      for (final q in out) {
        if (q.name == p.name &&
            GeoUtil.haversine(p.lat, p.lon, q.lat, q.lon) < 50) {
          dup = true;
          break;
        }
      }
      if (!dup) out.add(p);
    }
    return out;
  }
}

/// 已收路网的线段网格（v3.49）：按全部线段登记，供全段重叠率查询。
///
/// 格边长 0.002°（纬向约 221m、32°N 经向约 188m）；线段登记时按
/// bbox 外扩 [tolM] 覆盖的格逐格登记，查询时只看采样点所在格即可
/// 保证 tolM 内的线段都在桶里。超长线段先切成约 200m 的子段再登记，
/// 避免一条长段铺满上万格。
class _RoadSegGrid {
  _RoadSegGrid({required this.cosLat, this.tolM = 12.0, this.tolFarM = 20.0});

  final double cosLat;

  /// 近档容差（米）：采样点落在此距离内记为强重叠。
  final double tolM;

  /// 远档容差（米，v3.52）：双源同一条路中心线可偏 9~16m 沿路
  /// 游走（6666666.dxf 信茶大道东段实测），近档 12m 只能罩住
  /// 一半长度、重叠率够不到 70%。远档配合"远档 ≥85% 且近档
  /// ≥40%"的第二判据专抓这种游走偏移；恒定 18m 外的真平行
  /// 辅路近档重叠率为 0，不会被第二判据误杀。
  final double tolFarM;

  static const double _cellDeg = 0.002;
  static const double _mPerDegLat = 110540.0;
  double get _mPerDegLon => 111320.0 * cosLat;

  // 线段记录：[lat1, lon1, lat2, lon2]
  final Map<String, List<List<double>>> _grid = {};

  String _gk(int i, int j) => '$i|$j';

  double _distM(double la1, double lo1, double la2, double lo2) {
    final dy = (la2 - la1) * _mPerDegLat;
    final dx = (lo2 - lo1) * _mPerDegLon;
    return math.sqrt(dx * dx + dy * dy);
  }

  void register(RoadPoly r) {
    for (var k = 1; k < r.pts.length; k++) {
      _registerSeg(r.pts[k - 1], r.pts[k]);
    }
  }

  void _registerSeg(List<double> a, List<double> b) {
    final lenM = _distM(a[0], a[1], b[0], b[1]);
    if (lenM > 400) {
      final n = (lenM / 200).ceil();
      for (var s = 0; s < n; s++) {
        final t0 = s / n, t1 = (s + 1) / n;
        _registerSeg(
          [a[0] + (b[0] - a[0]) * t0, a[1] + (b[1] - a[1]) * t0],
          [a[0] + (b[0] - a[0]) * t1, a[1] + (b[1] - a[1]) * t1],
        );
      }
      return;
    }
    // 登记外扩取两档较大者：查询只看采样点所在格，远档 20m 内的
    // 线段必须先登记进该格才查得到（近档 12m 自然也被覆盖）。
    final expandM = math.max(tolM, tolFarM);
    final dLat = expandM / _mPerDegLat;
    final dLon = expandM / _mPerDegLon;
    final la0 = math.min(a[0], b[0]) - dLat;
    final la1 = math.max(a[0], b[0]) + dLat;
    final lo0 = math.min(a[1], b[1]) - dLon;
    final lo1 = math.max(a[1], b[1]) + dLon;
    final i0 = (la0 / _cellDeg).floor(), i1 = (la1 / _cellDeg).floor();
    final j0 = (lo0 / _cellDeg).floor(), j1 = (lo1 / _cellDeg).floor();
    final seg = [a[0], a[1], b[0], b[1]];
    for (var i = i0; i <= i1; i++) {
      for (var j = j0; j <= j1; j++) {
        (_grid[_gk(i, j)] ??= <List<double>>[]).add(seg);
      }
    }
  }

  /// 候选路被已收路网覆盖的长度比例（0~1，长度加权，近档口径）。
  double overlapFraction(RoadPoly r) => overlapFractions(r)[0];

  /// 两档覆盖比例 `[近档, 远档]`（v3.52）：采样点按其到最近
  /// 同向已收线段的距离分桶——≤[tolM] 记近档（同时计入远档），
  /// ≤[tolFarM] 记远档。近档口径与 v3.49 的 [overlapFraction]
  /// 完全一致（12m + |cos| ≥ 0.85），远档只把距离放宽到 20m。
  ///
  /// **短段加密采样（v3.53）**：98989/7777.dxf 实测路口短段
  /// （中央分隔带穿越段，长约 11m）被双源各画一遍、错位
  /// 2.3 图纸单位（≈7m）——15m 步长下短段只有 2 个采样点，
  /// 采样点恰落在偏移峰值处时近档重叠率为 0，整段漏判。
  /// 候选路总长 <30m 时改每 5m 采样（长路保持 15m），
  /// 两级容差分桶口径不变。[stepOverrideM] 非空时强制步长
  /// （供测试复现旧口径）。
  List<double> overlapFractions(RoadPoly r, {double? stepOverrideM}) {
    var totalLen = 0.0;
    for (var k = 1; k < r.pts.length; k++) {
      totalLen += _distM(r.pts[k - 1][0], r.pts[k - 1][1], r.pts[k][0],
          r.pts[k][1]);
    }
    final stepM = stepOverrideM ?? (totalLen < 30 ? 5.0 : 15.0);
    var total = 0.0;
    var near = 0.0;
    var far = 0.0;
    for (var k = 1; k < r.pts.length; k++) {
      final a = r.pts[k - 1], b = r.pts[k];
      final segLen = _distM(a[0], a[1], b[0], b[1]);
      if (segLen < 0.5) continue;
      // 候选段方向（米制单位向量）
      final cdx = (b[1] - a[1]) * _mPerDegLon;
      final cdy = (b[0] - a[0]) * _mPerDegLat;
      final cl = math.sqrt(cdx * cdx + cdy * cdy);
      if (cl < 1e-9) continue;
      final ux = cdx / cl, uy = cdy / cl;
      final n = math.max(2, (segLen / stepM).ceil());
      final w = segLen / n;
      for (var s = 0; s < n; s++) {
        final t = (s + 0.5) / n;
        final la = a[0] + (b[0] - a[0]) * t;
        final lo = a[1] + (b[1] - a[1]) * t;
        total += w;
        final tier = _nearTier(la, lo, ux, uy);
        if (tier == 2) {
          near += w;
          far += w;
        } else if (tier == 1) {
          far += w;
        }
      }
    }
    if (total <= 0) return const [0, 0];
    return [near / total, far / total];
  }

  /// 采样点命中档位：2 = 近档（≤[tolM]），1 = 远档（≤[tolFarM]），
  /// 0 = 未命中。方向判据 |cos| ≥ 0.85 两档相同；取全部同向
  /// 线段里距离最小者定档（不能见远档就停，近处可能还有更近的）。
  int _nearTier(double lat, double lon, double ux, double uy) {
    final bucket =
        _grid[_gk((lat / _cellDeg).floor(), (lon / _cellDeg).floor())];
    if (bucket == null) return 0;
    // 采样点转米制（相对原点任意，差值才有意义）
    final px = lon * _mPerDegLon;
    final py = lat * _mPerDegLat;
    var best = double.infinity;
    for (final sg in bucket) {
      final ax = sg[1] * _mPerDegLon, ay = sg[0] * _mPerDegLat;
      final bx = sg[3] * _mPerDegLon, by = sg[2] * _mPerDegLat;
      final dx = bx - ax, dy = by - ay;
      final l2 = dx * dx + dy * dy;
      double d;
      double ex = 0, ey = 0;
      if (l2 < 1e-12) {
        d = math.sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay));
      } else {
        var t = ((px - ax) * dx + (py - ay) * dy) / l2;
        if (t < 0) t = 0;
        if (t > 1) t = 1;
        final qx = ax + dx * t, qy = ay + dy * t;
        d = math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy));
        final l = math.sqrt(l2);
        ex = dx / l;
        ey = dy / l;
      }
      if (d > tolFarM || d >= best) continue;
      if (l2 >= 1e-12) {
        final cos = (ux * ex + uy * ey).abs();
        if (cos < 0.85) continue;
      }
      // 退化点段（l2≈0）：距离命中即算，与 v3.49 口径一致
      best = d;
    }
    if (best <= tolM) return 2;
    if (best <= tolFarM) return 1;
    return 0;
  }
}
