import 'dart:io';
import 'dart:math' as math;


import '../geo/geo_util.dart';
import '../models/label_type.dart';
import '../models/map_label.dart';
import '../services/store.dart';
import '../symbols/dxf_block_parser.dart';
import 'basemap.dart';
import 'dxf_layers.dart';
import 'dxf_validate.dart';
import 'dxf_version.dart';
import 'frame_template.dart';
import 'gbk_util.dart';
import 'local_basemap.dart';
import 'topo.dart';

/// DXF 导出结果：文件 + 非致命警告 + 底图抓取三态报告。
class DxfExportResult {
  final File file;
  final List<String> warnings;
  final BasemapFetchReport? report;
  DxfExportResult(this.file, this.warnings, [this.report]);
}

/// 可累加的包围盒（底图渲染时同步扩展图框范围）。
class _Ext {
  double minX;
  double minY;
  double maxX;
  double maxY;
  _Ext(this.minX, this.minY, this.maxX, this.maxY);
  void add(double x, double y) {
    if (x < minX) minX = x;
    if (x > maxX) maxX = x;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
  }
}

/// 一条道路的"路面胶囊带"：中心折线 + 半宽（图纸单位）。
///
/// 路口修剪用它来回答"这条边线的这个点是不是落在别的路面上"。
class _RoadBand {
  final int idx;
  final List<List<double>> pts;
  final double halfW;
  const _RoadBand(this.idx, this.pts, this.halfW);
}

/// 路面胶囊带的方格索引。
///
/// 为什么需要：一帧图幅模式有几千条路、十万级线段，边线采样点逐点与**全部**
/// 路面求距是 O(点数 × 线段数)，实测慢到几百毫秒。按格子登记后每个采样点只
/// 看邻近一格里的几条线段。
class _BandGrid {
  final double cell;
  final Map<int, List<List<int>>> _cells = <int, List<List<int>>>{};
  _BandGrid(this.cell);

  int _key(int gx, int gy) => gx * 73856093 ^ gy * 19349663;

  /// 把 [pts] 的每条线段按"外扩 [halfW] 的包围盒"登记到覆盖的格子里。
  void addBand(int bandIdx, List<List<double>> pts, double halfW) {
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1], b = pts[i];
      final minX = math.min(a[0], b[0]) - halfW;
      final maxX = math.max(a[0], b[0]) + halfW;
      final minY = math.min(a[1], b[1]) - halfW;
      final maxY = math.max(a[1], b[1]) + halfW;
      final gx0 = (minX / cell).floor(), gx1 = (maxX / cell).floor();
      final gy0 = (minY / cell).floor(), gy1 = (maxY / cell).floor();
      for (var gx = gx0; gx <= gx1; gx++) {
        for (var gy = gy0; gy <= gy1; gy++) {
          (_cells[_key(gx, gy)] ??= <List<int>>[]).add(<int>[bandIdx, i - 1]);
        }
      }
    }
  }

  /// 取 3×3 邻域的候选（建筑质心判定用：质心可能落在紧邻的格子里）。
  List<List<int>> near3(double x, double y) {
    final gx = (x / cell).floor(), gy = (y / cell).floor();
    final out = <List<int>>[];
    for (var dx = -1; dx <= 1; dx++) {
      for (var dy = -1; dy <= 1; dy++) {
        final hit = _cells[_key(gx + dx, gy + dy)];
        if (hit != null) out.addAll(hit);
      }
    }
    return out;
  }

  /// 取包围盒覆盖的所有格子的候选（按 [bandIdx, segIdx] 去重）。
  ///
  /// 路口修剪按"边线段 → 可能挡住它的路面段"查询，用包围盒比用中心格
  /// 安全：一条长边线段会跨很多格，只看一格会漏掉大半遮挡。
  List<List<int>> nearBox(
      double minX, double minY, double maxX, double maxY) {
    final gx0 = (minX / cell).floor(), gx1 = (maxX / cell).floor();
    final gy0 = (minY / cell).floor(), gy1 = (maxY / cell).floor();
    final out = <List<int>>[];
    final seen = <int>{};
    for (var gx = gx0; gx <= gx1; gx++) {
      for (var gy = gy0; gy <= gy1; gy++) {
        final hit = _cells[_key(gx, gy)];
        if (hit == null) continue;
        for (final c in hit) {
          final k = c[0] * 1048573 + c[1];
          if (seen.add(k)) out.add(c);
        }
      }
    }
    return out;
  }
}

/// 路口修剪上下文：全部路面胶囊带 + 它们的方格索引。
class _RoadTrim {
  final List<_RoadBand> bands;
  final _BandGrid grid;

  /// 全部路面里最大的半宽（图纸单位）。粗筛时把边线段包围盒外扩这么多，
  /// 保证不会漏掉"看起来离得远、其实半宽很大"的路面。
  final double maxHalf;

  /// v3.43：被判为「中心线重复」而丢弃的道路下标（原始 bm.roads 下标）。
  /// 绘制循环据此跳过，避免同一条路画两遍。
  final Set<int> dropped;

  const _RoadTrim(this.bands, this.grid, this.maxHalf,
      {this.dropped = const <int>{}});
}

/// 建筑遮挡索引（v3.51）：全部建筑环（图纸坐标，推离后）+ 包围盒方格。
///
/// 道路边线画之前先按建筑裁剪：边线进入建筑内部（或沿立面重合）
/// 的部分丢掉，建筑是实心物、边线不该从它身上穿过去。
/// 4444.dxf 实测 19 栋建筑被边线真正穿入内部——建筑夹在两条
/// 内部路之间、边线沿立面走，整栋平移式的推离救不了，只能裁边线。
class _BuildingClip {
  final List<List<List<double>>> rings;
  final Map<int, List<int>> _cells = <int, List<int>>{};
  static const double _cell = 10.0;

  _BuildingClip(this.rings) {
    for (var i = 0; i < rings.length; i++) {
      final ring = rings[i];
      if (ring.length < 3) continue;
      var minX = double.infinity, minY = double.infinity;
      var maxX = -double.infinity, maxY = -double.infinity;
      for (final p in ring) {
        if (p[0] < minX) minX = p[0];
        if (p[0] > maxX) maxX = p[0];
        if (p[1] < minY) minY = p[1];
        if (p[1] > maxY) maxY = p[1];
      }
      final gx0 = (minX / _cell).floor(), gx1 = (maxX / _cell).floor();
      final gy0 = (minY / _cell).floor(), gy1 = (maxY / _cell).floor();
      for (var gx = gx0; gx <= gx1; gx++) {
        for (var gy = gy0; gy <= gy1; gy++) {
          (_cells[gx * 73856093 ^ gy * 19349663] ??= <int>[]).add(i);
        }
      }
    }
  }

  /// 与线段包围盒相交的候选建筑环下标（去重）。
  List<int> nearBox(double minX, double minY, double maxX, double maxY) {
    final gx0 = (minX / _cell).floor(), gx1 = (maxX / _cell).floor();
    final gy0 = (minY / _cell).floor(), gy1 = (maxY / _cell).floor();
    final out = <int>[];
    final seen = <int>{};
    for (var gx = gx0; gx <= gx1; gx++) {
      for (var gy = gy0; gy <= gy1; gy++) {
        final hit = _cells[gx * 73856093 ^ gy * 19349663];
        if (hit == null) continue;
        for (final i in hit) {
          if (seen.add(i)) out.add(i);
        }
      }
    }
    return out;
  }
}


/// DXF 句柄分配器（仅 R2000 使用）。句柄为十六进制字符串、全局唯一、递增。
/// 起始值 `0x30`（48）；模块空间块固定占 `1F`（31，小于起始值，不冲突）。
class _H {
  int _v;
  _H([int start = 0x30]) : _v = start;
  String next() {
    final r = _v;
    _v++;
    return r.toRadixString(16).toUpperCase();
  }

  /// 下一个（尚未使用的）句柄值；用于 `$HANDSEED`（必须大于所有已用句柄）。
  int get nextValue => _v;
}

/// 实体写出上下文：把「输出缓冲 + 版本 + 句柄分配器」绑在一起，
/// 使 R12（无句柄/无子类标记）与 R2000（句柄 + `100 AcDb*` 子类标记）**共用同一套
/// 绘制函数**，仅在 [ent] 处按版本分叉，避免两套渲染逻辑漂移。
///
/// **句柄分配器在所有缓冲间共享**（主实体段与底图文字缓冲用同一个 [_H]），
/// 否则会出现重复句柄（非法文件）。
class _Ctx {
  final StringBuffer sb;
  final DxfVersion v;
  final _H h;
  _Ctx(this.sb, this.v, this.h);

  bool get r2000 => v == DxfVersion.r2000;

  /// 实体起始：写类型名 + 图层；R2000 追加句柄 `5`、属主 `330`、子类标记 `100`。
  void ent(String type, String layer, String sub) {
    sb.write('0\n$type\n');
    if (r2000) {
      sb.write('5\n${h.next()}\n330\n1F\n100\nAcDbEntity\n8\n$layer\n100\n$sub\n');
    } else {
      sb.write('8\n$layer\n');
    }
  }
}

/// DXF 导出（默认 **R12/AC1009**，可选 **R2000/AC1015**——两者均**结构合法**，
/// 以真实解析器 ezdxf 严格打开为准）。
/// 坐标采用本地平面投影（以第一个点为原点，米为单位，等距圆柱近似，小范围足够）。
///
/// - **版本分支**收敛到 3 处：①图层表（R2000 写 `370`/`420`，R12 只写 `62`/`6`）；
///   ②多段线（R2000=`LWPOLYLINE`，R12=经典 `POLYLINE/VERTEX/SEQEND`）；
///   ③建筑填充（R2000=`HATCH`，R12=`SOLID` 三角近似）。**其余绘制逻辑完全共用**。
/// - **R2000 合法结构**：完整 HEADER（`$ACADVER/$HANDSEED/$EXTMIN/$EXTMAX/...`）+
///   CLASSES 段 + TABLES/BLOCKS 记录句柄 + 每个实体句柄(5) + `100 AcDb*` 子类标记 +
///   OBJECTS 段。**导出前后由 [DxfStructureValidator] 强校验**，校验不过即抛错，
///   绝不产出「打不开」的文件。
/// - **底图线宽/字号**一律按 `纸面毫米 ÷ 1000 × 出图比例` 换算为图纸米数，
///   不再 1:1 使用真实路宽（否则"路太粗/建筑塌陷"原样复发）。
/// - 业务层（杆路/管廊/桩号/距离/标签/配线图/图框）**行为保持不变**。
/// 道路绘制方式（v3.30）。
///
/// 用户口径："导出的道路有的是双线，我只要单线"。
enum RoadStyle {
  /// **空心路幅**：左右两条平行边线，中间不填充（默认）。
  ///
  /// 这是地形图/工程图里道路的标准画法 —— 用户口径："道路是空心的"。
  /// 两条线各向外偏移半个路宽，中间留空，能直接看出路有多宽。
  hollow('空心'),

  /// **实心带**：一条中心线 + polyline 全局宽度。
  ///
  /// CAD 里显示为实心路面。适合只表达"这里有条路"、不关心路幅细节时。
  solid('实心'),

  /// 单条零宽细线（纯线条符号，无路幅概念）。
  hairline('细线');

  const RoadStyle(this.label);
  final String label;
}

/// 底图覆盖口径（v3.34）。
///
/// [corridor] 沿杆路两侧 N 米 —— 只适合"只想看线路走廊"的临时图；
/// [frame]    **按图幅覆盖范围** —— 图框内整幅图都有底图（商业出图口径）。
enum BasemapCoverage { corridor, frame }

/// 注记避让器：用"已占用矩形"做碰撞检测 + 同名去重 + 同名限次。
///
/// 商业出图里，注记不许压建筑、不许互相压字。v3.39 把实现从
/// "List 线性扫描 + List.contains 查重"改成**均匀网格哈希**：
///
/// 图幅口径（[BasemapCoverage.frame]）下注记量能到几千条（内置路网
/// 20 万条、村道密集区一幅图几百到上千个路名），旧的 O(n²) 全表扫描
/// 在导出时是肉眼可见的卡顿。网格化后每条注记只检查邻近 3×3 格，
/// 平均 O(1)；同名去重用 Set，也是 O(1)。
///
/// 网格边长按**字符高度**自适应：注记包围盒通常 1~6 个字宽，
/// 取 4 倍最大高度做格子，保证一条注记最多跨 2×2 格。
class _LabelPlacer {
  _LabelPlacer({double cellSize = 8}) : _cell = cellSize <= 0 ? 8 : cellSize;

  /// 网格边长（米）。构造后不再变化，避免已有记录跨格失效。
  final double _cell;

  /// 格子键 → 该格内的矩形（[x0,y0,x1,y1]）。
  final Map<int, List<List<double>>> _grid = <int, List<List<double>>>{};

  /// 已占用的注记名 → 已出现次数。
  ///
  /// **不是"只允许一次"**（v3.40 修正）：一条国道横穿整幅图，只标一处
  /// 读者反而找不到；但也不能像旧版那样每隔 200 米标一次——实测
  /// 内置路网里「320省道」一条就在信阳全境产生 514 处注记、
  /// 「312国道」482 处，图面密到看不清，这是用户说的"乱七八糟"。
  ///
  /// 现在按 [maxPerName] 限次（默认 3：首段、中段、末段各一），
  /// 与商业地形图一致。
  final Map<String, int> _names = <String, int>{};

  /// 同一路名在**一幅图**内最多出现几次。
  ///
  /// 3 的依据：A3 图幅 1:3000 时一幅图约 1.3km 见方，一条主干道通常
  /// 贯穿全幅，两端 + 中段各标一次足够辨识；再密就是噪音。
  static const int maxPerName = 3;

  /// 已占用矩形总数（诊断用）。
  int get placedCount {
    var n = 0;
    for (final v in _grid.values) {
      n += v.length;
    }
    return n;
  }

  int _key(int gx, int gy) => gx * 73856093 ^ gy * 19349663;

  int _gx(double x) => (x / _cell).floor();
  int _gy(double y) => (y / _cell).floor();

  /// 尝试占位。成功返回 true；与已有注记重叠则返回 false（调用方跳过该注记）。
  ///
  /// `cx/cy` 是注记中心，`w/h` 是未旋转的文字包围盒宽高，
  /// [angleDeg] 参与包围盒放大（旋转后外接矩形）。
  bool tryAdd(double cx, double cy, double w, double h,
      {double angleDeg = 0, String name = ''}) {
    final rad = angleDeg * math.pi / 180;
    final ca = math.cos(rad).abs(), sa = math.sin(rad).abs();
    final bw = w * ca + h * sa;
    final bh = w * sa + h * ca;
    final r = <double>[
      cx - bw / 2,
      cy - bh / 2,
      cx + bw / 2,
      cy + bh / 2,
    ];
    if (name.isNotEmpty) {
      final used = _names[name] ?? 0;
      if (used >= maxPerName) return false;
    }

    final gx0 = _gx(r[0]), gx1 = _gx(r[2]);
    final gy0 = _gy(r[1]), gy1 = _gy(r[3]);
    for (var gy = gy0; gy <= gy1; gy++) {
      for (var gx = gx0; gx <= gx1; gx++) {
        final bucket = _grid[_key(gx, gy)];
        if (bucket == null) continue;
        for (final p in bucket) {
          final overlap =
              !(r[2] < p[0] || r[0] > p[2] || r[3] < p[1] || r[1] > p[3]);
          if (overlap) return false;
        }
      }
    }

    // 登记到**它覆盖的每一个格**。只登记中心格会让跨格的长注记
    // （长路名、斜排路名）在远端漏检，变成叠字。
    for (var gy = gy0; gy <= gy1; gy++) {
      for (var gx = gx0; gx <= gx1; gx++) {
        (_grid[_key(gx, gy)] ??= <List<double>>[]).add(r);
      }
    }
    // 占位成功才记名次（回滚不需要：上面任何一步 return false 都没写过 _names）
    if (name.isNotEmpty) _names[name] = (_names[name] ?? 0) + 1;
    return true;
  }
}

class DxfExporter {
  DxfExporter._();

  static String _fmt(double v) => v.toStringAsFixed(3);

  /// CLASSES 段（R2000）：仅声明 HATCH（实体填充）类，供读取器识别。
  static const String _classesSection =
      '0\nSECTION\n2\nCLASSES\n'
      '0\nCLASS\n1\nHATCH\n2\nAcDbHatch\n3\nObjectDBX Classes\n'
      '90\n0\n280\n0\n281\n0\n'
      '0\nENDSEC\n';

  static Future<DxfExportResult> export({
    required String name,
    required List<MapLabel> labels,
    bool includeLabelSymbols = true,
    double corridorWidth = 0, // 0=单线，>0=管廊双线宽度（米）
    bool includeSurroundings = false,
    bool showStakes = true, // 杆路里程桩号（K0+000）
    bool showLegend = true, // 图例栏自动生成
    bool completionRed = false, // 竣工图红色描边
    bool straightenedWiring = false, // 附加拉直沿线配线图（长杆路）
    // —— 本次新增（均带默认值，旧调用点无需修改）——
    DxfVersion version = DxfVersion.r12, // 默认 R12（已用 ezdxf 严格打开验证）
    double rangeM = 50, // 底图范围（米）：默认沿线 50（UI 传值优先）

    /// 底图覆盖口径：默认 `frame`（图幅口径）由 UI 显式传入；
    /// 程序内默认保持 `corridor`，以兼容既有调用点与单元测试。
    BasemapCoverage coverage = BasemapCoverage.corridor,
    bool layerRoads = true,
    bool layerBuildingOutline = true,
    bool buildingFill = false, // 建筑填充（默认关；true 时 R2000=HATCH / R12=SOLID）
    bool showMinorRoadNames = false, // service/other 也标路名（默认只标主干道以上）
    bool layerPlaces = true,
    bool placesTdtFallback = true, // 地名兜底（高德优先，回落天地图）
    String tdtKey = '',
    String amapKey = '', // 高德 Web 服务 key（有则优先用于地名兜底）
    String overpassEndpoints = '', // 自定义 Overpass 端点（优先于内置；空=用内置）
    bool convertGcj = true, // 高德/天地图检索 POI 为 GCJ-02，默认纠偏为 WGS84
    bool refreshBasemap = false, // 刷新底图（忽略缓存重新抓取）

    /// 建筑轮廓图源（v3.50）：自动合并（默认）/ 只用网络 / 只用内置。
    /// 注入底图（[basemap]/[localBasemap]）时不生效——注入即已定源。
    BuildingSource buildingSource = BuildingSource.auto,

    /// 道路图源（v3.53）：自动合并（默认）/ 只用网络 / 只用内置。
    /// 注入底图（[basemap]/[localBasemap]）时不生效——注入即已定源。
    RoadSource roadSource = RoadSource.auto,
    BasemapData? basemap, // 已取好的底图（测试注入 / 复用）
    BasemapData? localBasemap, // 导入的本地开源矢量底图（离线优先）
    int localBasemapFeatureCap =
        GeoJsonImporter.defaultFeatureCap, // 本地底图要素数上限（防御性兜底）
    String segPrefix = '', // 段标前缀（如 埋／架）：空串=仅数字；透传自 AppState.segPrefix
    // —— 出图口径（用户指定）——
    /// 固定出图比例（1:3000 即传 3000）；null = 按范围自动估算（旧行为）。
    ///
    /// 现场口径：勘察图统一 1:3000，所有字高/符号/线宽都按这个比例换算成
    /// 图纸米数。自动估算会随线路长度变化（同一段路画两次比例不同），
    /// 交付时对不上，所以默认改为**固定**。
    int? fixedScale,
    /// 杆路多段线的全局宽度（纸面毫米）。用户指定 0.5mm。
    double rodLineWidthMm = 0.5,
    /// 是否在符号上方写「名称」。
    ///
    /// 关掉后只留图块本体（图例块内已含代号字，如 gl004 里的「木」），
    /// 不再额外压一行名称 —— 用户口径："块中间没有连线，没有原字"。
    bool showLabelNames = true,

    /// 图框模板（用户 DXF）。为 null 时用旧的矩形框。
    ///
    /// 由调用方通过 `FrameLibrary.load()` 取到并传入；单元测试可直接构造。
    FrameTemplate? frame,

    /// 图层颜色覆盖：key = 图层名，value = 0xRRGGBB（0 或缺省 = 用默认色）。
    ///
    /// 用户口径："标签的颜色实现可选，现在只有黑色，我希望有好几种颜色可选"。
    /// 常用键：`BiaoQian`（符号）、`JuLi`（距离数字）、`GanLu`（杆路线）、
    /// `ZhuangHao`（桩号）、`DiMing`（地名）等，与 `DxfLayers.all` 的图层名一致。
    Map<String, int> colorOverrides = const {},

    /// 距离标注字高（纸面毫米）。默认 2.5 —— 用户可自行修改。
    double distFontMm = 2.5,

    /// 符号（图块）缩放倍率。默认 1.0 —— 用户可放大缩小符号。
    ///
    /// **只影响图块本身**；杆路断开的间隙会跟着符号尺寸自动调整，
    /// 所以无论缩放到多少，线与符号始终相接（不脱开、不留大缝）。
    double symbolScale = 1.0,

    /// 是否画**指北针**（圆 + 正三角形）。默认 true。
    ///
    /// 用户口径："导出的时候方框和中间是正三角形的符号不要" ——
    /// 那个"方框套三角"就是旧的指北针符号，属于装饰件，不需要时可关。
    bool showNorthArrow = true,

    /// 是否画**图签栏**（左下那个 5 行统计框）。默认 true。
    bool showTitleBlock = true,

    /// 对**注入的底图**（[basemap] 参数）是否也按沿线路缓冲裁剪。
    ///
    /// 默认 false：注入即代表调用方已决定范围（测试、预览都靠这个语义）。
    /// 从 UI 导出时传 true，让"底图范围"档位真实生效。
    /// 本地底图（[localBasemap]）与联网抓取始终按范围裁剪，不受此开关影响。
    bool clipInjectedBasemap = false,

    /// 道路绘制方式（v3.30）。
    ///
    /// 用户口径："道路是空心的"。
    ///  · [RoadStyle.hollow]   左右两条平行边线、中间空（默认，空心路幅）
    ///  · [RoadStyle.solid]    一条中心线 + 全局宽度（实心带）
    ///  · [RoadStyle.hairline] 单条零宽细线
    RoadStyle roadStyle = RoadStyle.hollow,

    /// 道路**线宽倍数**（v3.30，空心模式下即两条边线的间距系数）。
    ///
    /// 1.0 = 沿用各等级默认线宽；2.0 = 整体加宽一倍。
    /// 用户："导出的道路太窄" —— 这个旋钮直接给到 UI。
    double roadWidthScale = 1.0,

    /// **道路总宽度（纸面毫米）**。给了就用它，不再按等级推算。
    ///
    /// 用户口径："路的宽度可以自定义，道路的线宽永远是 0.000"。
    /// 空心模式下两条边线各偏移本值的一半；线宽组码一律不写（=0.000）。
    double? roadWidthMm,
  }) async {
    final warnings = <String>[];
    final dir = await LabelStore.instance.exportDir();
    final f = File('${dir.path}/${sanitizeName(name)}.dxf');

    if (labels.isEmpty) throw Exception('杆路为空');

    final sb = StringBuffer();
    final h = _H();
    final c = _Ctx(sb, version, h);

    // 本次导出要用到的图例库块。
    //
    // ⚠️ 必须在写 BLOCKS 段**之前**算好：DXF 的段序是
    // HEADER→TABLES→BLOCKS→ENTITIES，而块定义只能写在 BLOCKS 里，
    // 所以不能"边写 INSERT 边登记"。这里从 labels 的类型直接推
    // （符号循环与图例栏都只由 labels 决定，口径一致）。
    final usedCatalogBlocks = <String>{
      for (final l in labels)
        if (l.type.isBlock &&
            l.typeId != 'track' &&
            l.typeId != 'none' &&
            l.typeId != 'text')
          l.typeId,
    };

    // DXF 头：声明 GBK 代码页（两版本一致），AutoCAD 中文版按此读取文字不乱码。
    // R2000 需完整 HEADER+`$HANDSEED`+范围变量；`$HANDSEED` 与图幅范围用占位符，
    // 待实体写完后回填（句柄分配器此刻才知道最终值）。
    if (version == DxfVersion.r2000) {
      sb.write('0\nSECTION\n2\nHEADER\n');
      sb.write('9\n\$ACADVER\n1\nAC1015\n');
      sb.write('9\n\$DWGCODEPAGE\n3\nANSI_936\n');
      sb.write('9\n\$INSBASE\n10\n0.000\n20\n0.000\n30\n0.000\n');
      sb.write('9\n\$LIMMIN\n10\n0.000\n20\n0.000\n');
      sb.write('9\n\$LIMMAX\n10\n420.000\n20\n297.000\n');
      sb.write('9\n\$EXTMIN\n10\n@@EXTMINX@@\n20\n@@EXTMINY@@\n30\n0.000\n');
      sb.write('9\n\$EXTMAX\n10\n@@EXTMAXX@@\n20\n@@EXTMAXY@@\n30\n0.000\n');
      sb.write('9\n\$HANDSEED\n5\n@@HANDSEED@@\n');
      sb.write('0\nENDSEC\n');
      sb.write(_classesSection);
    } else {
      sb.write('0\nSECTION\n2\nHEADER\n');
      sb.write('9\n\$DWGCODEPAGE\n3\nANSI_936\n');
      sb.write('9\n\$ACADVER\n1\nAC1009\n');
      sb.write('0\nENDSEC\n');
    }

    // 表（图层 + 文字样式）：R2000 写记录句柄与子类标记，R12 维持原样。
    _appendTables(c, version, completionRed,
        colorOverrides: colorOverrides);

    // 符号块定义：INSERT 引用，CAD 中可整体移动/复制/编辑（对齐图例）。
    _appendBlocksSection(c, version, usedCatalogBlocks);

    // 实体段
    sb.write('0\nSECTION\n2\nENTITIES\n');

    // 本地投影基准点（第一个点）
    final baseLon = labels.first.lon;
    final baseLat = labels.first.lat;
    // 经纬度 → **真实米** 的投影系数。
    final metersPerDegX = 111320.0 * math.cos(baseLat * math.pi / 180);
    const metersPerDegY = 110540.0;

    // 实体包围盒（**真实米**，本地坐标）：先算出范围，再据此定比例。
    var rawMinX = 0.0, rawMinY = 0.0, rawMaxX = 0.0, rawMaxY = 0.0;
    for (final l in labels) {
      final x = (l.lon - baseLon) * metersPerDegX;
      final y = (l.lat - baseLat) * metersPerDegY;
      if (x < rawMinX) rawMinX = x;
      if (x > rawMaxX) rawMaxX = x;
      if (y < rawMinY) rawMinY = y;
      if (y > rawMaxY) rawMaxY = y;
    }

    // 出图比例：用户可固定（现场统一 1:3000），否则按线路范围自动估算。
    final routeScale = fixedScale != null && fixedScale > 0
        ? fixedScale
        : _pickScale(rawMinX, rawMinY, rawMaxX, rawMaxY);

    // ---------------------------------------------------------------
    // **图纸单位换算（v3.13 关键修正）**
    //
    // 用户插件在 1:3000 下，图面 1 单位 = 实地 3 米
    // （3000 毫米 = 3 米），即 `1 单位 = 比例/1000 米`。
    //
    // 实测依据（66.dxf 里插件画的杆路）：
    //   · 中位档距 15.7 图面单位 → 实地约 47 米（15.7 × 3）
    //   · 我们原按 1 单位 = 1 米 → 同一段画成 47 单位，图面大 3 倍
    //
    // 所以：所有几何坐标都要 **除以 (比例/1000)**。
    // 注意：**距离数值（段距文字）不受影响** —— 那是真实米数，
    // 由 haversine 单独算，与图面单位无关。
    // ---------------------------------------------------------------
    final unitsPerMeter = routeScale / 1000.0; // 1:3000 → 3.0
    final scaleX = metersPerDegX / unitsPerMeter;
    final scaleY = metersPerDegY / unitsPerMeter;

    // 实体包围盒（图纸单位）
    var extMinX = 0.0, extMinY = 0.0, extMaxX = 0.0, extMaxY = 0.0;
    for (final l in labels) {
      final x = (l.lon - baseLon) * scaleX;
      final y = (l.lat - baseLat) * scaleY;
      if (x < extMinX) extMinX = x;
      if (x > extMaxX) extMaxX = x;
      if (y < extMinY) extMinY = y;
      if (y > extMaxY) extMaxY = y;
    }

    // **线路自身的范围**（图纸单位）：分幅只按它算，不含底图。
    // extMinX 等后续会被底图扩展，所以必须在这里另存一份。
    final routeMinX = extMinX, routeMinY = extMinY;
    final routeMaxX = extMaxX, routeMaxY = extMaxY;

    // 沿线总长度（图签用）
    var routeTotalLen = 0.0;
    // 桩号跨线组连续累计：续画链/分支链不再从 K0+000 重新归零，
    // 全线桩号沿链输出顺序一杆接一杆递增（与竣工里程口径一致）。
    var globalCum = 0.0;

    // 图幅比例已在上面（坐标换算前）算好：routeScale。
    // 字高按**纸面毫米**（v3.13 口径：1 纸面毫米 = 1 图纸单位）。
    // 用户插件实测：字高 2.5、线宽 0.5、块按 1:1 插入。
    final segFontM = _mmOf(distFontMm, routeScale);
    final subFontM = _mmOf(1.6, routeScale);
    final labelFontM = _mmOf(2.0, routeScale);
    final noteFontM = _mmOf(1.5, routeScale);

    // 周边矢量（底图）：**必须先于业务实体写出**。
    // DXF 中「后画者在上层」（见 _appendBasemap 内注释），故底图（含建筑填充 HATCH/SOLID）
    // 必须先画，业务层（杆路/配线/桩号/标签）后画，才能保证业务层最终置顶、
    // 不被底图填充盖住（设计 §P0-5 业务层置顶；A6 绘制顺序）。
    // 数据来源优先级：导入的本地开源矢量（离线）> 注入/缓存/网络抓取。
    // **图幅覆盖范围**（经纬度外包框，v3.34）
    //
    // 用户痛点：图框里一大片空白，建筑只有零星几栋、很多道路没有、村庄名也缺。
    // 根因是底图只抓取"线路两侧 50 米"的走廊，而图幅覆盖范围通常是
    // 1:3000 下 1260×891 米（A3）。现在按图幅覆盖去抓，整幅图都有底图。
    final coverageBbox = coverage == BasemapCoverage.frame
        ? _frameCoverageBbox(labels, frame, routeScale)
        : null;

    BasemapFetchReport? report;
    if (includeSurroundings) {
      var bm = const BasemapData(
        roads: [], buildings: [], places: [],
        report: BasemapFetchReport(
          roads: DatasetReport(FetchState.ok, source: ''),
          buildings: DatasetReport(FetchState.ok, source: ''),
          places: DatasetReport(FetchState.ok, source: ''),
          extras: DatasetReport(FetchState.ok, source: ''),
        ),
      );
      if (localBasemap != null) {
        // 本地底图也尊重「范围档位」：裁到线路外扩 bbox，做到「只导出范围内」。
        // **裁剪结果为空时必须就用空底图**（`bm = cropped`）——**绝不回退全量**。
        // 旧实现「裁剪为空则回退全量」是用户每次导出 ≈50MB 的根因：线路一旦落在
        // 底图数据空白处（如罗山/光山/新县农村），裁剪为空 → 回退 → 整个信阳
        // 4.4 万要素全写进 DXF。此处改为「空就是空 + 明确中文提示」，绝不兜底全量。
        final bbox = coverageBbox ?? BasemapFetcher.boundsOf(labels, rangeM);
        // **严格按范围裁剪**（v3.20 修：用户设 50m 却导出 ~105m 宽）。
        //
        // 原 `toleranceM: rangeM * 0.1` 是"向外放 10%"的容差，本意是避免
        // 路口被切碎。但它叠加在两处放大上：
        //   ① 建筑"任一点在框内即保留整栋" —— 大建筑可多探出几十米；
        //   ② 道路裁剪也用同一个容差外扩。
        // 结果 50m 的设置实际画出 ~105m，用户感觉"设置没什么用"。
        //
        // 改为 toleranceM: 0（严格按框）。路口被切的碎一点可以接受，
        // 但**范围必须说了算** —— 用户调档位要能看见效果。
        var cropped = GeoJsonImporter.cropTo(
          localBasemap,
          bbox,
          toleranceM: 0,
        );
        // **再按"沿线路缓冲"裁一次**（v3.20，用户："设 50 米但导出的太广"）。
        //
        // 第一刀是按**外包矩形**裁的。线路是折线、横跨几百米时，
        // 外包矩形会把两个远端之间的整片空地也框进来 —— 50 米的设置
        // 在矩形内处处成立，但图面上看就是"范围大得多"。
        //
        // 这里改成逐要素判定"到线路的最近距离 ≤ rangeM"：
        // 只有贴着杆路两侧 50m 内才保留，远端连线之间的空白不再进图。
        if (coverageBbox == null) {
          cropped = _cropByRouteBuffer(cropped, labels, rangeM);
        }
        // R3 防御性上限：进入渲染前兜底截断，防病态巨型文件（详见 capFeatures 文档）。
        // 图幅口径下要素量远大于走廊口径（整幅 A3 约 1260×891m），
        // 沿用 2 万上限会按"离线路远近"截断，远端建筑整片消失 —— 正是
        // 用户说的"建筑不全"。这里按口径给不同的防御上限。
        final cap = coverage == BasemapCoverage.frame
            ? math.max(localBasemapFeatureCap, 60000)
            : localBasemapFeatureCap;
        cropped = GeoJsonImporter.capFeatures(
          cropped,
          routePts: [
            for (final l in labels) [l.lat, l.lon]
          ],
          cap: cap,
          warnings: warnings,
        );
        final empty = cropped.roads.isEmpty &&
            cropped.buildings.isEmpty &&
            cropped.places.isEmpty;
        if (empty) {
          warnings.add(
              '本地底图：线路外扩 ${rangeM.round()} 米范围内无底图数据，本次未使用底图'
              '（可增大范围档位，或检查该区域底图数据覆盖）');
        }
        bm = cropped;
      } else if (basemap != null) {
        // 注入的底图（测试 / 预览 / 调用方自备数据）**默认原样使用**。
        //
        // 语义上"注入"就代表调用方已经决定好要什么范围了，我们不该再裁。
        // 需要按范围收紧时，调用方显式传 `clipInjectedBasemap: true`，
        // 或自己先裁好再传进来。
        bm = clipInjectedBasemap
            ? _cropByRouteBuffer(basemap, labels, rangeM)
            : basemap;
      } else {
        bm = await BasemapFetcher.fetchFor(
          labels,
          rangeM: rangeM,
          bboxOverride: coverageBbox,
          corridorMode: coverageBbox == null,
          tdtKey: tdtKey,
          amapKey: amapKey,
          overpassEndpoints: overpassEndpoints,
          useTdt: placesTdtFallback,
          convertGcj: convertGcj,
          refresh: refreshBasemap,
          buildingSource: buildingSource,
          roadSource: roadSource,
        );
        
        // 网络抓取走的是外包矩形；走廊口径再按沿线路缓冲收一次。
        // 图幅口径（coverageBbox != null）不再收窄 —— 否则又变回一条细走廊。
        if (coverageBbox == null) {
          bm = _cropByRouteBuffer(bm, labels, rangeM);
        }
      }
      report = bm.report;
      warnings.addAll(bm.report.toWarnings());
      // 本地底图的文字缓冲与主实体共用同一句柄分配器（见 _Ctx 文档）。
      final ext = _appendBasemap(
        c,
        bm,
        version,
        routeScale,
        baseLon: baseLon,
        baseLat: baseLat,
        scaleX: scaleX,
        scaleY: scaleY,
        layerRoads: layerRoads,
        layerBuildingOutline: layerBuildingOutline,
        buildingFill: buildingFill,
        showMinorRoadNames: showMinorRoadNames,
        layerPlaces: layerPlaces,
        roadStyle: roadStyle,
        roadWidthScale: roadWidthScale,
        roadWidthMm: roadWidthMm,
      );
      if (ext != null) {
        if (ext[0] < extMinX) extMinX = ext[0];
        if (ext[1] < extMinY) extMinY = ext[1];
        if (ext[2] > extMaxX) extMaxX = ext[2];
        if (ext[3] > extMaxY) extMaxY = ext[3];
      }
    }

    // 杆路输出（统一链口径）：箱体/文字插在两杆之间不再剪断杆路；
    // 管廊模式 = 整链一条闭合偏移多段线（转角自然对接，不再逐段封口出头）；
    // 同时累计里程输出桩号（ZhuangHao 层，K0+000 格式），段上标注盘留与光缆型号。
    for (final chain in buildLabelChains(labels)) {
      if (chain.length < 2) continue;
      final cart = [
        for (final l in chain)
          [(l.lon - baseLon) * scaleX, (l.lat - baseLat) * scaleY]
      ];
      if (corridorWidth > 0) _appendCorridor(c, cart, corridorWidth, version);

      // 杆路 = **多段线**（不是逐段 LINE），且**在每个符号处断开**。
      //
      // 用户口径："线是多段线，宽度 0.5 毫米；块中间没有连线"。
      // 断开的必要性：符号（图块）本身有尺寸（杆 3.1mm、井 4.1mm、拉线 10mm），
      // 若整条线从符号中心穿过，在 CAD 里放大看就是"一根棍子捅穿符号" ——
      // 现场叫"块中间有连线"。所以按符号**实际半宽**把该段两端各缩进，
      // 线只画到符号边缘为止。
      final lineWidthM = _mmOf(rodLineWidthMm, routeScale);
      // 断开半径 = 符号真实半宽 × 用户缩放倍率 × **0.88 收缩系数**。
      //
      // 用户反馈："线与图块的间隙也大"。原实现用符号包络的半宽（外接圆），
      // 而实际符号多为矩形，对角线方向留出太多空白。
      // 取 0.88 让线稍微**探进**符号边缘一点，视觉上"线与符号相接"，
      // 不再是一大截空白。倍率变化时间隙同步缩放 —— 无论标签放大到几倍，
      // 线始终贴着符号（用户的明确要求）。
      _appendRodPolyline(c, chain, cart, routeScale, lineWidthM, version,
          symbolScale: symbolScale);

      var chainCum = globalCum;
      for (var i = 1; i < chain.length; i++) {
        final a = chain[i - 1];
        final b = chain[i];

        final mx = (cart[i - 1][0] + cart[i][0]) / 2;
        final my = (cart[i - 1][1] + cart[i][1]) / 2;
        var angle = math.atan2(cart[i][1] - cart[i - 1][1],
                cart[i][0] - cart[i - 1][0]) *
            180 /
            math.pi;
        if (angle > 90 || angle < -90) angle += 180;
        final segmentDistance = GeoUtil.segLenManualFirst(a, b);
        routeTotalLen += segmentDistance;
        chainCum += segmentDistance;
        final segText = GeoUtil.segTextFor(b, _formatDistNoUnit(segmentDistance),
            prefix: segPrefix);
        // 宋体（STYLE 表里注册的是 SimSun）；字高 2.5 —— 用户指定。
        // 水平居中在线段中点，**垂直方向浮在线条上方**：
        // 汉字压在线上会和杆路线叠在一起，看着"怪"（用户原话）。
        _text(c, 'JuLi', mx, my, segFontM, segText,
            angle: angle, style: true, centered: true, liftAboveLine: true);
        // 盘留标注（段下方第一行）
        var extraY = my - 3.4;
        if (b.slackM > 0) {
          _text(c, 'JuLi', mx, extraY, subFontM, '盘留${_formatSlack(b.slackM)}m',
              angle: angle, style: true, centered: true);
          extraY -= 2.6;
        }
        // 本段光缆型号（再下一行）
        if (b.segCable.trim().isNotEmpty) {
          _text(c, 'JuLi', mx, extraY, subFontM, b.segCable.trim(),
              angle: angle, style: true, centered: true);
        }
        // 桩号：每杆位置标 K+里程（跨链连续；段距优先用人工确认值）
        if (showStakes) {
          if (i == 1) _appendStake(c, cart[0][0], cart[0][1], globalCum);
          _appendStake(c, cart[i][0], cart[i][1], chainCum);
        }
      }
      globalCum = chainCum;
    }

    // 拓扑存在性提前判定：有拓扑时箱体文字改由地理式配线（标签牌）输出，避免重复
    var hasTopo = false;
    for (final l in labels) {
      if (l.topoParentId.isNotEmpty) {
        hasTopo = true;
        break;
      }
    }

    // 标签符号按图例转成 CAD 符号块（INSERT 引用，可在 CAD 中整体编辑）。
    // 轨迹/无标签点不输出符号。
    if (includeLabelSymbols) {
      // **每个点处的线路方向角（度）**：符号与标注随线路方向旋转。
      //
      // 现场图纸惯例：井/箱盖是矩形，顺着杆路摆放才看得顺。
      // 原来 INSERT 的 50 组码固定 0，所有井朝向一致（用户反馈：
      // "井为什么方向一直是一个，可不可以随线的方向"）。
      //
      // 算法：取该点相邻两杆的方向均值（转角处自然过渡）；
      // 只有一条链时用链内相邻点；孤立点则 0°。
      final dirAt = _directionDegAt(labels, baseLon, baseLat, scaleX, scaleY);

      // 符号插入缩放：**1.0**（图块按原尺寸插入）。
      //
      // 依据用户插件实测：`gl003` 块定义 3.0 单位、插入 xscale=1.0，
      // 与"字高 2.5 / 线宽 0.5"同一坐标体系。旧代码用 routeScale/1000
      // （1:3000 → 3.0），符号被放大 3 倍，与插件画的差整整 3 倍。
      //
      // 图例库图块本身就是"纸面毫米"单位，1:1 插入即所见即所得的图例尺寸。
      final symScale = symbolScale; // 用户可调倍率（默认 1.0）
      final offUpM = _mmOf(3.0, routeScale); // 名称在符号上方 3mm
      final offDownM = _mmOf(4.0, routeScale); // 孔数/附加在下方 4mm
      final offNoteM = _mmOf(6.0, routeScale); // 备注 6mm
      final offPhotoM = _mmOf(8.0, routeScale); // 照片数 8mm
      final holeDotsUpM = _mmOf(5.5, routeScale); // 芯线占用点 5.5mm
      for (final l in labels) {
        if (l.typeId == 'track' || l.typeId == 'none') continue;
        final x = (l.lon - baseLon) * scaleX;
        final y = (l.lat - baseLat) * scaleY;
        final lt = l.type;
        final disp = l.name.trim().isNotEmpty ? l.name.trim() : lt.symbol;
        if (l.typeId == 'text') {
          if (disp.isNotEmpty) {
            _text(c, 'BiaoQian', x, y, labelFontM, disp, style: true);
          }
          continue;
        }
        String block;
        if (lt.isOval) {
          block = 'HZ_OVAL';
        } else if (lt.isBox) {
          block = 'HZ_BOX';
        } else if (lt.isTri) {
          block = 'HZ_TRI';
        } else {
          block = 'HZ_POLE';
        }
        // 图例库符号（lispblock.dxf 里的真图块）：直接 INSERT 同名块，
        // 几何与用户 CAD 图例一致，不再用"椭圆/矩形/三角"近似。
        // 块定义在 _appendBlocksSection 里按需写出（只写用到的，不塞整份图例）。
        if (lt.isBlock) {
          final b = lt.block!;
          usedCatalogBlocks.add(lt.id);
          // **符号随线路方向旋转**（用户口径："井的方向能不能随线的方向"）。
          //
          // 但**不是所有符号都该转**：杆、拉线、警示牌这类正立画更好认；
          // 井、箱盖、人手孔这类矩形/椭圆符号顺着杆路摆放才符合现场习惯。
          // 判据用图例分组（`LabelType.group`）：
          //   井 / 箱体 / 人手孔 / 管道  → 随线旋转
          //   杆 / 拉线 / 其它设施      → 保持正立（0°）
          final rot = _shouldFollowRoute(lt) ? (dirAt[l.id] ?? 0.0) : 0.0;
          _appendInsert(c, 'BiaoQian', lt.id, x, y,
              sx: symScale, sy: symScale, rotDeg: rot,
              // 每个图标的独立颜色（用户口径：可以一个点一个色）
              colorRgb: l.iconColor);
          // 名称（可关）：图块本体只含图例里那一个代号字（如 gl004 里的「木」）。
          // 用户口径「块中间没有连线，没有原字」→ showLabelNames=false 时
          // 不再额外压一行名称，只留图块本身。
          if (showLabelNames && disp.isNotEmpty) {
            final top = (b.maxY - _blockBaseY(b)) * symScale;
            _text(c, 'BiaoQian', x, y + top + _mmOf(1.2, routeScale),
                labelFontM, disp, style: true);
          }
          if (l.holes > 0) {
            _appendHoleDots(c, x, y + holeDotsUpM, l);
            _text(c, 'BiaoQian', x, y - offDownM, noteFontM,
                '${l.holes}孔${l.usedHoles > 0 ? '用${l.usedHoles}' : ''}',
                style: true);
          }
          if (l.note.trim().isNotEmpty) {
            _text(c, 'BiaoQian', x, y - offNoteM, noteFontM, l.note.trim(),
                style: true);
          }
          _appendCoordLabel(c, l, x, y, routeScale, noteFontM);
          continue;
        }
        // 箱体/人孔（box/oval）：**矩形框随文字自适应、文字在框内**——
        // 对照真实通信图纸（分纤盒/接头盒画法）：框宽=文字宽+2mm 边距，
        // 框高=字高+1.6mm 边距；交接箱额外画对角线 X（行业符号）。
        if (lt.isBox || lt.isOval) {
          if (disp.isNotEmpty) {
            var wChars = 0.0;
            for (final ch in disp.runes) {
              wChars += ch < 128 ? 0.55 : 1.0;
            }
            final textW = wChars * labelFontM;
            final boxW = textW + _mmOf(2.0, routeScale);
            final boxH = labelFontM + _mmOf(1.6, routeScale);
            _appendRect(c, 'BiaoQian', x - boxW / 2, y - boxH / 2,
                x + boxW / 2, y + boxH / 2);
            if (lt.id == 'crossbox') {
              // 交接箱 = 矩形 + 对角线 X（通信行业符号）
              _appendLine(c, 'BiaoQian', x - boxW / 2, y - boxH / 2,
                  x + boxW / 2, y + boxH / 2);
              _appendLine(c, 'BiaoQian', x - boxW / 2, y + boxH / 2,
                  x + boxW / 2, y - boxH / 2);
            }
            _appendTextCentered(c, 'BiaoQian', x, y, labelFontM, disp);
          } else {
            _appendInsert(c, 'BiaoQian', block, x, y, sx: symScale, sy: symScale);
          }
        } else {
          _appendInsert(c, 'BiaoQian', block, x, y, sx: symScale, sy: symScale);
        }
        // 有拓扑时箱体（光交/分光箱/分纤盒/ONU/机房/基站）的文字
        // 由地理式配线统一输出标签牌，这里只画符号，避免文字重叠
        final topoBox = hasTopo && (lt.role >= 1 && lt.role <= 4 || lt.role == 7);
        if (topoBox) {
          _appendHoleDots(c, x, y + 5.5, l); // 芯线/管孔占用可视化
          _appendCoordLabel(c, l, x, y, routeScale, noteFontM);
          continue;
        }
        // 箱体/人孔文字已在框内（上方入框画法）；杆/引上文字在符号上方。
        if (!lt.isBox && !lt.isOval && disp.isNotEmpty) {
          _text(c, 'BiaoQian', x, y + offUpM, labelFontM, disp, style: true);
        }
        if (l.holes > 0) {
          _appendHoleDots(c, x, y + holeDotsUpM, l);
          _text(c, 'BiaoQian', x, y - offDownM, noteFontM,
              '${l.holes}孔${l.usedHoles > 0 ? '用${l.usedHoles}' : ''}',
              style: true);
        }
        if (l.note.trim().isNotEmpty) {
          _text(c, 'BiaoQian', x, y - offNoteM, noteFontM, l.note.trim(),
              style: true);
        }
        // 现场取证照片数（竣工溯源：CAD 图上知道该点有 N 张现场照片）
        if (l.photoPaths.isNotEmpty) {
          _text(c, 'BiaoQian', x, y - offPhotoM, noteFontM,
              '[${l.photoPaths.length}图]', style: true);
        }
        _appendCoordLabel(c, l, x, y, routeScale, noteFontM);
      }
    }

    // 配线（地理式，对齐手绘样图）：拓扑父子箱体在路由图真实位置上用粗黑线连接，
    // 沿线标注箱体间距离与光缆型号，箱体上方挂标签牌（名称/分光比/备注）。
    if (hasTopo) {
      try {
        _appendTopoGeo(c, labels, baseLon, baseLat, scaleX, scaleY, version);
      } catch (e) {
        // 拓扑异常不阻塞路由图导出（如节点数据不全）
      }
    }

    // 拉直沿线配线图（可选附加，长杆路出图）：放路由图右侧，按 500m 分图幅。
    if (hasTopo && straightenedWiring) {
      try {
        var minLatW = 90.0, maxLatW = -90.0, maxLonW = -180.0;
        for (final l in labels) {
          if (l.lat < minLatW) minLatW = l.lat;
          if (l.lat > maxLatW) maxLatW = l.lat;
          if (l.lon > maxLonW) maxLonW = l.lon;
        }
        final routeW = (maxLonW - labels.first.lon) * scaleX;
        final ox = routeW + 60; // 配线图原点 X（路由图右侧留白）
        final oyTop = (maxLatW - baseLat) * scaleY; // 顶部对齐路由图顶部
        final wiringExtent = _appendWiringDiagram(c, labels, ox, oyTop,
            baseLon, baseLat, scaleX, scaleY, version);
        if (wiringExtent[0] > extMaxX) extMaxX = wiringExtent[0];
        if (wiringExtent[1] < extMinY) extMinY = wiringExtent[1];
        if (wiringExtent[2] > extMaxY) extMaxY = wiringExtent[2];
      } catch (e) {
        // 拉直配线异常不阻塞主图导出
      }
    }

    // 图框：优先用**用户提供的图框**（assets/frames/frame_a3.dxf，尺寸不变）；
    // 装不下就分多张（每张一套完整图框）。没有图框资源时退回旧的矩形框。
    //
    // 传两套范围：
    //   · ext* = 含底图的总包围盒（决定图框最终摆哪、要不要居中）
    //   · route* = 只有杆路的范围（决定**分几幅**）
    //
    // 先把图框里写死的示例工程名换成用户的工程名（v3.20）。
    final frame2 = frame?.replaceProjectName(name);
    // 图框绘制偏移（用于把图签文字画到正确位置）
    final frameOrigin = <double>[0, 0];
    final frameUsed = _appendUserFrameOrFallback(c, frame2,
        extMinX, extMinY, extMaxX, extMaxY, routeMinX, routeMinY,
        routeMaxX, routeMaxY,
        originOut: frameOrigin);
    if (!frameUsed) {
      _appendFrame(c, extMinX, extMinY, extMaxX, extMaxY);
    }
    if (showLegend) {
      _appendLegend(c, labels, extMinX, extMinY);
    }
    // **有用户图框时不再另画指北针**（v3.23）。
    //
    // 用户图框（新块.dxf）自带指北针：圆 + N 字 + 三角，已经在图框里排好。
    // 我们再画一个，就变成两套图框里各有一个"额外的 N"，与图框自带的
    // 那个重叠/错位 —— 用户截图里看到的两个 N 就是这个。
    if (showNorthArrow && !frameUsed) {
      _appendNorthArrow(c, extMaxX, extMaxY);
    }
    if (showTitleBlock) {
      if (frameUsed) {
        // **有用户图框时，往图框自带的图签格子里填字**，不再另画一个（v3.20）。
        //
        // 用户图框（新块.dxf）自带完整图签：5 行格线 y=0.70~30.18、
        // 且"中国通信建设第一工程局有限公司""图号 01"等已经排好版。
        // 我们再画一个 120×30 的图签，就会两个框叠加、文字互相错位 ——
        // 这就是用户反复说"下方的字还是错行"的真正原因。
        _fillFrameTitleCells(c, frame2!, name: name,
            totalPoints: labels.length,
            totalLength: routeTotalLen,
            scale: routeScale,
            // 图框实际绘制偏移：文字必须跟着平移，否则画到框外
            originDx: frameOrigin[0],
            originDy: frameOrigin[1]);
      } else {
        _appendTitleBlock(c, extMinX, extMinY, extMaxX, extMaxY,
            name: name,
            totalPoints: labels.length,
            totalLength: routeTotalLen,
            scale: routeScale);
      }
    }

    sb.write('0\nENDSEC\n');

    // OBJECTS 段（R2000 必需）：根命名对象字典 + ACAD_GROUP。
    if (version == DxfVersion.r2000) {
      _appendObjectsSection(c);
    }

    sb.write('0\nEOF\n');

    // 回填 R2000 HEADER 占位符（句柄种子 / 图幅范围）
    var text = sb.toString();
    if (version == DxfVersion.r2000) {
      text = text
          .replaceFirst('@@HANDSEED@@', h.nextValue.toRadixString(16).toUpperCase())
          .replaceFirst('@@EXTMINX@@', _fmt(extMinX))
          .replaceFirst('@@EXTMINY@@', _fmt(extMinY))
          .replaceFirst('@@EXTMAXX@@', _fmt(extMaxX))
          .replaceFirst('@@EXTMAXY@@', _fmt(extMaxY));
    }

    // 【防复发闸门】产出前用「严格结构校验器」自检：结构不合法立即抛错，
    //  绝不再把「打不开的文件」写盘（上批正是被字符串断言骗过去才出的事故）。
    final problems = DxfStructureValidator.validate(text, version: version);
    if (problems.isNotEmpty) {
      throw StateError('DXF 结构校验未通过，已阻止写出非法文件：\n- ${problems.join('\n- ')}');
    }

    // 两版本均用 GBK 字节写盘（中文 CAD 默认 ANSI_936 代码页），避免乱码
    await robustWriteBytes(f, gbkEncodeBytes(text));
    return DxfExportResult(f, warnings, report);
  }

  // ---- 实体输出辅助 ----

  /// 设备经纬度标注（分线箱/光交/接头盒，用户 2026-12-25 口径）：
  /// 符号下方两行，纬度在上、经度在下，6 位小数，WGS84 原始坐标
  /// （MapLabel 一律 WGS-84 存储，不做 GCJ 偏移）。位置在备注/照片行
  /// （下方 4~8mm）之下，避免遮挡符号、名称与既有注记。
  static void _appendCoordLabel(
    _Ctx c,
    MapLabel l,
    double x,
    double y,
    int routeScale,
    double noteFontM,
  ) {
    if (!needsCoordLabel(l)) return;
    final latHemi = l.lat >= 0 ? 'N' : 'S';
    final lonHemi = l.lon >= 0 ? 'E' : 'W';
    _text(
      c,
      'BiaoQian',
      x,
      y - _mmOf(10.0, routeScale),
      noteFontM,
      '$latHemi ${l.lat.abs().toStringAsFixed(6)}',
      style: true,
    );
    _text(
      c,
      'BiaoQian',
      x,
      y - _mmOf(12.2, routeScale),
      noteFontM,
      '$lonHemi ${l.lon.abs().toStringAsFixed(6)}',
      style: true,
    );
  }

  /// 通用单行文字。R12/R2000 共用。
  /// - [style] 时写 `7 SimSun`（既有业务文字，保持不变）；
  /// - [styleName] 指定具体文字样式名（如路名的 `SongTi`），优先于 [style]；
  /// - [angle] 非空时写旋转 `50`。
  static void _text(_Ctx c, String layer, double x, double y, double h,
      String text,
      {double? angle,
      bool style = true,
      String? styleName,
      bool centered = false,
      bool liftAboveLine = false,
      bool vCenterExact = false,
      double? widthFactor}) {
    // **DXF 文字净化（关键防线）**
    //
    // 组码 1 是单行文本值：里面出现裸的 `\`、`{`、`}` 会让 CAD 解析失败，
    // 打开时报「无效或不完整的 DXF 输入，图形被放弃」。
    // 图框里的 MTEXT 富文本码正是这么带进来的 —— 在 frame_template 已清理，
    // 这里再加一道：任何来源的文字都保证只含安全字符。
    final t = _sanitizeDxfText(text);
    // **默认就写中文样式**（v3.18）。
    //
    // 用户反馈"里面的字体都是乱码"，根因是大量 TEXT 没写组码 7（样式），
    // 于是落回默认 `Standard` —— 而 Standard 是 `txt.shx`，
    // 纯西文 SHX 字体，中文一律显示成 ??? 或方块。
    //
    // 逐个调用点补 `style: true` 太容易漏（图例、桩号、图签、地名…
    // 十几处，且有的在换行后才写参数）。所以把默认值直接改成 true：
    // 想用西文样式的调用方显式传 `style: false` 即可。
    final sn = styleName ?? (style ? 'SimSun' : null);

    // **文字居中：基线原点 + 手工位移**（v3.17）
    //
    // ## 为什么不再用 72/73 对齐码
    // 用户实测："距离不是在线的中间，是在线的上方"。
    // 我们确实写了 `72=1`（水平居中）、`73=2`（垂直居中）+ 对齐点 11/21，
    // 数据完全合规。但 `73=2` 依赖 CAD **自己去量字形包围盒**：
    //   · 中文字形的上下留白不对称，按包围盒居中必然偏上；
    //   · 不少国产 CAD / 看图软件对 R12 的 73 支持不完整，直接忽略，
    //     于是退回"基线在给定点" —— 文字整体抬到线上方。
    //
    // ## 现在的做法（v3.17 第二次修正）
    // 用户反馈"距离数字在线条上方，不在中间" —— 排查发现坐标本身就在线段
    // 中点（偏差 0.00），真正的问题是 **`73=2` 垂直居中被忽略**，
    // 导致文字退回"基线在给定点"，字身整体抬到线以上。
    //
    // 改为：**不写 73**，垂直位置由我们自己按字高算死。
    //   · 水平：72=1（水平居中，所有 CAD 都支持）；
    //   · 垂直：把插入点下移 0.35×字高，让字身**压在线上**（视觉居中）；
    //   · 另给 0.55×字高 的上移量选项（`liftAboveLine`），
    //     让标注**明显浮在线条上方**，避免与线重叠、看着乱。
    //
    // 0.35 的来历：宋体汉字字身约占 em 的 0.86，基线到字身中心 ≈0.35em。
    //
    // [vCenterExact]：**表格式精确居中**（v3.21）。
    // 图签要落在格子的几何正中，不能再叠 0.35h 的基线补偿 ——
    // 那个补偿是给"压在线条上"的标注用的。图签用它会整体下沉
    // 1.0~1.6 个单位，正是用户说的"字老错行，没在表格内"。
    // **v3.34：垂直居中一律交给 CAD 自己做（组码 72=4 Middle）**
    //
    // 之前用"基线点 + 手工下移 0.35×字高"来模拟垂直居中，只要字体、字高、
    // 旋转或 CAD 的字形度量稍有差异，文字就会整体偏上/偏下 ——
    // 用户反复反馈的"字体偏移、不协调"就是它。
    //
    // 72=4（Middle）是 DXF 规范里的"正中"对齐：由 CAD 按文字实际包围盒
    // 计算，插入点即文字几何中心，各家 CAD（AutoCAD / 中望 / 浩辰）都支持。
    // 只在需要"浮在线条上方"时，沿**文字法线**做一次整体平移。
    final dOff = (centered && liftAboveLine) ? h * 0.9 : 0.0;
    final rad = (angle ?? 0) * math.pi / 180;
    final xAdj = x - math.sin(rad) * dOff;
    final yAdj = y + math.cos(rad) * dOff;

    c.ent('TEXT', layer, 'AcDbText');
    if (sn != null) c.sb.write('7\n$sn\n');
    c.sb.write(
        '10\n${_fmt(xAdj)}\n20\n${_fmt(yAdj)}\n30\n0\n40\n${_fmt(h)}\n');
    // 宽度因子（组码 41）：原版图框的字是压扁的（0.7/0.8），
    // 不带上就会比原图宽 25%~43%，右侧顶出框。
    if (widthFactor != null && (widthFactor - 1.0).abs() > 0.001) {
      c.sb.write('41\n${_fmt(widthFactor)}\n');
    }
    if (angle != null) c.sb.write('50\n${angle.toStringAsFixed(1)}\n');

    // **文本值必须先写**（v3.21 修）。
    //
    // 原来顺序是 `72\n1\n` → `11\n<对齐点x>` → `1\n<文本>`。
    // 这样组码 `72` 的值 `1` 与下一个组码 `11` 紧邻，实际字节是：
    //     72\n1\n11\n28.963\n...
    // 部分解析器（含我们自己的测试正则）会把 `1\n1` 连读成组码 `11`，
    // 于是文本被解析成 "11" —— 用户看到的就是图签里全是 `11`。
    //
    // DXF 组码本来就无序要求，把 `1\n<文本>` 提到前面即可消除歧义。
    c.sb.write('1\n$t\n');
    if (centered) {
      // 72=4 = 正中（水平垂直都居中），插入点即文字几何中心。
      // 对齐点（11/21）与插入点一致，R12/R2000 均按此解释。
      c.sb.write('72\n4\n');
      c.sb.write('11\n${_fmt(xAdj)}\n21\n${_fmt(yAdj)}\n31\n0\n');
    }
    if (c.r2000) c.sb.write('100\nAcDbText\n');
  }

  static void _appendLine(_Ctx c, String layer,
      double x1, double y1, double x2, double y2) {
    c.ent('LINE', layer, 'AcDbLine');
    c.sb.write('10\n${_fmt(x1)}\n20\n${_fmt(y1)}\n30\n0\n11\n'
        '${_fmt(x2)}\n21\n${_fmt(y2)}\n31\n0\n');
  }

  /// 多段线（**版本分支**）：
  /// - R2000 → `LWPOLYLINE`（`90` 点数 / `70` 闭合位 / `43` 常宽）；
  /// - R12   → 经典 `POLYLINE/VERTEX/SEQEND`（`40`/`41` 常宽）。
  ///
  /// [closed] 为 true 时闭合（如建筑轮廓）；[width] > 0 写常宽。
  static void _appendPolyline(_Ctx c, String layer,
      List<List<double>> pts,
      {bool closed = false,
      double width = 0,
      DxfVersion version = DxfVersion.r12}) {
    if (pts.length < 2) return;
    if (version == DxfVersion.r2000) {
      c.ent('LWPOLYLINE', layer, 'AcDbPolyline');
      c.sb.write('90\n${pts.length}\n70\n${closed ? 1 : 0}\n');
      if (width > 0) c.sb.write('43\n${_fmt(width)}\n');
      for (final p in pts) {
        c.sb.write('10\n${_fmt(p[0])}\n20\n${_fmt(p[1])}\n');
      }
    } else {
      c.sb.write('0\nPOLYLINE\n8\n$layer\n66\n1\n70\n${closed ? 1 : 0}\n');
      if (width > 0) {
        c.sb.write('40\n${_fmt(width)}\n41\n${_fmt(width)}\n');
      }
      for (final p in pts) {
        c.sb.write('0\nVERTEX\n8\n$layer\n'
            '10\n${_fmt(p[0])}\n20\n${_fmt(p[1])}\n30\n0\n');
      }
      c.sb.write('0\nSEQEND\n8\n$layer\n');
    }
  }

  /// 杆路多段线：按符号实际尺寸**在符号处断开**。
  ///
  /// ## 为什么要断开
  /// 用户口径："块中间没有连线"。图块是有尺寸的（杆 3.1mm、井 4.1mm、
  /// 拉线 10mm、警示牌 15mm），整条线从符号中心穿过去，在 CAD 里就是
  /// "一根棍子捅穿符号"。所以每段线两端各缩进一个**符号半宽**，
  /// 线只画到符号边缘。
  ///
  /// ## 为什么仍是一条多段线
  /// 断开后如果逐段写 LINE，CAD 里选中就是一堆碎线（用户明确要"多段线"）。
  /// 这里把断开后的若干**子折线**各自写成一条 POLYLINE —— 每条都是真多段线，
  /// 且都带全局线宽。
  ///
  /// ## 尺寸口径
  /// 符号是"纸面毫米"，地面米数 = mm / 1000 × 出图比例，
  /// 与 `simScale`/字高完全同口径，保证任何比例下断开量与符号一致。
  static void _appendRodPolyline(
    _Ctx c,
    List<MapLabel> chain,
    List<List<double>> cart,
    int routeScale,
    double widthM,
    DxfVersion version, {
    double symbolScale = 1.0,
  }) {
    // 每个点的"断开半径"（图纸单位）：符号半宽 × 用户缩放 × 收缩系数。
    //
    // 0.88 的收缩：符号包络是外接尺寸（矩形取 maxSide/2），
    // 线走到包络边会留一大截空白。略微探进去，视觉上才"相接"。
    const shrink = 0.88;
    final radius = <double>[];
    for (final l in chain) {
      final halfMm = _symbolHalfSpanMm(l);
      final eff = (halfMm <= 0 ? 0.4 : halfMm) * symbolScale * shrink;
      radius.add(_mmOf(eff, routeScale));
    }

    // 逐段生成"可见子段"（两端各缩进），再把首尾相接的子段合并成折线。
    final runs = <List<List<double>>>[];
    List<List<double>>? cur;
    var swallowed = 0; // 被符号完全覆盖（不画线）的段数
    for (var i = 0; i < cart.length - 1; i++) {
      final p0 = cart[i], p1 = cart[i + 1];
      final dx = p1[0] - p0[0], dy = p1[1] - p0[1];
      final len = math.sqrt(dx * dx + dy * dy);
      if (len <= 1e-9) continue;
      final ux = dx / len, uy = dy / len;
      var t0 = radius[i]; // 起点缩进
      var t1 = len - radius[i + 1]; // 终点缩进
      if (t1 <= t0) {
        // 两符号几乎重合：这一段完全被符号盖住 → 不画。
        // 仍要收尾当前 run，避免把不相邻的段连成一条。
        swallowed++;
        if (cur != null && cur.length >= 2) runs.add(cur);
        cur = null;
        continue;
      }
      final a = [p0[0] + ux * t0, p0[1] + uy * t0];
      final b = [p0[0] + ux * t1, p0[1] + uy * t1];
      if (cur == null) {
        cur = [a, b];
      } else {
        // 与上一子段首尾相接（中间只隔着一个符号）→ 继续同一条折线。
        final last = cur.last;
        if ((last[0] - a[0]).abs() < 1e-6 && (last[1] - a[1]).abs() < 1e-6) {
          cur.add(b);
        } else {
          if (cur.length >= 2) runs.add(cur);
          cur = [a, b];
        }
      }
    }
    if (cur != null && cur.length >= 2) runs.add(cur);

    // 兜底：整条链全被符号覆盖，但**各点确实分开**（不是重合）时才补一条
    // 符号中心之间的连线。
    //
    // 为什么要区分"重合"与"符号覆盖"：
    // · 多点重合（现场误点两次）→ 净跨度为 0，图上一根线都没有才正确，
    //   强行画一条零长线反而制造垃圾实体；
    // · 点确实分开、只是符号尺寸把它们之间的空隙吃掉了（比例小/符号大）→
    //   杆路存在这件事必须看得见，否则用户以为"点没连上"。
    if (runs.isEmpty && swallowed > 0) {
      final distinct = <List<double>>[];
      for (final p in cart) {
        final dup = distinct.any((q) =>
            (q[0] - p[0]).abs() < 1e-9 && (q[1] - p[1]).abs() < 1e-9);
        if (!dup) distinct.add(p);
      }
      if (distinct.length >= 2) {
        _appendPolyline(c, 'GanLu', distinct,
            width: widthM, version: version);
      }
    }

    for (final run in runs) {
      _appendPolyline(c, 'GanLu', run, width: widthM, version: version);
    }
  }

  /// 符号在纸面上的**半宽**（毫米）：用于杆路在符号处断开的缩进量。
  ///
  /// 取值优先用图块真实包络（`DxfBlock` 的 width/height），预置符号按
  /// 各形状的固定尺寸给（与 `_appendBlocksSection` 里定义的块尺寸一致）。
  /// 返回 0 表示"该点不画符号"（轨迹/无标签/文字），调用方退化为 0.4mm 空隙。
  static double _symbolHalfSpanMm(MapLabel l) {
    final lt = l.type;
    if (lt.id == 'track' || lt.id == 'none' || lt.id == 'text') return 0;
    final b = lt.block;
    if (b != null && !b.isEmpty) {
      // 图块单位即纸面毫米 → 半宽 = max(宽,高)/2
      return b.maxSide / 2;
    }
    // 预置符号：与块定义尺寸对齐（人孔 6×3.5 / 箱体 5×3 / 引上 3 / 杆 r=1.2）
    if (lt.isOval) return 3.0; // HZ_OVAL 半宽
    if (lt.isBox) return 2.5; // HZ_BOX 半宽
    if (lt.isTri) return 1.5; // HZ_TRI 半宽
    return 1.2; // HZ_POLE 半径
  }

  /// 管廊双线：整链一条闭合偏移多段线（转角用平均法向自然对接，
  /// 不再逐段独立封口导致转角出头）。
  static void _appendCorridor(_Ctx c, List<List<double>> pts, double w,
      DxfVersion version) {
    if (pts.length < 2 || w <= 0) return;
    final n = pts.length;
    final nrm = _avgNormals(pts);
    final w2 = w / 2.0;
    final outline = <List<double>>[
      for (var i = 0; i < n; i++)
        [pts[i][0] + nrm[i][0] * w2, pts[i][1] + nrm[i][1] * w2],
      for (var i = n - 1; i >= 0; i--)
        [pts[i][0] - nrm[i][0] * w2, pts[i][1] - nrm[i][1] * w2],
    ];
    _appendPolyline(c, 'GuanLang', outline, closed: true, version: version);
  }

  /// 折线各顶点平均法向（转角两侧线段法向均值归一化；端点用自身线段法向）。
  /// 管廊双线与道路双线描边共用此算法（转角自然对接，不出头）。
  static List<List<double>> _avgNormals(List<List<double>> pts) {
    final n = pts.length;
    final nrm = <List<double>>[];
    for (var i = 0; i < n; i++) {
      List<double> dPrev, dNext;
      if (i == 0) {
        dPrev = dNext = _dir(pts[0], pts[1]);
      } else if (i == n - 1) {
        dPrev = dNext = _dir(pts[n - 2], pts[n - 1]);
      } else {
        dPrev = _dir(pts[i - 1], pts[i]);
        dNext = _dir(pts[i], pts[i + 1]);
      }
      var nx = -(dPrev[1] + dNext[1]) / 2;
      var ny = (dPrev[0] + dNext[0]) / 2;
      final len = math.sqrt(nx * nx + ny * ny);
      if (len < 1e-9) {
        nx = -dPrev[1];
        ny = dPrev[0];
      } else {
        nx /= len;
        ny /= len;
      }
      nrm.add([nx, ny]);
    }
    return nrm;
  }

  /// 沿折线法向整体偏移 [off] 米（正=左法向，负=右法向），返回偏移后折线（不闭合）。
  static List<List<double>> _offsetPolyline(List<List<double>> pts, double off) {
    final n = pts.length;
    if (n < 2) return const [];
    final nrm = _avgNormals(pts);
    return [
      for (var i = 0; i < n; i++)
        [pts[i][0] + nrm[i][0] * off, pts[i][1] + nrm[i][1] * off]
    ];
  }

  static List<double> _dir(List<double> a, List<double> b) {
    final dx = b[0] - a[0], dy = b[1] - a[1];
    final len = math.sqrt(dx * dx + dy * dy);
    if (len < 1e-9) return [1.0, 0.0];
    return [dx / len, dy / len];
  }

  // ══════════════════════════════════════════════════════════════════
  // v3.41 道路路面索引（图纸单位）
  //
  // 为什么需要：旧实现每条路独立画两条边线，既不与邻路求交也不裁剪，
  // 于是 A3 单幅上 92% 的道路边线在路口"穿"过去（用户口径："交叉口
  // 衔接处多余的没有修剪掉"）。要修就必须让每条路"知道"别的路占了
  // 哪些地方，而全量两两求交是 O(n²)（市区几千条路 = 千万次），
  // 所以先把路面段切段登记进方格，查询只看邻近格。
  //
  // 单位说明：这里的坐标是**图纸单位**（v3.13 起 1 单位 = 比例/1000 米，
  // 数值上等于纸面毫米），半宽也是毫米，距离直接可比。
  // ══════════════════════════════════════════════════════════════════

  /// 各顶点的斜接偏移量（扁平 [dx0,dy0,dx1,dy1,...]，已乘 [off]）。
  static List<double> _miterOffsets(List<List<double>> pts, double off,
      double miterLimit) {
    final n = pts.length;
    if (n < 2) return const [];
    final out = <double>[];
    for (var i = 0; i < n; i++) {
      List<double> dPrev, dNext;
      if (i == 0) {
        dPrev = dNext = _dir(pts[0], pts[1]);
      } else if (i == n - 1) {
        dPrev = dNext = _dir(pts[n - 2], pts[n - 1]);
      } else {
        dPrev = _dir(pts[i - 1], pts[i]);
        dNext = _dir(pts[i], pts[i + 1]);
      }
      var nx = -(dPrev[1] + dNext[1]) / 2;
      var ny = (dPrev[0] + dNext[0]) / 2;
      final len = math.sqrt(nx * nx + ny * ny);
      // 斜接补偿（v3.41）：转角处两条线段的法向均值长度 `len` 只有 cos(θ/2)，
      // 直接乘 off 会让边线在急弯处**变窄**（实测 90° 弯只剩 71%），
      // 表现为"边线压到路面里、路宽看起来忽宽忽窄"。放大系数 1/len = 1/cos(θ/2)。
      var scale = 1.0;
      if (len < 1e-9) {
        nx = -dPrev[1];
        ny = dPrev[0];
        scale = miterLimit; // 180° 折返，限制斜接长度避免尖刺
      } else {
        nx /= len;
        ny /= len;
        scale = math.min(miterLimit, 1.0 / len);
      }
      out.add(nx * off * scale);
      out.add(ny * off * scale);
    }
    return out;
  }

  /// 沿折线法向偏移 [off]（正=左法向，负=右法向），**带斜接补偿**。
  ///
  /// 与 [_offsetPolyline] 的唯一区别就是转角处按 1/cos(θ/2) 放大平移量，
  /// 保证边线到中心线的垂距恒等于 |off|（直线段上两者完全一致）。
  static List<List<double>> _offsetPolylineMiter(List<List<double>> pts,
      double off, {double miterLimit = 3.0}) {
    final n = pts.length;
    if (n < 2) return const [];
    final offs = _miterOffsets(pts, off, miterLimit);
    if (offs.length < n * 2) return _offsetPolyline(pts, off);
    return [
      for (var i = 0; i < n; i++) [pts[i][0] + offs[i * 2], pts[i][1] + offs[i * 2 + 1]]
    ];
  }

  /// 线段 AB 上"落在 CD 胶囊（半径 [r]）内"的参数区间集合。
  ///
  /// 解析求解，不采样。胶囊 = 线段 CD 外扩 [r] 的圆角矩形，判定拆成三段：
  ///   · 轴向投影落在 [0, |CD|] 内 → 到无限直线的法向距离 |b| < r（线性约束）
  ///   · 投影在 C 之外           → |P - C| < r（二次不等式）
  ///   · 投影在 D 之外           → |P - D| < r（二次不等式）
  /// 每段都化成 t 上的区间，最后可能得到 1~3 个区间。
  ///
  /// 为什么必须解析：旧实现按 0.7 图纸单位重采样再逐点查格子，A3 单幅
  /// （3107 条路 / 13598 段）就要算 72 万个点、市区大框（11069 条路）
  /// 要算 294 万个点 —— CI 实测把门禁跑到 18 分钟超时被取消。
  static List<List<double>> _capsuleInterval(
      double ax, double ay, double bx, double by,
      double cx, double cy, double dx, double dy, double r) {
    final out = <List<double>>[];
    final wx = bx - ax, wy = by - ay;
    final vx = ax - cx, vy = ay - cy;
    final ex = dx - cx, ey = dy - cy;
    final el2 = ex * ex + ey * ey;

    void push(double lo, double hi) {
      if (lo < 0) lo = 0;
      if (hi > 1) hi = 1;
      if (hi - lo > 1e-9) out.add(<double>[lo, hi]);
    }

    // 退化：CD 长度为 0 → 以 C 为圆心、r 为半径的圆。
    if (el2 < 1e-18) {
      final qa = wx * wx + wy * wy;
      if (qa < 1e-18) return out;
      final qb = 2 * (vx * wx + vy * wy);
      final qc = vx * vx + vy * vy - r * r;
      final disc = qb * qb - 4 * qa * qc;
      if (disc <= 0) return out;
      final sq = math.sqrt(disc);
      push((-qb - sq) / (2 * qa), (-qb + sq) / (2 * qa));
      return out;
    }

    final el = math.sqrt(el2);
    final ux = ex / el, uy = ey / el; // 轴向
    final nx = -uy, ny = ux; // 法向
    // a(t) = a0 + aw*t（轴向投影），b(t) = b0 + bw*t（法向距离，带符号）
    final a0 = vx * ux + vy * uy, aw = wx * ux + wy * uy;
    final b0 = vx * nx + vy * ny, bw = wx * nx + wy * ny;

    // —— 分支一：0 <= a(t) <= el 且 |b(t)| < r ——
    var lo = 0.0, hi = 1.0;
    var empty = false;
    void clipGe(double c0, double cw) {
      // 解 c0 + cw*t >= 0
      if (cw.abs() < 1e-18) {
        if (c0 < 0) empty = true;
        return;
      }
      final t = -c0 / cw;
      if (cw > 0) {
        if (t > lo) lo = t;
      } else {
        if (t < hi) hi = t;
      }
    }

    clipGe(a0, aw); // a >= 0
    clipGe(el - a0, -aw); // a <= el
    clipGe(r - b0, -bw); // b <= r
    clipGe(b0 + r, bw); // b >= -r
    if (!empty && hi - lo > 1e-9) push(lo, hi);

    // —— 分支二/三：投影在端点外，用圆心约束 ——
    void circleRange(double px, double py, bool beforeStart) {
      final qa = wx * wx + wy * wy;
      if (qa < 1e-18) return;
      final dvx = ax - px, dvy = ay - py;
      final qb = 2 * (dvx * wx + dvy * wy);
      final qc = dvx * dvx + dvy * dvy - r * r;
      final disc = qb * qb - 4 * qa * qc;
      if (disc <= 0) return;
      final sq = math.sqrt(disc);
      var slo = (-qb - sq) / (2 * qa);
      var shi = (-qb + sq) / (2 * qa);
      // 只保留该分支有效的轴向侧
      var blo = 0.0, bhi = 1.0;
      var bempty = false;
      void clipGe2(double c0, double cw) {
        if (cw.abs() < 1e-18) {
          if (c0 < 0) bempty = true;
          return;
        }
        final t = -c0 / cw;
        if (cw > 0) {
          if (t > blo) blo = t;
        } else {
          if (t < bhi) bhi = t;
        }
      }

      if (beforeStart) {
        clipGe2(-a0, -aw); // a <= 0
      } else {
        clipGe2(a0 - el, aw); // a >= el
      }
      if (bempty) return;
      if (blo > slo) slo = blo;
      if (bhi < shi) shi = bhi;
      push(slo, shi);
    }

    circleRange(cx, cy, true);
    circleRange(dx, dy, false);
    return out;
  }



  /// 折线总长度（图纸单位）。
  static double _pathLen(List<List<double>> pts) {
    var sum = 0.0;
    for (var i = 1; i < pts.length; i++) {
      final dx = pts[i][0] - pts[i - 1][0];
      final dy = pts[i][1] - pts[i - 1][1];
      sum += math.sqrt(dx * dx + dy * dy);
    }
    return sum;
  }

  /// 把首尾相接、方向连续的边线段合并回长段（v3.34.2）。
  ///
  /// 判定"同一段边线的延续"：上段末点与下段首点重合（1e-6）且夹角 < 30°。
  /// 合并后长度仍 < [minLen] 的短段直接丢弃 —— 那是路口里被剪剩的渣。
  static List<List<List<double>>> _mergeEdgeSegments(
    List<List<List<double>>> segs, {
    double minLen = 0.8,
  }) {
    if (segs.length <= 1) {
      return segs.where((p) => _pathLen(p) >= minLen).toList();
    }

    /// 判断 b 能否接在 a 后面。
    bool canFollow(List<List<double>> a, List<List<double>> b) {
      final ea = a.last, sb = b.first;
      if ((ea[0] - sb[0]).abs() > 1e-6 || (ea[1] - sb[1]).abs() > 1e-6) {
        return false;
      }
      // 方向连续：取 a 的最后一段与 b 的第一段比较
      if (a.length < 2 || b.length < 2) return true;
      final ax = a.last[0] - a[a.length - 2][0];
      final ay = a.last[1] - a[a.length - 2][1];
      final bx = b[1][0] - b[0][0];
      final by = b[1][1] - b[0][1];
      final la = math.sqrt(ax * ax + ay * ay);
      final lb = math.sqrt(bx * bx + by * by);
      if (la < 1e-9 || lb < 1e-9) return true;
      final cosv = (ax * bx + ay * by) / (la * lb);
      return cosv > 0.866; // < 30°
    }

    final out = <List<List<double>>>[];
    final rest = List<List<List<double>>>.from(segs);

    while (rest.isNotEmpty) {
      var cur = rest.removeAt(0);
      var merged = true;
      while (merged) {
        merged = false;
        for (var i = 0; i < rest.length; i++) {
          if (canFollow(cur, rest[i])) {
            final nxt = rest.removeAt(i);
            // 拼上（跳过重复的首点）
            cur = [...cur, ...nxt.skip(1)];
            merged = true;
            break;
          }
        }
      }
      if (_pathLen(cur) >= minLen) out.add(cur);
    }
    return out;
  }

  /// 把一条边线按"落在其它道路路面内"的区间切开，返回若干段**未遮挡**折线。
  ///
  /// 这是"交叉口衔接处多余的没修剪掉"的修复：旧实现每条路各自画两条偏移线，
  /// 从不与相邻道路求交，于是每个路口都有四条边线互相穿过去，图上是井字形的
  /// 多余线段。现在先解出"被别家路面盖住"的 t 区间，再取补集切段。
  ///
  /// 性能：每个边线段先用外扩包围盒查方格，候选通常 0~5 段；无候选就直接整段
  /// 保留（城市里绝大多数路段属于这种），只有真正靠路口的那几段才做解析求交。
  static List<List<List<double>>> _clipRoadEdge(
      List<List<double>> line, _RoadTrim trim, int selfIdx, double halfW) {
    if (line.length < 2) return const <List<List<double>>>[];
    final segs = <List<List<double>>>[];
    var keep = <List<double>>[];

    void flush() {
      if (keep.length >= 2) segs.add(keep);
      keep = <List<double>>[];
    }

    for (var i = 1; i < line.length; i++) {
      final a = line[i - 1], b = line[i];
      if ((a[0] - b[0]).abs() < 1e-12 && (a[1] - b[1]).abs() < 1e-12) {
        continue;
      }
      // 粗筛：边线段包围盒外扩"其它路面最大半宽"，取候选路面段
      final cands = trim.grid.nearBox(
          math.min(a[0], b[0]) - trim.maxHalf,
          math.min(a[1], b[1]) - trim.maxHalf,
          math.max(a[0], b[0]) + trim.maxHalf,
          math.max(a[1], b[1]) + trim.maxHalf);

      final blocked = <List<double>>[];
      for (final c in cands) {
        final band = trim.bands[c[0]];
        if (band.idx == selfIdx) continue;
        // 胶囊半径取恰好 halfW（v3.51 的 1.02 改回 1.0）：路口转角
        // 是两条边线直线的交点，该点到两条中心线的距离恰为各自
        // halfW，半径取 1.0 时两条边线都恰好停在交点上、严丝合缝
        // 汇合（并集轮廓）。旧 0.95 时交点在两条胶囊之外、边线在
        // 角上互相穿过去；1.02 时边线停在交点内侧 2% 处，转角留
        // 微缺口+过冲台阶，放大看不连续。浮点误差由转角封口的
        // 微距吸附兜底。
        final r = band.halfW;
        if (r <= 1e-9) continue;
        final q0 = band.pts[c[1]], q1 = band.pts[c[1] + 1];
        // v3.42：**近乎同向的道路不当路口剪**。
        //
        // 用户反馈"有些道路之间还有点缝隙"。实测新导出的 1111899889.dxf：
        // 54 个 >0.3mm 的边线缝隙里 50 个是 `cos=1.000` 的**沿路缺口**，
        // 量级 p99=1.521mm ≈ 2×0.76（primary 半宽）。
        //
        // 机制：一条路被拆成两个要素（属性不同，chain_roads 不合并）时，
        // A 的边线在接头处被 B 的路面胶囊剪掉 0.95·halfW，B 的边线也被 A 剪掉
        // 0.95·halfW，沿路留下约 1.9·halfW 的空档。同向不剪，空档就不存在。
        // 真正的十字/丁字路口两条路近乎垂直（cos 远小于 0.9），照旧裁剪。
        final ex = q1[0] - q0[0], ey = q1[1] - q0[1];
        final el = math.sqrt(ex * ex + ey * ey);
        final ddx = b[0] - a[0], ddy = b[1] - a[1];
        final dl = math.sqrt(ddx * ddx + ddy * ddy);
        if (el > 1e-12 && dl > 1e-12) {
          final cosv = (ddx * ex + ddy * ey) / (dl * el);
          if (cosv.abs() > 0.9) {
            // v3.43：同向**且沿路几乎不重叠**才跳过（接缝），大量重叠是并行重线。
            //
            // v3.42 只判同向，结果把"相邻的平行道路"也放过不剪了：用户新导出的
            // 899889.dxf 里 DaoLuBian 从 94 条涨到 221 条，共线重叠检测出 11 对
            // 线段互相贴合（间距 0.004~0.38mm、重叠总长 115mm）。那是主干道与
            // 辅路、小区内部路彼此并行，本来就该各自把对方的路面剪掉。
            //
            // 而真正要放过的接缝是：两条共线道路在接头处相接，A 的边线只在
            // B 的路面上擦过 `2·halfW` 那么长（p99=1.521mm ≈ 2×0.76），
            // 沿路投影重叠占比很小。用重叠比例区分：>0.5 视为并行重线，照剪。
            final ux = ex / el, uy = ey / el;
            final ta = (a[0] - q0[0]) * ux + (a[1] - q0[1]) * uy;
            final tb = (b[0] - q0[0]) * ux + (b[1] - q0[1]) * uy;
            final lo = math.min(ta, tb), hi = math.max(ta, tb);
            final ov = math.min(hi, el) - math.max(lo, 0.0);
            final spanMin = math.min(dl, el);
            if (ov <= spanMin * 0.5) {
              continue;
            }
          }
        }
        // 逐段包围盒再排除一次（nearBox 只按边线段整体包围盒筛过）
        if (math.min(q0[0], q1[0]) - r > math.max(a[0], b[0])) continue;
        if (math.max(q0[0], q1[0]) + r < math.min(a[0], b[0])) continue;
        if (math.min(q0[1], q1[1]) - r > math.max(a[1], b[1])) continue;
        if (math.max(q0[1], q1[1]) + r < math.min(a[1], b[1])) continue;
        blocked.addAll(_capsuleInterval(
            a[0], a[1], b[0], b[1], q0[0], q0[1], q1[0], q1[1], r));
      }

      if (blocked.isEmpty) {
        if (keep.isEmpty) keep.add(a);
        keep.add(b);
        continue;
      }

      blocked.sort((x, y) => x[0].compareTo(y[0]));
      void emit(double t0, double t1) {
        if (t1 - t0 < 1e-9) return;
        final p0 = <double>[
          a[0] + (b[0] - a[0]) * t0,
          a[1] + (b[1] - a[1]) * t0
        ];
        final p1 = <double>[
          a[0] + (b[0] - a[0]) * t1,
          a[1] + (b[1] - a[1]) * t1
        ];
        if (keep.isNotEmpty) {
          final last = keep.last;
          if ((last[0] - p0[0]).abs() > 1e-9 ||
              (last[1] - p0[1]).abs() > 1e-9) {
            flush();
          }
        }
        keep.add(p0);
        keep.add(p1);
      }

      var cursor = 0.0;
      for (final iv in blocked) {
        if (iv[0] > cursor) emit(cursor, iv[0]);
        if (iv[1] > cursor) cursor = iv[1];
        if (cursor >= 1.0 - 1e-9) break;
      }
      if (cursor < 1.0 - 1e-9) {
        emit(cursor, 1.0);
      } else {
        flush();
      }
    }
    flush();
    return segs;
  }

  /// 点到环边界的最短距离。
  static double _distToRing(List<double> pt, List<List<double>> ring) {
    var best = double.infinity;
    for (var i = 1; i < ring.length; i++) {
      final a = ring[i - 1], b = ring[i];
      final dx = b[0] - a[0], dy = b[1] - a[1];
      final l2 = dx * dx + dy * dy;
      var t = 0.0;
      if (l2 > 1e-18) {
        t = ((pt[0] - a[0]) * dx + (pt[1] - a[1]) * dy) / l2;
        if (t < 0) t = 0;
        if (t > 1) t = 1;
      }
      final qx = a[0] + t * dx, qy = a[1] + t * dy;
      final d = math.sqrt(
          (pt[0] - qx) * (pt[0] - qx) + (pt[1] - qy) * (pt[1] - qy));
      if (d < best) best = d;
    }
    return best;
  }

  /// 线段 AB 落在环 [ring] 内部（或沿立面重合）的 t 区间（v3.51）。
  ///
  /// 先收集与环各边的交点 t（共线重合时取环边端点的投影 t），
  /// 再逐子区间用中点判定：环内、或距边界 < 0.02（沿立面重合的
  /// 双线）都算遮挡。
  static List<List<double>> _segRingIntervals(
      List<double> a, List<double> b, List<List<double>> ring) {
    final wx = b[0] - a[0], wy = b[1] - a[1];
    final wl2 = wx * wx + wy * wy;
    if (wl2 < 1e-18) return const <List<double>>[];
    final ts = <double>[0.0, 1.0];
    for (var i = 1; i < ring.length; i++) {
      final c = ring[i - 1], d = ring[i];
      final ex = d[0] - c[0], ey = d[1] - c[1];
      final den = wx * ey - wy * ex;
      if (den.abs() < 1e-12) {
        // 平行：共线时把环边端点投影到 AB 上（重合段的端点）
        final vx = c[0] - a[0], vy = c[1] - a[1];
        if ((vx * wy - vy * wx).abs() < 1e-9) {
          for (final q in [c, d]) {
            final t = ((q[0] - a[0]) * wx + (q[1] - a[1]) * wy) / wl2;
            if (t > 0 && t < 1) ts.add(t);
          }
        }
        continue;
      }
      final vx = c[0] - a[0], vy = c[1] - a[1];
      final t = (vx * ey - vy * ex) / den;
      final u = (vx * wy - vy * wx) / den;
      if (t > 0 && t < 1 && u >= 0 && u <= 1) ts.add(t);
    }
    ts.sort();
    final out = <List<double>>[];
    for (var i = 1; i < ts.length; i++) {
      final t0 = ts[i - 1], t1 = ts[i];
      if (t1 - t0 < 1e-9) continue;
      final tm = (t0 + t1) / 2;
      final mid = <double>[a[0] + wx * tm, a[1] + wy * tm];
      if (GeoUtil.pointInRingXY(mid, ring) || _distToRing(mid, ring) < 0.02) {
        if (out.isNotEmpty && (out.last[1] - t0).abs() < 1e-9) {
          out.last[1] = t1;
        } else {
          out.add(<double>[t0, t1]);
        }
      }
    }
    return out;
  }

  /// 把已按路面修剪过的边线段再按建筑裁剪（v3.51）。
  ///
  /// 建筑画在图上时边线不该穿过它：进入建筑内部或沿立面重合的
  /// 部分丢掉。只在建筑确实被画出时调用（建筑不画则不裁，
  /// 免得边线凭空缺口）。
  static List<List<List<double>>> _clipSegsAgainstBuildings(
      List<List<List<double>>> segs, _BuildingClip clip) {
    final out = <List<List<double>>>[];
    for (final line in segs) {
      var keep = <List<double>>[];
      void flush() {
        if (keep.length >= 2) out.add(keep);
        keep = <List<double>>[];
      }

      for (var i = 1; i < line.length; i++) {
        final a = line[i - 1], b = line[i];
        final cands = clip.nearBox(
            math.min(a[0], b[0]),
            math.min(a[1], b[1]),
            math.max(a[0], b[0]),
            math.max(a[1], b[1]));
        if (cands.isEmpty) {
          if (keep.isEmpty) keep.add(a);
          keep.add(b);
          continue;
        }
        final blocked = <List<double>>[];
        for (final ci in cands) {
          blocked.addAll(_segRingIntervals(a, b, clip.rings[ci]));
        }
        if (blocked.isEmpty) {
          if (keep.isEmpty) keep.add(a);
          keep.add(b);
          continue;
        }
        blocked.sort((x, y) => x[0].compareTo(y[0]));
        void emit(double t0, double t1) {
          if (t1 - t0 < 1e-9) return;
          final p0 = <double>[
            a[0] + (b[0] - a[0]) * t0,
            a[1] + (b[1] - a[1]) * t0
          ];
          final p1 = <double>[
            a[0] + (b[0] - a[0]) * t1,
            a[1] + (b[1] - a[1]) * t1
          ];
          if (keep.isNotEmpty) {
            final last = keep.last;
            if ((last[0] - p0[0]).abs() > 1e-9 ||
                (last[1] - p0[1]).abs() > 1e-9) {
              flush();
            }
          }
          keep.add(p0);
          keep.add(p1);
        }

        var cursor = 0.0;
        for (final iv in blocked) {
          if (iv[0] > cursor) emit(cursor, iv[0]);
          if (iv[1] > cursor) cursor = iv[1];
          if (cursor >= 1.0 - 1e-9) break;
        }
        if (cursor < 1.0 - 1e-9) {
          emit(cursor, 1.0);
        } else {
          flush();
        }
      }
      flush();
    }
    return out;
  }

  /// 把所有道路收成"路面胶囊带 + 方格索引"，供路口修剪查询。
  ///
  /// 每格的边长取 4 倍最大半宽（下限 8 图纸单位）：路面带很窄，格子太大就退化
  /// 成逐线段扫描，太小则同一线段被登记进很多格、内存和建索引时间都涨。
  ///
  /// **中心线重复检测（v3.43）**：源数据里同一条路被画成两条要素时（跨瓦片
  /// 拷贝残留、属性微差导致 chain_roads 未合并），若两条中心线几乎重合，空心
  /// 双线就会把它们画成"两条贴在一起的平行线"——用户看到的"多余的线"。
  ///
  /// 实测用户 899889.dxf：11 对边线间距只有 0.004~0.38mm、沿路重叠 7~46mm；
  /// 对应到中心线就是两条几乎完全重合的折线。v3.41 靠"互相裁剪"把重复擦掉了，
  /// v3.42 停止同向裁剪后重复整段露出来 —— 所以必须在建索引之前就剔掉。
  ///
  /// **判据必须同时满足"近"和"同向"，缺一不可**：
  ///   · 近：线段两端点到某条**更长**已保留道路的距离 < [tol]；
  ///   · 同向：本线段方向与该最近线段方向 cos > 0.9。
  /// 只判"近"会误删 T 型接头的连接短段（两端都落在主路上、但方向垂直），
  /// 那是路网连通性的一部分，删掉反而制造断口。实测只判"近"时 224 条里
  /// 误删 38 条（全是 2 点垂直短段）；加同向判据后只剩真正的共线重复。
  ///
  /// [tol] 取 0.6 图纸单位（=0.6mm 纸面）：实测重复对间距 ≤0.38mm，
  /// 而真实的分离式车行道（上下行）在 1:3000 下间距 ≥2mm，不会被误并。
  static Set<int> _dedupeRoads(List<_RoadBand> bands) {
    if (bands.length < 2) return const <int>{};
    const tol = 0.6;
    final dropped = <int>{};

    // 按总长降序（长路优先保留，短的重叠段才被剔除）
    final order = List<int>.generate(bands.length, (i) => i);
    final lens = <int, double>{};
    for (var i = 0; i < bands.length; i++) {
      var L = 0.0;
      final p = bands[i].pts;
      for (var k = 1; k < p.length; k++) {
        final dx = p[k][0] - p[k - 1][0], dy = p[k][1] - p[k - 1][1];
        L += math.sqrt(dx * dx + dy * dy);
      }
      lens[i] = L;
    }
    order.sort((a, b) => lens[b]!.compareTo(lens[a]!));

    // 已保留道路的线段网格（cell = 2 图纸单位，约为容差的 3 倍）。
    // 每段带上所属道路的半宽，供"路面带重叠"判据用（v3.51）。
    const cell = 2.0;
    final grid = <int, List<List<double>>>{};
    int gkey(int gx, int gy) => gx * 73856093 ^ gy * 19349663;
    void addSegs(List<List<double>> pts, double halfW) {
      for (var k = 1; k < pts.length; k++) {
        final a = pts[k - 1], b = pts[k];
        final gx0 = (math.min(a[0], b[0]) / cell).floor();
        final gx1 = (math.max(a[0], b[0]) / cell).floor();
        final gy0 = (math.min(a[1], b[1]) / cell).floor();
        final gy1 = (math.max(a[1], b[1]) / cell).floor();
        for (var gx = gx0; gx <= gx1; gx++) {
          for (var gy = gy0; gy <= gy1; gy++) {
            (grid[gkey(gx, gy)] ??= <List<double>>[])
                .add([a[0], a[1], b[0], b[1], halfW]);
          }
        }
      }
    }

    /// 返回点 [px],[py] 到"最近已保留线段"的距离；同时把该线段方向
    /// 写进 [outDir]、所属道路半宽写进 [outHalf]。
    double nearestSeg(
        double px, double py, List<double> outDir, List<double> outHalf) {
      final gx = (px / cell).floor(), gy = (py / cell).floor();
      var best = double.infinity;
      for (var ox = -1; ox <= 1; ox++) {
        for (var oy = -1; oy <= 1; oy++) {
          final list = grid[gkey(gx + ox, gy + oy)];
          if (list == null) continue;
          for (final sg in list) {
            final ax = sg[0], ay = sg[1], bx = sg[2], by = sg[3];
            final dx = bx - ax, dy = by - ay;
            final l2 = dx * dx + dy * dy;
            double d;
            if (l2 < 1e-18) {
              d = math.sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay));
            } else {
              var t = ((px - ax) * dx + (py - ay) * dy) / l2;
              if (t < 0) {
                t = 0;
              } else if (t > 1) {
                t = 1;
              }
              final qx = ax + t * dx, qy = ay + t * dy;
              d = math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy));
            }
            if (d < best) {
              best = d;
              outHalf[0] = sg[4];
              final l = math.sqrt(l2);
              if (l > 1e-12) {
                outDir[0] = dx / l;
                outDir[1] = dy / l;
              } else {
                outDir[0] = 0;
                outDir[1] = 0;
              }
            }
          }
        }
      }
      return best;
    }

    for (final bi in order) {
      final pts = bands[bi].pts;
      if (pts.length < 2) continue;
      // 逐**线段**判定：两端都贴近某条已保留道路，且与最近线段同向
      var dup = 0;
      final dir = <double>[0, 0];
      final nearHalf = <double>[0];
      for (var k = 1; k < pts.length; k++) {
        final a = pts[k - 1], b = pts[k];
        final sdx = b[0] - a[0], sdy = b[1] - a[1];
        final sl = math.sqrt(sdx * sdx + sdy * sdy);
        if (sl < 1e-12) continue;
        // v3.45：**三点采样判定**（起点/中点/末点，命中 ≥2 且同向）。
        // 旧版要求"两端都在 tol 内"，短段一端略微探出长段末端时会被漏掉：
        // 实测用户 DXF 里 road1（3.67 单位）90% 压在 road3（28.35 单位）上，
        // 末点超出 1.08 > tol 0.6 就整段留下，图上就是一段多余的平行线。
        // 改三点后这种"大部分重叠、末端探头"的段能被正确剔除；
        // 而 T 型接头的连接段（一端在主路、中点已离开、另一端在支路）
        // 只有 1/3 命中，不会被误删。
        //
        // v3.51：命中距离从固定 tol 放宽到"路面带重叠"判据：
        // d ≤ max(tol, (本带半宽 + 对方半宽) × 0.7)。双源同一条路
        // 中心线可偏 3~5 图纸单位（4444.dxf 主干道两带中心距约
        // 3.4~4.5 单位），固定 0.6 压不住、画出四条边线；而双向
        // 分隔的双幅路两中心线距 = 两半宽 + 中央分隔带 > 半宽和，
        // 0.7 倍半宽和够不着，不会误删真双幅。
        //
        // v3.52：系数 0.7 → 1.0。6666666.dxf 实测双源带中心距
        // 3.1~5.5 单位（9~16m），0.7×半宽和（trunk+primary =
        // 4.15×0.7 ≈ 2.9 单位）仍够不着；1.0 时 = 4.15 单位，
        // 配合 basemap 两级去重兜住漏网的。真双幅路中心距
        // 19~20m（6.3~6.7 单位）> 1.0×半宽和，不会误并。
        var hit = 0;
        var cosSum = 0.0;
        var cosN = 0;
        for (final t in const [0.0, 0.5, 1.0]) {
          final px = a[0] + sdx * t, py = a[1] + sdy * t;
          final d = nearestSeg(px, py, dir, nearHalf);
          final hitTol =
              math.max(tol, (bands[bi].halfW + nearHalf[0]) * 1.0);
          if (d > hitTol) continue;
          var c = (sdx * dir[0] + sdy * dir[1]) / sl;
          if (c < 0) c = -c; // 反向折线
          cosSum += c;
          cosN++;
          hit++;
        }
        if (hit < 2) continue;
        if (cosN == 0) continue;
        if (cosSum / cosN < 0.9) continue;
        dup++;
      }
      final segCount = pts.length - 1;
      if (segCount >= 1 && dup >= (segCount * 0.85).ceil()) {
        dropped.add(bands[bi].idx);
        continue;
      }
      addSegs(pts, bands[bi].halfW);
    }
    return dropped;
  }

  /// **近重合边线合并（v3.53，DXF 阶段兜底）**。
  ///
  /// basemap 两级去重 + 中心线去重 [_dedupeRoads] 都在"带"
  /// 层面判重；98989/7777.dxf 实测仍有间距 0.22~2.0 单位的
  /// 近重合平行边线残留——同一条路双源各画一遍、带层面偏移
  /// 恰好卡在阈值外时，两条带的内侧边线就贴在一起。边线层
  /// 再兜一道：边线段与已保留边线段**平行**（|cos| ≥ 0.9）、
  /// **间距 < 0.5 单位**、**投影重叠 > 50%**（较短段）记为
  /// 重复段；一条边线 ≥85% 段重复则整条丢弃（口径仿
  /// [_dedupeRoads] 的整带丢弃，长边优先保留）。正常双边
  /// 间距 = 2×半宽 ≥ 1.0 单位（最窄 other 级 0.5×2），
  /// 0.5 阈值够不着，不会误删真双边。
  static List<List<List<double>>> _dedupeEdgeLines(
    List<List<List<double>>> edges,
  ) {
    if (edges.length < 2) return edges;
    const maxGap = 0.5;
    const cell = 2.0;

    double lenOf(List<List<double>> p) {
      var L = 0.0;
      for (var k = 1; k < p.length; k++) {
        final dx = p[k][0] - p[k - 1][0], dy = p[k][1] - p[k - 1][1];
        L += math.sqrt(dx * dx + dy * dy);
      }
      return L;
    }

    // 按总长降序（长边优先保留，短的重复边才被剔除）
    final order = List<int>.generate(edges.length, (i) => i);
    final lens = [for (final e in edges) lenOf(e)];
    order.sort((a, b) => lens[b].compareTo(lens[a]));

    // 已保留边线段网格：[ax, ay, bx, by, len, stamp]，按包围盒
    // 外扩 maxGap 登记。stamp 为查询序号，同一段在多格重复出现
    // 时靠它去重（免每段分配 Set，密集区省内存也省时间）。
    // 长段先切成 ≤16 单位的小段再登记：整段按包围盒登记对
    // 斜长段是 O(盒面积)（290 单位斜段 ≈ 2 万格），切小后
    // 每段至多 ~81 格；小段与原段共线同向，判重口径不变
    // （投影重叠按小段算，只会更保守地命中，不会漏判整段
    // 重合——候选段的每个小段都会与保留小段比对）。
    final grid = <int, List<List<double>>>{};
    int gkey(int gx, int gy) => gx * 73856093 ^ gy * 19349663;
    void addSegs(List<List<double>> pts) {
      for (var k = 1; k < pts.length; k++) {
        final a = pts[k - 1], b = pts[k];
        final ex = b[0] - a[0], ey = b[1] - a[1];
        final el = math.sqrt(ex * ex + ey * ey);
        final pieces = el > 16 ? (el / 16).ceil() : 1;
        for (var pi = 0; pi < pieces; pi++) {
          final t0 = pi / pieces, t1 = (pi + 1) / pieces;
          final ax = a[0] + ex * t0, ay = a[1] + ey * t0;
          final bx = a[0] + ex * t1, by = a[1] + ey * t1;
          final gx0 = ((math.min(ax, bx) - maxGap) / cell).floor();
          final gx1 = ((math.max(ax, bx) + maxGap) / cell).floor();
          final gy0 = ((math.min(ay, by) - maxGap) / cell).floor();
          final gy1 = ((math.max(ay, by) + maxGap) / cell).floor();
          final seg = <double>[ax, ay, bx, by, el / pieces, 0];
          for (var gx = gx0; gx <= gx1; gx++) {
            for (var gy = gy0; gy <= gy1; gy++) {
              (grid[gkey(gx, gy)] ??= <List<double>>[]).add(seg);
            }
          }
        }
      }
    }

    var queryStamp = 0;

    /// 候选段 AB 是否与某条已保留段近重合（平行 + 间距 + 投影重叠）。
    bool segDup(List<double> a, List<double> b) {
      final sdx = b[0] - a[0], sdy = b[1] - a[1];
      final sl = math.sqrt(sdx * sdx + sdy * sdy);
      if (sl < 1e-12) return false;
      final ux = sdx / sl, uy = sdy / sl;
      final smx = (a[0] + b[0]) / 2, smy = (a[1] + b[1]) / 2;
      final minX = math.min(a[0], b[0]) - maxGap;
      final maxX = math.max(a[0], b[0]) + maxGap;
      final minY = math.min(a[1], b[1]) - maxGap;
      final maxY = math.max(a[1], b[1]) + maxGap;
      final gx0 = (minX / cell).floor();
      final gx1 = (maxX / cell).floor();
      final gy0 = (minY / cell).floor();
      final gy1 = (maxY / cell).floor();
      queryStamp++;
      for (var gx = gx0; gx <= gx1; gx++) {
        for (var gy = gy0; gy <= gy1; gy++) {
          final list = grid[gkey(gx, gy)];
          if (list == null) continue;
          for (final sg in list) {
            if (sg[5] == queryStamp) continue;
            sg[5] = queryStamp.toDouble();
            final cx = sg[0], cy = sg[1], dx2 = sg[2], dy2 = sg[3];
            // 包围盒粗筛：与候选段外扩盒不交的段直接跳过
            if (math.max(cx, dx2) < minX ||
                math.min(cx, dx2) > maxX ||
                math.max(cy, dy2) < minY ||
                math.min(cy, dy2) > maxY) {
              continue;
            }
            final el = sg[4];
            if (el < 1e-12) continue;
            final ex = dx2 - cx, ey = dy2 - cy;
            // 平行判据
            final cos = (ux * ex + uy * ey).abs() / el;
            if (cos < 0.9) continue;
            // 间距：两段中点到对方直线的垂距都 < maxGap
            final tmx = (cx + dx2) / 2, tmy = (cy + dy2) / 2;
            final d1 = ((tmx - smx) * uy - (tmy - smy) * ux).abs();
            if (d1 >= maxGap) continue;
            final vx = ex / el, vy = ey / el;
            final d2 = ((smx - tmx) * vy - (smy - tmy) * vx).abs();
            if (d2 >= maxGap) continue;
            // 投影重叠：对方端点投影到本段轴上，与 [0, sl] 的交集
            final p0 = (cx - a[0]) * ux + (cy - a[1]) * uy;
            final p1 = (dx2 - a[0]) * ux + (dy2 - a[1]) * uy;
            final lo = math.max(0.0, math.min(p0, p1));
            final hi = math.min(sl, math.max(p0, p1));
            if (hi - lo > 0.5 * math.min(sl, el)) return true;
          }
        }
      }
      return false;
    }

    // 候选边同样切 ≤16 单位小段逐段判重：整段判重时一个
    // 290 单位的长直段只要有一小截贴上保留边就会整段算
    // 重复（投影重叠按较短段算），会误杀大部分独一无二的
    // 长边；切小后按小段计数 ≈ 按长度加权，85% 口径不变。
    final dropped = <int>{};
    for (final i in order) {
      final e = edges[i];
      if (e.length < 2) continue;
      var dup = 0;
      var pieceCount = 0;
      for (var k = 1; k < e.length; k++) {
        final a = e[k - 1], b = e[k];
        final ex = b[0] - a[0], ey = b[1] - a[1];
        final el = math.sqrt(ex * ex + ey * ey);
        final pieces = el > 16 ? (el / 16).ceil() : 1;
        for (var pi = 0; pi < pieces; pi++) {
          pieceCount++;
          final t0 = pi / pieces, t1 = (pi + 1) / pieces;
          if (segDup(
            [a[0] + ex * t0, a[1] + ey * t0],
            [a[0] + ex * t1, a[1] + ey * t1],
          )) {
            dup++;
          }
        }
      }
      if (pieceCount >= 1 && dup >= (pieceCount * 0.85).ceil()) {
        dropped.add(i);
        continue;
      }
      addSegs(e);
    }
    if (dropped.isEmpty) return edges;
    return [
      for (var i = 0; i < edges.length; i++)
        if (!dropped.contains(i)) edges[i],
    ];
  }

  /// **平行线束内侧边线抑制**。
  ///
  /// 55555.dxf 实测：斜向主路+辅路+匝道 3 条中心线间距约
  /// 6 图纸单位，各自双边线（边线对间距 3.0）形成等距线束，
  /// 看着不像道路。判据：一条边线沿线多数采样点**两侧**都有
  /// 距离 0.8~3.6 单位的平行边线（方向夹角 cos>0.94、投影覆盖
  /// 采样点），即为线束内侧线，整条抑制；最外侧两条只有单侧
  /// 邻居，保留成单幅道路。单条道路的两条边线互为单侧邻居，
  /// 不受影响；真平行路间距大同样保留；双幅 trunk 内侧边线一侧邻居
  /// 距 4.5（自身路宽），不在阈值内，不误抑制（v352/v353 锁）。
  /// 阈值 3.6 = 实测线束间距 3.0 留 20% 错位余量。
  static List<List<List<double>>> _suppressInnerParallelEdges(
    List<List<List<double>>> edges,
  ) {
    if (edges.length < 4) return edges;
    const maxDist = 3.6;
    const minDist = 0.8;
    const cell = 5.0;
    // 全部边线切 ≤8 单位小段登记网格：[ax,ay,bx,by,edgeIdx]
    final grid = <int, List<List<double>>>{};
    int gkey(int gx, int gy) => gx * 73856093 ^ gy * 19349663;
    for (var ei = 0; ei < edges.length; ei++) {
      final e = edges[ei];
      for (var k = 1; k < e.length; k++) {
        final a = e[k - 1], b = e[k];
        final ex = b[0] - a[0], ey = b[1] - a[1];
        final el = math.sqrt(ex * ex + ey * ey);
        if (el < 1e-9) continue;
        final pieces = el > 8 ? (el / 8).ceil() : 1;
        for (var pi = 0; pi < pieces; pi++) {
          final t0 = pi / pieces, t1 = (pi + 1) / pieces;
          final ax = a[0] + ex * t0, ay = a[1] + ey * t0;
          final bx = a[0] + ex * t1, by = a[1] + ey * t1;
          final seg = <double>[ax, ay, bx, by, ei.toDouble()];
          final gx0 = ((math.min(ax, bx) - maxDist) / cell).floor();
          final gx1 = ((math.max(ax, bx) + maxDist) / cell).floor();
          final gy0 = ((math.min(ay, by) - maxDist) / cell).floor();
          final gy1 = ((math.max(ay, by) + maxDist) / cell).floor();
          for (var gx = gx0; gx <= gx1; gx++) {
            for (var gy = gy0; gy <= gy1; gy++) {
              (grid[gkey(gx, gy)] ??= <List<double>>[]).add(seg);
            }
          }
        }
      }
    }

    final dropped = <int>{};
    for (var ei = 0; ei < edges.length; ei++) {
      final e = edges[ei];
      var samples = 0, bothSides = 0;
      for (var k = 1; k < e.length; k++) {
        final a = e[k - 1], b = e[k];
        final ex = b[0] - a[0], ey = b[1] - a[1];
        final el = math.sqrt(ex * ex + ey * ey);
        if (el < 1e-9) continue;
        final ux = ex / el, uy = ey / el;
        final n = math.max(1, (el / 4).ceil());
        for (var si = 0; si < n; si++) {
          final t = (si + 0.5) / n;
          final px = a[0] + ex * t, py = a[1] + ey * t;
          samples++;
          var hasPos = false, hasNeg = false;
          final list = grid[gkey((px / cell).floor(), (py / cell).floor())];
          if (list == null) continue;
          for (final sg in list) {
            if (sg[4].toInt() == ei) continue;
            final sx = sg[2] - sg[0], sy = sg[3] - sg[1];
            final sl = math.sqrt(sx * sx + sy * sy);
            if (sl < 1e-9) continue;
            if ((ux * sx + uy * sy).abs() / sl < 0.94) continue;
            // 采样点到邻段的投影须落在段内（重叠覆盖）
            final proj = (px - sg[0]) * sx / sl + (py - sg[1]) * sy / sl;
            if (proj < -1 || proj > sl + 1) continue;
            final signed = (px - sg[0]) * (-uy) + (py - sg[1]) * ux;
            // signed 为采样点相对邻段的侧向偏移（本段法向系）
            if (signed.abs() < minDist || signed.abs() > maxDist) continue;
            if (signed > 0) {
              hasNeg = true;
            } else {
              hasPos = true;
            }
            if (hasPos && hasNeg) break;
          }
          if (hasPos && hasNeg) bothSides++;
        }
      }
      if (samples >= 3 && bothSides >= samples * 0.6) dropped.add(ei);
    }
    if (dropped.isEmpty) return edges;
    return [
      for (var i = 0; i < edges.length; i++)
        if (!dropped.contains(i)) edges[i],
    ];
  }

  /// **道路边线清理（889898989898.dxf 实测驱动）**。
  ///
  /// 该文件 215 条 DaoLuBian：交叉 24 处、短碎段（<8 单位）34 条、
  /// 尖刺回折 6 处，中部主路双源中心线错位约 6~7.5 单位，两幅
  /// 边线交错成束（线距 3~6 单位），既有内侧抑制（两侧 0.8~3.6）
  /// 够不着。清理分五步（回放该文件：215→192 条、交叉 24→0、
  /// 碎段 34→24、顶点 2567→1759）：
  /// 1. 去尖刺（回折角 cos<-0.8 且短边 <6 的顶点）+ 折线简化
  ///    （DP 容差 0.06，去锯齿不改形）；
  /// 2. 近距平行去重：≥75% 长度与平行异边线间距 <0.45 且总长
  ///    <60 的边线整条丢弃（双源错位同边；自定义窄路宽 0.5 的
  ///    真双边间距 0.5，够不着，v332 锁）；
  /// 3. 线束折叠：采样点 ≥55% 两侧 0.8~7.0 内都有平行邻居、
  ///    异邻居 ≥3 条、总长 ≥15 的内侧线整条抑制，只留最外侧
  ///    成单幅。**双幅路保护**：最近平行邻居中位间距 <2.6
  ///    （中央分隔带两侧内边线距约 2.0）不折叠；中心距 40m 的
  ///    真平行路边线间距远超 7.0，不受影响；弯曲边线保护：
  ///    端到端直度（弦长/总长）<0.75 不折叠（环岛外圈实测会被
  ///    误折，直度约 0.5~0.7）；
  /// 4. 交叉残线裁剪：边线穿过异边线后尾巴 <5 时裁到交点
  ///    （转角过冲/穿路口残线，回放交叉 24→0）；
  /// 5. 碎段清理：总长 <8 且两端都悬空（>1.2）、或 <3.5 且
  ///    一端悬空的碎段丢弃；两端接上其它边线的短连接段保留。
  /// 2~5 步跑两轮（删线后邻居关系变化，第二轮收尾）。
  static List<List<List<double>>> _cleanRoadEdges(
    List<List<List<double>>> edgesIn,
  ) {
    if (edgesIn.length < 2) return edgesIn;

    double lenOf(List<List<double>> p) {
      var L = 0.0;
      for (var k = 1; k < p.length; k++) {
        final dx = p[k][0] - p[k - 1][0], dy = p[k][1] - p[k - 1][1];
        L += math.sqrt(dx * dx + dy * dy);
      }
      return L;
    }

    List<List<double>> despike(List<List<double>> pIn) {
      final p = [...pIn];
      var changed = true;
      while (changed && p.length >= 3) {
        changed = false;
        for (var k = 1; k < p.length - 1; k++) {
          final v1x = p[k][0] - p[k - 1][0], v1y = p[k][1] - p[k - 1][1];
          final v2x = p[k + 1][0] - p[k][0], v2y = p[k + 1][1] - p[k][1];
          final l1 = math.sqrt(v1x * v1x + v1y * v1y);
          final l2 = math.sqrt(v2x * v2x + v2y * v2y);
          if (l1 < 0.2 || l2 < 0.2) continue;
          final cos = (v1x * v2x + v1y * v2y) / (l1 * l2);
          if (cos < -0.8 && math.min(l1, l2) < 6) {
            p.removeAt(k);
            changed = true;
            break;
          }
        }
      }
      return p;
    }

    var edges = <List<List<double>>>[
      for (final e in edgesIn)
        if (e.length >= 2) _simplifyPath(despike(e), 0.06),
    ].where((e) => e.length >= 2 && lenOf(e) >= 0.8).toList();

    const cell = 8.0;
    int gkey(int gx, int gy) => gx * 73856093 ^ gy * 19349663;

    // 全部边线切 ≤8 单位小段登记网格：[ax,ay,bx,by,edgeIdx,stamp]
    Map<int, List<List<double>>> buildGrid(List<List<List<double>>> es) {
      final grid = <int, List<List<double>>>{};
      for (var ei = 0; ei < es.length; ei++) {
        final e = es[ei];
        for (var k = 1; k < e.length; k++) {
          final a = e[k - 1], b = e[k];
          final ex = b[0] - a[0], ey = b[1] - a[1];
          final el = math.sqrt(ex * ex + ey * ey);
          if (el < 1e-9) continue;
          final pieces = el > 8 ? (el / 8).ceil() : 1;
          for (var pi = 0; pi < pieces; pi++) {
            final t0 = pi / pieces, t1 = (pi + 1) / pieces;
            final ax = a[0] + ex * t0, ay = a[1] + ey * t0;
            final bx = a[0] + ex * t1, by = a[1] + ey * t1;
            final seg = <double>[ax, ay, bx, by, ei.toDouble(), 0];
            final gx0 = (math.min(ax, bx) / cell).floor();
            final gx1 = (math.max(ax, bx) / cell).floor();
            final gy0 = (math.min(ay, by) / cell).floor();
            final gy1 = (math.max(ay, by) / cell).floor();
            for (var gx = gx0; gx <= gx1; gx++) {
              for (var gy = gy0; gy <= gy1; gy++) {
                (grid[gkey(gx, gy)] ??= <List<double>>[]).add(seg);
              }
            }
          }
        }
      }
      return grid;
    }

    var stamp = 0;
    List<List<double>> nearSegs(
        Map<int, List<List<double>>> grid, double x, double y, int selfIdx) {
      final gx = (x / cell).floor(), gy = (y / cell).floor();
      final out = <List<double>>[];
      stamp++;
      for (var ox = -1; ox <= 1; ox++) {
        for (var oy = -1; oy <= 1; oy++) {
          final list = grid[gkey(gx + ox, gy + oy)];
          if (list == null) continue;
          for (final sg in list) {
            if (sg[4].toInt() == selfIdx) continue;
            if (sg[5] == stamp) continue;
            sg[5] = stamp.toDouble();
            out.add(sg);
          }
        }
      }
      return out;
    }

    double distToSeg(double px, double py, List<double> sg) {
      final dx = sg[2] - sg[0], dy = sg[3] - sg[1];
      final l2 = dx * dx + dy * dy;
      var t = 0.0;
      if (l2 > 1e-18) {
        t = ((px - sg[0]) * dx + (py - sg[1]) * dy) / l2;
        if (t < 0) t = 0;
        if (t > 1) t = 1;
      }
      final qx = sg[0] + t * dx, qy = sg[1] + t * dy;
      return math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy));
    }

    double endDist(Map<int, List<List<double>>> grid, int selfIdx,
        List<double> e) {
      var best = double.infinity;
      for (final sg in nearSegs(grid, e[0], e[1], selfIdx)) {
        final d = distToSeg(e[0], e[1], sg);
        if (d < best) best = d;
      }
      return best;
    }

    for (var round = 0; round < 2; round++) {
      if (edges.length < 2) break;
      final grid = buildGrid(edges);
      final kept = <List<List<double>>>[];
      for (var ei = 0; ei < edges.length; ei++) {
        final e = edges[ei];
        final totalLen = lenOf(e);
        var tot = 0.0, both = 0.0, both7 = 0.0, near = 0.0;
        final neigh = <int>{};
        final nearest = <double>[];
        for (var k = 1; k < e.length; k++) {
          final a = e[k - 1], b = e[k];
          final ex = b[0] - a[0], ey = b[1] - a[1];
          final el = math.sqrt(ex * ex + ey * ey);
          if (el < 1e-9) continue;
          final ux = ex / el, uy = ey / el;
          final n = math.max(1, (el / 3).floor());
          final w = el / n;
          for (var si = 0; si < n; si++) {
            final t = (si + 0.5) / n;
            final px = a[0] + ex * t, py = a[1] + ey * t;
            tot += w;
            var pos = false, neg = false, pos7 = false, neg7 = false;
            var nr = false;
            var nd = double.infinity;
            for (final sg in nearSegs(grid, px, py, ei)) {
              final sx = sg[2] - sg[0], sy = sg[3] - sg[1];
              final sl = math.sqrt(sx * sx + sy * sy);
              if (sl < 0.3) continue;
              if ((ux * sx + uy * sy).abs() / sl < 0.94) continue;
              final proj = (px - sg[0]) * sx / sl + (py - sg[1]) * sy / sl;
              if (proj < -1 || proj > sl + 1) continue;
              final signed = (px - sg[0]) * (-uy) + (py - sg[1]) * ux;
              final d = signed.abs();
              if (d < 0.45) nr = true;
              if (d >= 0.3 && d < nd) nd = d;
              if (d >= 0.8 && d <= 3.6) {
                if (signed > 0) {
                  pos = true;
                } else {
                  neg = true;
                }
              }
              if (d >= 0.8 && d <= 7.0) {
                neigh.add(sg[4].toInt());
                if (signed > 0) {
                  pos7 = true;
                } else {
                  neg7 = true;
                }
              }
            }
            if (pos && neg) both += w;
            if (pos7 && neg7) both7 += w;
            if (nr) near += w;
            if (nd.isFinite) nearest.add(nd);
          }
        }
        if (tot <= 0) {
          kept.add(e);
          continue;
        }
        nearest.sort();
        final ndist = nearest.isEmpty ? 99.0 : nearest[nearest.length ~/ 2];
        final straight = totalLen > 0
            ? math.sqrt((e.last[0] - e.first[0]) * (e.last[0] - e.first[0]) +
                    (e.last[1] - e.first[1]) * (e.last[1] - e.first[1])) /
                totalLen
            : 0.0;
        if (near / tot > 0.75 && totalLen < 60) continue;
        if (both / tot > 0.45 && totalLen >= 8 && straight >= 0.75) continue;
        if (both7 / tot > 0.55 &&
            neigh.length >= 3 &&
            totalLen >= 15 &&
            ndist >= 2.6 &&
            straight >= 0.75) {
          continue;
        }
        kept.add(e);
      }
      edges = kept;

      // —— 交叉残线裁剪 ——
      final grid2 = buildGrid(edges);
      final trimmed = <List<List<double>>>[];
      for (var ei = 0; ei < edges.length; ei++) {
        final e = edges[ei];
        final totalLen = lenOf(e);
        if (totalLen < 4) {
          trimmed.add(e);
          continue;
        }
        final crosses = <List<double>>[]; // [弧长位置, x, y]
        var acc = 0.0;
        for (var k = 1; k < e.length; k++) {
          final a = e[k - 1], b = e[k];
          final rx = b[0] - a[0], ry = b[1] - a[1];
          final rl = math.sqrt(rx * rx + ry * ry);
          if (rl < 1e-9) continue;
          final midX = (a[0] + b[0]) / 2, midY = (a[1] + b[1]) / 2;
          for (final sg in nearSegs(grid2, midX, midY, ei)) {
            final sx = sg[2] - sg[0], sy = sg[3] - sg[1];
            final den = rx * sy - ry * sx;
            if (den.abs() < 1e-12) continue;
            final t = ((sg[0] - a[0]) * sy - (sg[1] - a[1]) * sx) / den;
            final u = ((sg[0] - a[0]) * ry - (sg[1] - a[1]) * rx) / den;
            if (t > 0.001 && t < 0.999 && u > 0.001 && u < 0.999) {
              crosses.add([acc + t * rl, a[0] + t * rx, a[1] + t * ry]);
            }
          }
          acc += rl;
        }
        if (crosses.isEmpty) {
          trimmed.add(e);
          continue;
        }
        crosses.sort((x, y) => x[0].compareTo(y[0]));
        var lo = 0.0, hi = totalLen;
        List<double> loPt = e.first, hiPt = e.last;
        if (crosses.first[0] < 5) {
          lo = crosses.first[0];
          loPt = [crosses.first[1], crosses.first[2]];
        }
        if (totalLen - crosses.last[0] < 5) {
          hi = crosses.last[0];
          hiPt = [crosses.last[1], crosses.last[2]];
        }
        if (lo == 0 && hi == totalLen) {
          trimmed.add(e);
          continue;
        }
        final pts = <List<double>>[loPt];
        acc = 0;
        for (var k = 1; k < e.length; k++) {
          final a = e[k - 1], b = e[k];
          final rl = math.sqrt(
              (b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
          if (acc + rl > lo && acc + rl < hi) pts.add(b);
          acc += rl;
        }
        pts.add(hiPt);
        if (pts.length >= 2 && lenOf(pts) >= 2) trimmed.add(pts);
      }
      edges = trimmed;

      // —— 碎段清理 ——
      final grid3 = buildGrid(edges);
      edges = [
        for (var ei = 0; ei < edges.length; ei++)
          if (!(lenOf(edges[ei]) < 8 &&
              ((endDist(grid3, ei, edges[ei].first) > 1.2 &&
                      endDist(grid3, ei, edges[ei].last) > 1.2) ||
                  (lenOf(edges[ei]) < 3.5 &&
                      (endDist(grid3, ei, edges[ei].first) > 1.2 ||
                          endDist(grid3, ei, edges[ei].last) > 1.2)))))
            edges[ei],
      ];
    }
    return edges;
  }

  /// **路口转角封口（v3.53，射程与错位兜底扩充）**。
  ///
  /// 缺口机制（98989.dxf 实测）：双源同一条支路北半截取新源、
  /// 南半截取老源时，主路边线被支路胶囊修剪后停在距支路边线
  /// 2~3 单位处，转角是开口的。边线端点沿自身方向延伸
  /// ≤[maxExt] 单位能碰到异边线段时，把端点延长到交点封口
  /// （只追加交点、不动原有点）；延伸段穿入建筑环则不延；
  /// 端点已贴在异边线上（已接上）或射程内无异边线（真断头）
  /// 不动。全部按延伸前的边线快照计算，不链式延伸。
  ///
  /// 射程 3.5 → 6 单位：支路中心线差几米不到主路（双源去重
  /// 删掉连接段、走廊裁剪、源数据本身未接上）时，边线缺口
  /// 常有 4~6 单位（约一条路幅），3.5 够不着、T 字口整段
  /// 开口。6 单位仍小于真断头与邻路的常见间距，且只在
  /// 延伸方向上确有异边线时才接，不会凭空造线。
  ///
  /// 错位兜底：双源支路与主路边线错开时，沿自身方向的射线
  /// 可能从异边线端点旁擦过（无交点），或主路边线被胶囊
  /// 剪出的缺口端点与支路边线不在同一条直线上。射线落空
  /// 时改连异边线上的最近点（方向须大致朝前、平行重叠的
  /// 邻路不连），把转角斜接封上，不留悬空端点。
  static List<List<List<double>>> _closeEdgeCorners(
    List<List<List<double>>> edges,
    _BuildingClip? buildingClip,
  ) {
    if (edges.length < 2) return edges;
    const maxExt = 6.0;
    const cell = 4.0;

    // 全部边线段网格：[ax, ay, bx, by, edgeIdx, stamp]
    // stamp 为查询序号，同一段在多格重复出现时靠它去重。
    // 长段切 ≤16 单位小段登记（整段包围盒登记对斜长段是
    // O(盒面积)）；小段共线同向，射线求交与贴线判据不变。
    final grid = <int, List<List<double>>>{};
    int gkey(int gx, int gy) => gx * 73856093 ^ gy * 19349663;
    for (var i = 0; i < edges.length; i++) {
      final pts = edges[i];
      for (var k = 1; k < pts.length; k++) {
        final a = pts[k - 1], b = pts[k];
        final ex = b[0] - a[0], ey = b[1] - a[1];
        final el = math.sqrt(ex * ex + ey * ey);
        final pieces = el > 16 ? (el / 16).ceil() : 1;
        for (var pi = 0; pi < pieces; pi++) {
          final t0 = pi / pieces, t1 = (pi + 1) / pieces;
          final ax = a[0] + ex * t0, ay = a[1] + ey * t0;
          final bx = a[0] + ex * t1, by = a[1] + ey * t1;
          final gx0 = (math.min(ax, bx) / cell).floor();
          final gx1 = (math.max(ax, bx) / cell).floor();
          final gy0 = (math.min(ay, by) / cell).floor();
          final gy1 = (math.max(ay, by) / cell).floor();
          final seg = <double>[ax, ay, bx, by, i.toDouble(), 0];
          for (var gx = gx0; gx <= gx1; gx++) {
            for (var gy = gy0; gy <= gy1; gy++) {
              (grid[gkey(gx, gy)] ??= <List<double>>[]).add(seg);
            }
          }
        }
      }
    }

    var queryStamp = 0;
    List<List<double>> nearSegs(List<double> pt, int selfIdx) {
      final gx = (pt[0] / cell).floor(), gy = (pt[1] / cell).floor();
      final out = <List<double>>[];
      queryStamp++;
      // 射程 6 单位 > 格边长 4：查 ±2 格才保证射程内异边线不漏。
      for (var ox = -2; ox <= 2; ox++) {
        for (var oy = -2; oy <= 2; oy++) {
          final list = grid[gkey(gx + ox, gy + oy)];
          if (list == null) continue;
          for (final sg in list) {
            if (sg[4].toInt() == selfIdx) continue;
            if (sg[5] == queryStamp) continue;
            sg[5] = queryStamp.toDouble();
            out.add(sg);
          }
        }
      }
      return out;
    }

    /// 点到线段距离的平方（免开方，密集区端点逐个查时省时）。
    double dist2ToSeg(List<double> p, List<double> sg) {
      final dx = sg[2] - sg[0], dy = sg[3] - sg[1];
      final l2 = dx * dx + dy * dy;
      var t = 0.0;
      if (l2 > 1e-18) {
        t = ((p[0] - sg[0]) * dx + (p[1] - sg[1]) * dy) / l2;
        if (t < 0) t = 0;
        if (t > 1) t = 1;
      }
      final qx = sg[0] + t * dx, qy = sg[1] + t * dy;
      return (p[0] - qx) * (p[0] - qx) + (p[1] - qy) * (p[1] - qy);
    }

    bool extBlocked(List<double> a, List<double> b) {
      final clip = buildingClip;
      if (clip == null) return false;
      final cands = clip.nearBox(
        math.min(a[0], b[0]),
        math.min(a[1], b[1]),
        math.max(a[0], b[0]),
        math.max(a[1], b[1]),
      );
      for (final ci in cands) {
        if (_segRingIntervals(a, b, clip.rings[ci]).isNotEmpty) return true;
      }
      return false;
    }

    /// 端点 [end]（相邻内点 [inner] 定外延方向）可封口到的交点；
    /// 已接上 / 射程内无异边线 / 延伸穿建筑 → null。
    List<double>? cornerFor(
        List<double> end, List<double> inner, int selfIdx) {
      final dx = end[0] - inner[0], dy = end[1] - inner[1];
      final l = math.sqrt(dx * dx + dy * dy);
      if (l < 1e-12) return null;
      final ux = dx / l, uy = dy / l;
      final cands = nearSegs(end, selfIdx);
      var bestT = double.infinity;
      List<double>? bestPt;
      // 错位兜底候选：异边线上的最近点（射线落空时用）。
      var nearD = double.infinity;
      List<double>? nearPt;
      for (final sg in cands) {
        // 包围盒粗筛：整段都在射程外（端点 ±maxExt 盒外）的跳过
        if (math.max(sg[0], sg[2]) < end[0] - maxExt ||
            math.min(sg[0], sg[2]) > end[0] + maxExt ||
            math.max(sg[1], sg[3]) < end[1] - maxExt ||
            math.min(sg[1], sg[3]) > end[1] + maxExt) {
          continue;
        }
        // 端点已贴在异边线上（已接上）→ 不动，免得穿过路口去够远边。
        // 阈值只留浮点量级（0.02）：0.02~0.5 的微缺口改走下方
        // 最近点吸附连上，不留转角小断口。
        if (dist2ToSeg(end, sg) < 0.0004) return null;
        final ex = sg[2] - sg[0], ey = sg[3] - sg[1];
        final el = math.sqrt(ex * ex + ey * ey);
        // —— 最近点候选（错位兜底）——
        if (el > 1e-12) {
          var sNear = ((end[0] - sg[0]) * ex + (end[1] - sg[1]) * ey) /
              (el * el);
          if (sNear < 0) sNear = 0;
          if (sNear > 1) sNear = 1;
          final qx = sg[0] + ex * sNear, qy = sg[1] + ey * sNear;
          final vx2 = qx - end[0], vy2 = qy - end[1];
          final d = math.sqrt(vx2 * vx2 + vy2 * vy2);
          if (d > 0.02 && d <= maxExt && d < nearD) {
            // 方向须大致朝前（不回头连身后的线）；
            // 与异边线近乎平行且投影落在段中部 = 并行邻路，
            // 横连过去是错的，只许连其端部（沿路缺口/转角）。
            final cosFwd = (ux * vx2 + uy * vy2) / d;
            final cosPar = (ux * ex + uy * ey).abs() / el;
            final midParallel =
                cosPar > 0.9 && sNear > 0.15 && sNear < 0.85;
            if (cosFwd >= 0.3 && !midParallel) {
              nearD = d;
              nearPt = [qx, qy];
            }
          }
        }
        final den = ux * ey - uy * ex;
        if (den.abs() < 1e-12) continue; // 平行，无交点
        final vx = sg[0] - end[0], vy = sg[1] - end[1];
        final t = (vx * ey - vy * ex) / den;
        final s = (vx * uy - vy * ux) / den;
        if (t > 0.05 && t <= maxExt && s >= 0 && s <= 1 && t < bestT) {
          bestT = t;
          bestPt = [end[0] + ux * t, end[1] + uy * t];
        }
      }
      // 微距（≤0.5）内有异边线最近点时优先吸附它：斜交路口
      // 边线端点常与转角只差几厘米，沿自身射线却可能从转角
      // 旁擦过、直穿路口内部连到对边（合成 45° 斜交实测）。
      // 其余情况射线交点优先（沿自身方向直延，转角最规整），
      // 落空才用最近点斜接（错位封口）。
      final pt = (nearPt != null && nearD <= 0.5)
          ? nearPt
          : (bestPt ?? nearPt);
      if (pt == null) return null;
      if (extBlocked(end, pt)) return null;
      return pt;
    }

    final out = <List<List<double>>>[];
    for (var i = 0; i < edges.length; i++) {
      final e = edges[i];
      if (e.length < 2) {
        out.add(e);
        continue;
      }
      final extS = cornerFor(e.first, e[1], i);
      final extE = cornerFor(e.last, e[e.length - 2], i);
      if (extS == null && extE == null) {
        out.add(e);
        continue;
      }
      out.add([
        ?extS,
        ...e,
        ?extE,
      ]);
    }
    return out;
  }

  /// **路口轮廓连链 + 转角倒圆**。
  ///
  /// 裁剪/封口后的边线在路口转角处是几条端点相接的独立折线，
  /// 转角是生硬尖角，与手绘道路轮廓（并集边界、转角自然衔接）
  /// 差一截。这里把端点相接（≤0.06 单位）的边线连成连续轮廓
  /// 链，再对链上转角做小圆弧倒角（二次贝塞尔采样，修剪量
  /// ≤1.1 单位）：T/十字/斜交路口的四个转角和道路弯折处都
  /// 圆顺过渡。急性内角（转向 >135°，如 Y 形路口内侧尖角）
  /// 保持尖角——那是并集轮廓的真实形态，倒圆反而造假。
  /// 度数 ≠2 的接点（丁字中点、真断头贴线）不连链、不动。
  static List<List<List<double>>> _joinAndFilletEdges(
    List<List<List<double>>> edges,
  ) {
    if (edges.length < 2) return edges;
    const joinTol = 0.06;

    final work = edges;
    int gkey(int gx, int gy) => gx * 73856093 ^ gy * 19349663;

    // —— 1) 端点聚类（≤joinTol 视为同一接点）——
    final parent = List<int>.generate(work.length * 2, (i) => i);
    int find(int x) {
      while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    }

    List<double> endPt(int id) =>
        id.isEven ? work[id ~/ 2].first : work[id ~/ 2].last;
    final endGrid = <int, List<int>>{};
    const ecell = 0.5;
    for (var id = 0; id < work.length * 2; id++) {
      final p = endPt(id);
      final gx = (p[0] / ecell).floor(), gy = (p[1] / ecell).floor();
      for (var ox = -1; ox <= 1; ox++) {
        for (var oy = -1; oy <= 1; oy++) {
          final list = endGrid[gkey(gx + ox, gy + oy)];
          if (list == null) continue;
          for (final other in list) {
            if (other ~/ 2 == id ~/ 2) continue;
            final q = endPt(other);
            final dx = p[0] - q[0], dy = p[1] - q[1];
            if (dx * dx + dy * dy <= joinTol * joinTol) {
              final ra = find(id), rb = find(other);
              if (ra != rb) parent[ra] = rb;
            }
          }
        }
      }
      (endGrid[gkey(gx, gy)] ??= []).add(id);
    }
    final degree = <int, int>{};
    for (var id = 0; id < work.length * 2; id++) {
      final r = find(id);
      degree[r] = (degree[r] ?? 0) + 1;
    }
    // 接点 → 相连的端点 id 列表
    final nodeEnds = <int, List<int>>{};
    for (var id = 0; id < work.length * 2; id++) {
      (nodeEnds[find(id)] ??= []).add(id);
    }

    // —— 2) 沿度数 2 接点连链 ——
    final used = List<bool>.filled(work.length, false);
    final chains = <List<List<double>>>[];

    List<List<double>> oriented(int edgeIdx, bool forward) {
      final e = work[edgeIdx];
      return forward ? e : e.reversed.toList();
    }

    void walk(int startEdge, bool startForward) {
      final chain = <List<double>>[...oriented(startEdge, startForward)];
      used[startEdge] = true;
      var curEndId = startForward ? startEdge * 2 + 1 : startEdge * 2;
      while (true) {
        final node = find(curEndId);
        if ((degree[node] ?? 0) != 2) break;
        final others = nodeEnds[node]!
            .where((id) => id != curEndId && !used[id ~/ 2])
            .toList();
        if (others.isEmpty) break;
        final nextId = others.first;
        final nextEdge = nextId ~/ 2;
        final forward = nextId.isEven;
        final pts = oriented(nextEdge, forward);
        // 跳过与链尾几乎重合的首点
        var skip = 0;
        final tail = chain.last;
        if ((pts.first[0] - tail[0]).abs() <= joinTol &&
            (pts.first[1] - tail[1]).abs() <= joinTol) {
          skip = 1;
        }
        chain.addAll(pts.skip(skip));
        used[nextEdge] = true;
        curEndId = forward ? nextEdge * 2 + 1 : nextEdge * 2;
        if (nextEdge == startEdge) break;
      }
      chains.add(chain);
    }

    // 先从非度数2接点出发（链的真端点），再处理纯环
    for (var i = 0; i < work.length; i++) {
      if (used[i]) continue;
      final dStart = degree[find(i * 2)] ?? 0;
      final dEnd = degree[find(i * 2 + 1)] ?? 0;
      if (dStart != 2) {
        walk(i, true);
      } else if (dEnd != 2) {
        walk(i, false);
      }
    }
    for (var i = 0; i < work.length; i++) {
      if (!used[i]) walk(i, true);
    }

    // —— 3) 转角倒圆 ——
    return [for (final c in chains) _filletChain(c)];
  }

  /// 对折线内顶点做小圆弧倒角（二次贝塞尔，控制点=原顶点）。
  /// 相邻段太短（<2.2）或转向太小/太急（<12° 或 >135°）不动。
  static List<List<double>> _filletChain(List<List<double>> pts) {
    if (pts.length < 3) return pts;
    final out = <List<double>>[pts.first];
    for (var i = 1; i < pts.length - 1; i++) {
      final prev = pts[i - 1], v = pts[i], next = pts[i + 1];
      final ax = v[0] - prev[0], ay = v[1] - prev[1];
      final bx = next[0] - v[0], by = next[1] - v[1];
      final la = math.sqrt(ax * ax + ay * ay);
      final lb = math.sqrt(bx * bx + by * by);
      if (la < 2.2 || lb < 2.2) {
        out.add(v);
        continue;
      }
      final cosv = (ax * bx + ay * by) / (la * lb);
      // 转向角：cos>cos12° 近直行不动；cos<cos135° 急尖角保留
      if (cosv > 0.978 || cosv < -0.707) {
        out.add(v);
        continue;
      }
      final trim = math.min(1.1, 0.4 * math.min(la, lb));
      final p0 = [v[0] - ax / la * trim, v[1] - ay / la * trim];
      final p2 = [v[0] + bx / lb * trim, v[1] + by / lb * trim];
      out.add(p0);
      for (var s = 1; s < 4; s++) {
        final t = s / 4;
        final mt = 1 - t;
        out.add([
          mt * mt * p0[0] + 2 * mt * t * v[0] + t * t * p2[0],
          mt * mt * p0[1] + 2 * mt * t * v[1] + t * t * p2[1],
        ]);
      }
      out.add(p2);
    }
    out.add(pts.last);
    return out;
  }

  static _RoadTrim _buildRoadTrim(
    List<RoadPoly> roads,
    double baseLon,
    double baseLat,
    double scaleX,
    double scaleY,
    int scale,
    double roadWidthScale,
    double? roadWidthMm,
  ) {
    final bands = <_RoadBand>[];
    for (var i = 0; i < roads.length; i++) {
      final r = roads[i];
      final halfW = roadWidthMm != null
          ? _mmOf(roadWidthMm, scale) / 2
          : _roadHalfWidthM(r.grade, scale) * roadWidthScale;
      if (halfW <= 1e-6) continue;
      final cart = <List<double>>[
        for (final p in r.pts)
          [(p[1] - baseLon) * scaleX, (p[0] - baseLat) * scaleY]
      ];
      final unitsPerMeter = scale / 1000.0;
      final simp = _simplifyPath(cart, _roadTolM(r.grade) / unitsPerMeter);
      if (simp.length < 2) continue;
      bands.add(_RoadBand(i, simp, halfW));
    }
    // **剔除中心线重复的道路（v3.43）**：不剔掉的话，空心双线会把同一条路
    // 画成两条贴在一起的平行线（实测间距 0.004~0.38mm），即"多余的线"。
    final dropped = _dedupeRoads(bands);
    final kept = dropped.isEmpty
        ? bands
        : <_RoadBand>[for (final b in bands) if (!dropped.contains(b.idx)) b];

    var maxHalf = 0.0;
    for (final b in kept) {
      if (b.halfW > maxHalf) maxHalf = b.halfW;
    }
    final cell = math.max(8.0, maxHalf * 4);
    final grid = _BandGrid(cell);
    for (var bi = 0; bi < kept.length; bi++) {
      grid.addBand(bi, kept[bi].pts, kept[bi].halfW);
    }
    return _RoadTrim(kept, grid, maxHalf, dropped: dropped);
  }


  /// 指北针：图框内右上角，圆 + N 字 + 指针三角。
  static void _appendNorthArrow(_Ctx c, double maxX, double maxY) {
    final cx = maxX - 14;
    final cy = maxY - 12;
    const r = 6.0;
    // 外圆（R12 直接输出 CIRCLE）
    c.ent('CIRCLE', 'BeiFangZhen', 'AcDbCircle');
    c.sb.write('10\n${_fmt(cx)}\n20\n${_fmt(cy)}\n30\n0\n40\n${_fmt(r)}\n');
    // 指针三角：尖朝上
    _appendTri(c, 'BeiFangZhen', cx, cy - 0.8, 2.4);
    // N 字
    _appendTextCentered(c, 'BeiFangZhen', cx, cy + r + 1.5, 3.5, 'N');
  }

  /// RGB → 最接近的 AutoCAD ACI 索引色。
  ///
  /// 为什么需要：R12（AC1009）**不支持真彩色**（组码 420 是 R2000+ 才有），
  /// 只有 ACI 索引色。用户选了自定义颜色后：
  ///   · R2000 → 直接写 420 真彩色（精确）；
  ///   · R12   → 退到最接近的 ACI，保证"至少是个像样的颜色"，不是全黑。
  ///
  /// 对照表取 AutoCAD 标准 1~9 与常用 2xx 灰阶，覆盖现场用得到的色域。
  static int _aciForRgb(int rgb) {
    final r = (rgb >> 16) & 0xFF;
    final g = (rgb >> 8) & 0xFF;
    final b = rgb & 0xFF;
    // 纯黑 / 纯白直接命中
    if (r < 30 && g < 30 && b < 30) return 7; // 白（CAD 黑底上显示为白）
    if (r > 230 && g > 230 && b > 230) return 7;

    const table = <int, (int, int, int)>{
      1: (255, 0, 0), // 红
      2: (255, 255, 0), // 黄
      3: (0, 255, 0), // 绿
      4: (0, 255, 255), // 青
      5: (0, 0, 255), // 蓝
      6: (255, 0, 255), // 品红
      8: (128, 128, 128), // 灰
      9: (192, 192, 192), // 浅灰
      30: (255, 127, 0), // 橙
      140: (0, 63, 255), // 深蓝
      170: (63, 0, 255), // 紫
      250: (51, 51, 51), // 近黑
      252: (153, 153, 153), // 中灰
    };

    var best = 7;
    var bestD = 1 << 30;
    for (final e in table.entries) {
      final (tr, tg, tb) = e.value;
      final d = (r - tr) * (r - tr) + (g - tg) * (g - tg) + (b - tb) * (b - tb);
      if (d < bestD) {
        bestD = d;
        best = e.key;
      }
    }
    return best;
  }


  static void _appendFrame(_Ctx c, double minX,
      double minY, double maxX, double maxY) {
    const m = 10.0;
    final x0 = minX - m, y0 = minY - m;
    final x1 = maxX + m, y1 = maxY + m;
    _appendRect(c, 'TuQian', x0, y0, x1, y1);
  }

  /// **图框摆位口径**（v3.44 统一）：单张 / 多张的偏移与行列数。
  ///
  /// 单张把**线路中心**对齐到**内容区中心**（不是图框几何中心）。
  /// 内容区 = 图框内缩 [FrameTemplate.contentInset]，下沿再扣掉
  /// `height * 0.10` 的图签区（图签固定在右下角，y≈0.7~30.18）。
  /// 旧实现按图框几何中心居中，内容区中心比它高 `0.05 * height`，
  /// 于是整幅底图往下偏、直接压进图签 —— 用户说的
  /// "右下角矢量轮廓和图框都重叠了"。
  static ({double dx, double dy, int cols, int rows}) _framePlacement(
      FrameTemplate frame, double routeMinX, double routeMinY,
      double routeMaxX, double routeMaxY) {
    final cw = frame.contentWidth;
    final ch = frame.contentHeight;
    final spanX = (routeMaxX - routeMinX).abs();
    final spanY = (routeMaxY - routeMinY).abs();
    final cols = math.max(1, (spanX / math.max(1e-6, cw)).ceil());
    final rows = math.max(1, (spanY / math.max(1e-6, ch)).ceil());
    if (cols == 1 && rows == 1) {
      // 内容区中心（图签占下沿）
      final ccx = frame.width / 2;
      final ccy = (frame.contentInset + frame.height * 0.10 + frame.height -
              frame.contentInset) /
          2;
      return (
        dx: (routeMinX + routeMaxX) / 2 - ccx,
        dy: (routeMinY + routeMaxY) / 2 - ccy,
        cols: 1,
        rows: 1,
      );
    }
    return (
      dx: routeMinX - frame.contentInset,
      dy: routeMinY - frame.contentInset - frame.height * 0.10,
      cols: cols,
      rows: rows,
    );
  }

  /// 用**用户图框**包住内容：尺寸不变，装不下就分多张。
  ///
  /// 返回 true 表示已用用户图框（调用方不再画旧矩形框）。
  ///
  /// ## 布局口径
  /// · 内容原样保留在现有坐标里（不改动业务实体）；
  /// · 图框按"每张容纳 contentWidth × contentHeight"平铺，
  ///   第一张的左下角与内容包围盒对齐，之后向右/向下排；
  /// · **每张图框都是完整的**（含图签/图例位置的留白），
  ///   施工现场按张打印、按张装订。
  ///
  /// ## 为什么不做整体缩放
  /// 用户明确"大小不要变"。缩放会让图框的线宽、字号、图签比例全部失真，
  /// 打印出来就不合规了。宁可多出几张。
  static bool _appendUserFrameOrFallback(_Ctx c, FrameTemplate? frame,
      double minX, double minY, double maxX, double maxY,
      double routeMinX, double routeMinY, double routeMaxX, double routeMaxY,
      {List<double>? originOut}) {
    if (frame == null || frame.shapes.isEmpty) return false;

    final cw = frame.contentWidth;
    final ch = frame.contentHeight;
    if (cw <= 1e-6 || ch <= 1e-6) return false;

    // 注：不再计算 spanX/spanY（含底图的包围盒跨度）。
    // v3.16 起分幅**只看线路范围**，见下方 routeSpanX/Y。

    // ----------------------------------------------------------------
    // **分幅按"线路范围"算，不按"包围盒"算**
    //
    // 用户反馈："本来给图框能解决的，弄了十几个"。
    // 根因：传入的 minX..maxY 是**含底图**的总包围盒 —— 兜底底图那 394 栋
    // 建筑铺开几百米，导致 spanX/spanY 比线路大得多，于是算出一堆图框。
    //
    // 正确口径：图框该随**杆路线路**走。线路放得下就一张（用户预期），
    // 放不下才按线路长度分幅。底图超出的部分照常画出图框外没关系 ——
    // 现场看的是杆路。
    // ----------------------------------------------------------------
    final routeSpanX = (routeMaxX - routeMinX).abs();
    final routeSpanY = (routeMaxY - routeMinY).abs();
    // **不要回退到含底图的 spanX**（v3.16 修正）。
    //
    // 原写法 `routeSpanX > 1e-6 ? routeSpanX : spanX` 有个陷阱：
    // 纯南北向的线路 X 跨度为 0，于是回退去用底图包围盒（可能上万单位）
    // → 算出几十套图框（用户："弄了十几个"）。
    //
    // 正确语义：线路在某个方向没有延伸，就是**只要 1 列/1 行**。
    final useSpanX = routeSpanX;
    final useSpanY = routeSpanY;

    // 需要几列几行（按线路范围）
    final cols = math.max(1, (useSpanX / cw).ceil());
    final rows = math.max(1, (useSpanY / ch).ceil());


    // 单张时按线路居中；多张时按线路左下角平铺（见下）。
    //
    // 记下**第一张图框的绘制偏移**：填图签文字时必须加上它，
    // 否则文字会按图框内坐标（0~30）画到图框外面去（v3.21 修）。
    double originDx = 0, originDy = 0;

    if (cols == 1 && rows == 1) {
      // 单张：图框**按杆路居中到内容区中心**（v3.44，不是图框几何中心）。
      // 底图通常比线路大得多，按总包围盒居中会让线路偏到一边；
      // 而按图框几何中心居中又会把内容往下压进右下图签。
      final place =
          _framePlacement(frame, routeMinX, routeMinY, routeMaxX, routeMaxY);
      originDx = place.dx;
      originDy = place.dy;
      _emitFrameShapes(c, frame, place.dx, place.dy);
    } else {
      // 多张：以**线路**左下角为起点按网格平铺。
      //
      // **步长必须用图框实际尺寸**（v3.23 修"图框重叠"）。
      // 原来用 `cw`（contentWidth = 368.5）当步长，而图框实际宽 392 ——
      // 相邻两张重叠 23.5 个单位，用户看到的就是"两套图框叠在一起"。
      // 现在步长 = 图框宽/高 + 间隙，保证既不重叠也不留过大空档。
      // **图框之间不能有缝隙**（v3.24，用户明确要求）。
      //
      // v3.23 我给相邻图框留了 12 个单位的间隙（本意是便于裁切），
      // 但用户要的是"贴在一起" —— 现场打印时整卷连着出，缝隙反而碍事。
      // 现在步长 = 图框实际尺寸，两张严丝合缝地相接。
      const gap = 0.0;
      final stepX = frame.width + gap;
      final stepY = frame.height + gap;
      final place =
          _framePlacement(frame, routeMinX, routeMinY, routeMaxX, routeMaxY);
      final oX = place.dx;
      final oY = place.dy;
      originDx = oX;
      originDy = oY;
      for (var r = 0; r < rows; r++) {
        for (var k = 0; k < cols; k++) {
          final dx = oX + k * stepX;
          final dy = oY + r * stepY;
          _emitFrameShapes(c, frame, dx, dy);
        }
      }
    }
    // 回传第一张图框的绘制偏移（填图签文字用）
    if (originOut != null && originOut.length >= 2) {
      originOut[0] = originDx;
      originOut[1] = originDy;
    }
    return true;
  }

  /// 把图框图元写到 DXF（平移 dx,dy）。图层统一归到 TuQian，颜色随图框自带。
  static void _emitFrameShapes(
      _Ctx c, FrameTemplate frame, double dx, double dy) {
    for (final s in frame.shapes) {
      switch (s) {
        case FrameLine l:
          _appendLine(c, 'TuQian', l.x1 + dx, l.y1 + dy, l.x2 + dx,
              l.y2 + dy);
        case FramePoly p:
          if (p.pts.length < 2) break;
          _appendPolyline(c, 'TuQian',
              [for (final q in p.pts) [q[0] + dx, q[1] + dy]],
              closed: p.closed, version: c.v);
        case FrameCircle cc:
          _appendCircle(c, 'TuQian', cc.cx + dx, cc.cy + dy, cc.r);
        case FrameText t:
          final txt = t.text.trim();
          if (txt.isEmpty) break;
          // **原版图框（块参照型）：按 DXF 原始附着点一字不差地落笔**（v3.35）
          //
          // 这套图框的文字本来就按格子排好、写在自己的附着点上，
          // 不存在"需要吸附"的问题。走格线吸附反而会被上边线抢走一格
          // （「审  核」叠到「部门主管」、后面整体上移、末行留空）。
          // 另外它是 MTEXT（组码 10/20 = 左上附着点，非基线），
          // 换算成 TEXT 基线要减去约 0.9 个字高。
          if (!frame.snapText) {
            final hh0 = t.h <= 0 ? 2.5 : t.h;
            // 垂直：先按字身中心找到所属格，落在**格的几何中心**上。
            // 这样图签里字高不同的行（2.457 / 2.948）视觉上一样齐 ——
            // 之前按每行 y 各减固定值，行高不同就一行高一行低。
            final cell = _cellCenterByTextCenter(frame, t.y, hh0);
            final baseY = cell != null
                ? cell - 0.35 * hh0
                : (t.mtext ? t.y - 2.66 : t.y);
            _text(c, 'TuQian', t.x + dx, baseY + dy, hh0, txt,
                angle: t.rot, style: true, widthFactor: t.widthFactor);
            break;
          }
          // **把图框自带文字吸附到所在格的垂直中心**（v3.23~3.25）。
          //
          // 关键：用**图框自身**的格线吸附，不用全局缓存 ——
          // 多幅图框时各幅的图签位置不同，全局缓存会让第二幅起全部错位。
          final cy = _snapTextToCellIn(frame, t.y, t.h);
          // 用户口径："往下方移动一点点，往左边一点点"。
          // ⚠️ 必须用**固定偏移**：图框里各行字高不同（2.36~3.54），
          // 按字高比例移会让每行位移不等，行距被打乱。
          const nudgeDown = 0.9; // 固定下移（图纸单位）
          const nudgeLeft = 1.2; // 固定左移
          final hh = t.h <= 0 ? 2.5 : t.h;
          _text(c, 'TuQian', t.x + dx - nudgeLeft, cy - nudgeDown + dy, hh,
              txt, angle: t.rot, style: true);
      }
    }
  }



  /// 用**指定图框自身**的格线，把文字 y 吸附到最近格中心（v3.25）。
  ///
  /// ## 为什么不用全局缓存
  /// 用户文件里有多幅图框（2×2），每幅的图签位置都不同。
  /// 之前用静态 `_frameRowCache`，第二幅起全部错位 ——
  /// 实测行距变成 0.90/5.00 交替（同一格的文字被吸到不同格）。
  ///
  /// 这里改成每次从 [frame] 的形状里扫格线，与其它图框完全隔离。
  static double _snapTextToCellIn(FrameTemplate frame, double y, double h) {
    // 收集该图框里的水平线（图签格线）
    final hs = <double>[];
    for (final s in frame.shapes) {
      if (s is FrameLine && (s.y1 - s.y2).abs() < 0.01) {
        hs.add((s.y1 + s.y2) / 2);
      }
    }
    if (hs.length < 4) return y;
    hs.sort((a, b) => b.compareTo(a));

    // 去重（图框里常有重复线段）
    final rows = <double>[];
    for (final v in hs) {
      if (rows.isEmpty || (rows.last - v).abs() > 0.05) rows.add(v);
    }
    if (rows.length < 4) return y;

    var bestCenter = y;
    var bestD = double.infinity;
    for (var i = 0; i < rows.length - 1; i++) {
      final top = rows[i], bot = rows[i + 1];
      final gap = top - bot;
      // 只考虑"格子尺度"的间距（图签格高约 5.9；排除整块大区间的分隔线）
      if (gap < 2.5 || gap > 12) continue;
      final c = (top + bot) / 2;
      // **优先用"包住该文字"的格**：文字 y 落在 [bot-ε, top+ε] 内时，
      // 直接取该格中心 —— 比"找最近中心"更符合表格语义，
      // 也避免同一格内的多条文字被吸到不同格。
      const eps = 1.2;
      if (y >= bot - eps && y <= top + eps) {
        return c;
      }
      final d = (y - c).abs();
      if (d < bestD) {
        bestD = d;
        bestCenter = c;
      }
    }
    // 不在任何格内且离所有中心都远 → 不动（保护指北针 N 等）
    if (bestD > 6.0) return y;
    return bestCenter;
  }

  /// 按**字身中心**判定文字属于哪一格，返回该格几何中心（找不到返回 null）。
  ///
  /// 与 [_snapTextToCellIn] 的区别：后者拿 MTEXT 的左上附着点去判定，
  /// 紧贴上边线的行会被上面那一格先捞走（旧版「审 核」叠到「部门主管」
  /// 就是这么来的）。这里先把附着点换算成字身中心 `y - h/2` 再判定，
  /// 每一行都稳稳落在自己那格里。
  ///
  /// 只给「原版图框」（`frame.snapText == false`）用，老图框仍走原逻辑。
  static double? _cellCenterByTextCenter(
      FrameTemplate frame, double y, double h) {
    final hs = <double>[];
    for (final s in frame.shapes) {
      if (s is FrameLine && (s.y1 - s.y2).abs() < 0.01) {
        hs.add((s.y1 + s.y2) / 2);
      }
    }
    if (hs.length < 4) return null;
    hs.sort((a, b) => b.compareTo(a));
    final rows = <double>[];
    for (final v in hs) {
      if (rows.isEmpty || (rows.last - v).abs() > 0.05) rows.add(v);
    }
    if (rows.length < 4) return null;
    final yc = y - h * 0.5;
    for (var i = 0; i < rows.length - 1; i++) {
      final top = rows[i], bot = rows[i + 1];
      final gap = top - bot;
      if (gap < 2.5 || gap > 12) continue;
      if (yc >= bot && yc <= top) return (top + bot) / 2;
    }
    return null;
  }

  /// 把任意文字净化成可安全写进 DXF `组码 1` 的形式。
  ///
  /// AutoCAD 对 TEXT 的值相当敏感：裸 `\`、不配对的 `{}`、
  /// 未定义的 `\X` 转义都会导致"无效或不完整的 DXF 输入"。
  /// 图框的 MTEXT 富文本码（`\fSimSun|b0|i0|c134|p2;`）就属于后者。
  ///
  /// 保留：普通字符、中文、AutoCAD 合法控制码 `%%d/%%c/%%p/%%%`。
  static String _sanitizeDxfText(String s) {
    var t = s.replaceAll('\r', ' ').replaceAll('\n', ' ');

    // 1) 去掉未定义的 \X 转义（保留 AutoCAD 合法的 \\ 与 \U+XXXX）
    t = t.replaceAllMapped(RegExp(r'\\([^\\U])'), (m) => '');
    // 2) 去掉花括号分组符
    t = t.replaceAll('{', '').replaceAll('}', '');
    // 3) 去掉控制字符（0x00-0x1F），换行已在上一步换成空格
    t = t.replaceAll(RegExp(r'[\x00-\x1F]'), ' ');
    // 4) 收尾空白（**不合并内部空格**：图纸里"图  例"这种排版空格有含义）
    t = t.replaceAll(RegExp(r'^\s+|\s+$'), '');
    return t;
  }

  /// 圆（图框里的圆、印章位等）。
  static void _appendCircle(
      _Ctx c, String layer, double cx, double cy, double r) {
    if (r <= 0) return;
    c.ent('CIRCLE', layer, 'AcDbCircle');
    c.sb.write('10\n${_fmt(cx)}\n20\n${_fmt(cy)}\n30\n0\n'
        '40\n${_fmt(r)}\n');
  }

  /// 按 A3 幅面估算比例：**仅按线路包围盒** 较长边(米) ÷ 可打印宽(约 0.40m)，
  /// 向上对齐标准比例系列（1:100 … 1:10000）。
  /// 只用于"线路范围"（不被过大的底图外扩拖大），供底图线宽/字号换算与图签报告。
  ///
  /// **取 max(跨度X, 跨度Y) 作为内容尺寸**：南北向线路跨度 X≈0，若只看 X 会把比例
  /// 估到最小档，线宽/字号随之异常（O4 修正）；用较长边对横/纵两种走向都稳健。
  static int _pickScale(double minX, double minY, double maxX, double maxY) {
    const m = 10.0;
    final spanX = (maxX - minX).abs();
    final spanY = (maxY - minY).abs();
    final contentW = (math.max(spanX, spanY) + 2 * m).clamp(1.0, 1e9);
    final raw = contentW / 0.40;
    const std = [100, 200, 250, 500, 1000, 2000, 2500, 5000, 10000];
    for (final s in std) {
      if (raw <= s) return s;
    }
    return (raw / 1000).ceil() * 1000;
  }

  /// 图例栏：图框内左下角，纵向排列本次用到的符号 + 类型名。
  static void _appendLegend(_Ctx c, List<MapLabel> labels,
      double minX, double minY) {
    final used = <String>{};
    for (final l in labels) {
      if (l.typeId == 'track' || l.typeId == 'none' || l.typeId == 'text') {
        continue;
      }
      used.add(l.typeId);
    }
    if (used.isEmpty) return;
    // 按 LabelType.all 的顺序输出，保持图例口径一致
    final ordered =
        LabelType.allIncludingHidden.where((t) => used.contains(t.id)).toList();
    const m = 10.0;
    var y = minY - m + 4;
    final lx = minX - m + 4;
    _text(c, 'TuQian', lx, y + 6, 3, '图  例');
    for (final t in ordered) {
      // 图例库符号：直接插真图块（与图上符号同一份几何）；预置符号仍用
      // 形状近似块。图例栏是 1:1 纸面毫米，所以这里 sx=sy=1。
      final block = t.isBlock
          ? t.id
          : (t.isOval
              ? 'HZ_OVAL'
              : t.isBox
                  ? 'HZ_BOX'
                  : t.isTri
                      ? 'HZ_TRI'
                      : 'HZ_POLE');
      _appendInsert(c, 'TuQian', block, lx + 2, y);
      _text(c, 'TuQian', lx + 5, y - 1, 2.5, t.name);
      y -= 6;
    }
  }

  /// 桩号文字：K0+000 格式（千米 + 米，米保留 1 位小数）。
  static void _appendStake(_Ctx c, double x, double y, double cum) {
    final km = cum ~/ 1000;
    final m = cum - km * 1000;
    final mStr = m.toStringAsFixed(1).padLeft(5, '0');
    _text(c, 'ZhuangHao', x + 1.5, y + 3, 2, 'K$km+$mStr');
  }

  /// 盘留数字格式：整数或 1 位小数。
  static String _formatSlack(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

  /// 芯线/管孔占用可视化：一排小圆，已占用 = 圆内打叉，空闲 = 空心。
  /// 最多画 24 孔，避免一行拉太长。
  static void _appendHoleDots(_Ctx c, double cx, double cy, MapLabel l) {
    final n = l.holes;
    if (n <= 0 || n > 24) return;
    const r = 0.7, gap = 2.0;
    final x0 = cx - (n - 1) * gap / 2;
    final used = l.usedHoles.clamp(0, n);
    for (var i = 0; i < n; i++) {
      final x = x0 + i * gap;
      c.ent('CIRCLE', 'BiaoQian', 'AcDbCircle');
      c.sb.write('10\n${_fmt(x)}\n20\n${_fmt(cy)}\n30\n0\n40\n${_fmt(r)}\n');
      if (i < used) {
        // 占用孔：圆内打叉
        _appendLine(c, 'BiaoQian', x - r, cy - r, x + r, cy + r);
        _appendLine(c, 'BiaoQian', x - r, cy + r, x + r, cy - r);
      }
    }
  }

  /// 地理式配线（对齐手绘样图）：拓扑父子箱体在真实位置连粗黑线（宽 0.6），
  /// 沿线旋转标注箱体间距离与光缆型号；箱体上方挂标签牌（小矩形 + 名称），
  /// 牌下依次为分光比/孔数与备注。
  static void _appendTopoGeo(_Ctx c, List<MapLabel> labels,
      double baseLon, double baseLat, double scaleX, double scaleY,
      DxfVersion version) {
    final roots = Topology.buildTree(labels);
    Topology.assignTitles(roots);
    final nodes = Topology.flatten(roots);
    final pos = <String, List<double>>{};
    for (final n in nodes) {
      pos[n.src.id] = [
        (n.src.lon - baseLon) * scaleX,
        (n.src.lat - baseLat) * scaleY,
      ];
    }

    // 父子连线 + 段标注
    for (final n in nodes) {
      final p = n.parent;
      if (p == null) continue;
      final p1 = pos[p.src.id]!, p2 = pos[n.src.id]!;
      // 粗黑折线（R2000=LWPOLYLINE / R12 经典 POLYLINE 常宽 0.6）
      _appendPolyline(c, 'PeiXianTu', [p1, p2],
          width: 0.6, version: version);
      final dx = p2[0] - p1[0], dy = p2[1] - p1[1];
      final len = math.sqrt(dx * dx + dy * dy);
      var angle = len > 1e-6 ? math.atan2(dy, dx) * 180 / math.pi : 0.0;
      if (angle > 90 || angle < -90) angle += 180;
      final dist = GeoUtil.haversine(p.src.lat, p.src.lon, n.src.lat, n.src.lon);
      final mx = (p1[0] + p2[0]) / 2, my = (p1[1] + p2[1]) / 2;
      // 距离放线上方，光缆型号放线下方
      _text(c, 'PeiXianTu', mx, my + 1.2, 2.5, dist.toStringAsFixed(1),
          angle: angle, style: true);
      if (n.cable.isNotEmpty) {
        _text(c, 'PeiXianTu', mx, my - 2.6, 2, n.cable,
            angle: angle, style: true);
      }
    }

    // 箱体标签牌（对齐手绘图上"2槽位箱"式小牌）：牌内为名称，
    // 牌下依次为分光比/孔数、备注
    for (final n in nodes) {
      final xy = pos[n.src.id]!;
      final x = xy[0], y = xy[1];
      final title = n.title;
      final tagW = title.length * 2.6 + 3.0;
      _appendRect(c, 'PeiXianTu', x - tagW / 2, y + 3.5, x + tagW / 2, y + 7);
      _appendTextCentered(c, 'PeiXianTu', x, y + 4.2, 2.2, title);
      if (n.sub.isNotEmpty) {
        _appendTextCentered(c, 'PeiXianTu', x, y - 4.2, 2.2, n.sub);
      }
      final note = n.src.note.trim();
      if (note.isNotEmpty) {
        _appendTextCentered(c, 'PeiXianTu', x, y - 6.8, 2.2, note);
      }
    }
  }

  /// 图签：右下角矩形分格（约 120m × 30m），设计院图纸角标习惯。
  /// 内容：工程名 / 滑洲云图导出 / 导出日期 / 总点数·总长度 / A3 自动比例。
  /// 把一条折线按"是否在路线缓冲区"切成若干连续段（v3.25）。
  ///
  /// ## 为什么必须按段切
  /// 用户反馈"道路太长，没切掉外面的"。旧实现只要折线上**任一点**
  /// 在缓冲内就保留整条 —— 一条跨 14 公里的省道只要擦过线路边，整条进图。
  ///
  /// ## 算法
  /// 逐线段判断两端点是否在缓冲内：
  ///  · 两端都在 → 并入当前段；
  ///  · 一端在内 → 做**线性插值截断**（二分找边界点），把交叉处收口；
  ///  · 两端都在外 → 断开当前段。
  ///
  /// 这样图面上只留下"贴着杆路那一截"，其余全部丢弃。
  /// 按 [stepM] 米把折线打断（v3.48）。
  ///
  /// ## 为什么裁剪前必须加密
  /// 内置路网顶点极稀疏（实测该区域 2560 条路，点数中位数只有 9，
  /// 大量是 2 点直线段）。旧实现只判**折线顶点**是否落在缓冲带内，
  /// 一条 300 米直路的两个端点都在 30 米带外时**整条路直接消失**，
  /// 哪怕它的中段正好横穿带内 —— 这就是用户说的"30 米和 100 米导出来
  /// 还是乱七八糟、道路不像道路"。加密后每段长度远小于带宽，
  /// "顶点级判据"就等价于"段与带是否有交集"。
  static List<List<double>> _densifyPts(List<List<double>> pts, double stepM) {
    if (pts.length < 2 || stepM <= 0) return pts;
    final mPerDegLon = 111320.0 *
        math.cos(pts.first[0] * math.pi / 180).abs().clamp(0.05, 1.0);
    final out = <List<double>>[
      [pts.first[0], pts.first[1]]
    ];
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1], b = pts[i];
      final dy = (b[0] - a[0]) * 110540.0;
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

  static List<List<List<double>>> _splitByRouteBuffer(
      List<List<double>> pts, bool Function(double lat, double lon) near) {
    if (pts.length < 2) return const [];
    // v3.48：先按 25 米加密。缓冲带最窄档是 30 米，25 米步长能保证
    // 任一段横穿带时至少有一个加密点落进带内，不再整段误丢。
    final pl = _densifyPts(pts, 25.0);

    final out = <List<List<double>>>[];
    var cur = <List<double>>[];

    void flush() {
      if (cur.length >= 2) out.add(cur);
      cur = <List<double>>[];
    }

    // 二分找边界点：从 inLat/inLon（在内）到 outLat/outLon（在外）之间
    List<double> crossing(double inLat, double inLon, double outLat,
        double outLon) {
      var lo = 0.0, hi = 1.0; // t=0 在内，t=1 在外
      for (var i = 0; i < 12; i++) {
        final mid = (lo + hi) / 2;
        final la = inLat + (outLat - inLat) * mid;
        final lo2 = inLon + (outLon - inLon) * mid;
        if (near(la, lo2)) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      return [
        inLat + (outLat - inLat) * lo,
        inLon + (outLon - inLon) * lo,
      ];
    }

    for (var i = 1; i < pl.length; i++) {
      final a = pl[i - 1], b = pl[i];
      final aIn = near(a[0], a[1]);
      final bIn = near(b[0], b[1]);

      if (aIn && bIn) {
        // 整段在内
        if (cur.isEmpty) cur.add([a[0], a[1]]);
        cur.add([b[0], b[1]]);
      } else if (aIn && !bIn) {
        // 从内到外：写到最后交点
        if (cur.isEmpty) cur.add([a[0], a[1]]);
        cur.add(crossing(a[0], a[1], b[0], b[1]));
        flush();
      } else if (!aIn && bIn) {
        // 从外到内：从交点开始新段
        flush();
        cur.add(crossing(b[0], b[1], a[0], a[1]));
        cur.add([b[0], b[1]]);
      } else {
        // 两端都在外：断开
        flush();
      }
    }
    flush();
    return out;
  }

  /// 按**沿线路缓冲**再裁一次底图（v3.20）。
  ///
  /// ## 为什么需要第二刀
  /// 第一刀 `GeoJsonImporter.cropTo` 是按**外包矩形**裁的。
  /// 线路是折线（用户这条横跨 688×677 米），外包矩形会把两个远端之间的
  /// 整片区域都框进来 —— 用户设"沿线 50 米"，看到的却是近 1 公里的图面。
  ///
  /// 这里逐要素判断"到线路的最近距离 ≤ [rangeM]"：
  ///  · 道路：折线任一点在缓冲内即保留**整条被裁后的段**；
  ///  · 建筑：外环任一点在缓冲内即保留整栋（封闭面不裁几何）；
  ///  · 地名：点判断。
  /// 对外暴露：按图幅计算底图抓取范围（导出前"探测"与正式导出同一口径）。
  static List<double>? coverageBboxFor(
          List<MapLabel> labels, FrameTemplate? frame, int scale) =>
      _frameCoverageBbox(labels, frame, scale);

  /// 图幅覆盖范围（经纬度外包框）：**图框里整幅图都要有底图**。
  ///
  /// 计算口径与 `_appendUserFrameOrFallback` 的分幅一致：
  /// 单张 = 图框居中于线路；多张 = 按内容区平铺。
  /// 返回 `[minLat, minLon, maxLat, maxLon]`；无标注点时返回 null。
  static List<double>? _frameCoverageBbox(
    List<MapLabel> labels,
    FrameTemplate? frame,
    int scale,
  ) {
    if (labels.isEmpty) return null;
    // 线路在图纸单位下的跨幅（与导出主流程同一套换算）
    final baseLat0 = labels.first.lat;
    final mPerDegX = 111320.0 * math.cos(baseLat0 * math.pi / 180);
    const mPerDegY = 110540.0;
    var rMinX = 0.0, rMinY = 0.0, rMaxX = 0.0, rMaxY = 0.0;
    for (final l in labels) {
      final x = (l.lon - labels.first.lon) * mPerDegX;
      final y = (l.lat - baseLat0) * mPerDegY;
      if (x < rMinX) rMinX = x;
      if (x > rMaxX) rMaxX = x;
      if (y < rMinY) rMinY = y;
      if (y > rMaxY) rMaxY = y;
    }
    final unitsPerMeter = scale / 1000.0; // 实地米 / 纸面单位（1:3000 → 3）
    // rMinX 等是**实地米**跨幅，contentW/H 是**纸面单位**：分幅前必须
    // 先把米跨幅除以 unitsPerMeter 换成纸面单位。旧实现米÷纸面混算，
    // 1000m 线路在 1:3000 下本是 1 幅（333 纸面单位），却算成 3 幅，
    // bbox 被放大到约 3.4km 宽。
    final routeMinX = rMinX / unitsPerMeter, routeMinY = rMinY / unitsPerMeter;
    final routeMaxX = rMaxX / unitsPerMeter, routeMaxY = rMaxY / unitsPerMeter;
    // 图框默认按 A3 横向（420×297）兜底，与 UI 默认一致。
    final frameW = frame?.width ?? 420.0;
    final frameH = frame?.height ?? 297.0;
    // 注：v3.44 起覆盖范围按"内容区"折算成图纸单位再乘 unitsPerMeter，
    // 不再需要整幅图框的实地宽度/高度（frameWM/frameHM 已删除）。
    final contentW = (frame?.contentWidth ?? frameW);
    final contentH = (frame?.contentHeight ?? frameH);
    final cols =
        math.max(1, ((routeMaxX - routeMinX).abs() / math.max(1e-6, contentW)).ceil());
    final rows =
        math.max(1, ((routeMaxY - routeMinY).abs() / math.max(1e-6, contentH)).ceil());

    // 线路经纬度外包中心（图框即以此为中心）
    var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0;
    for (final l in labels) {
      if (l.lat < minLat) minLat = l.lat;
      if (l.lat > maxLat) maxLat = l.lat;
      if (l.lon < minLon) minLon = l.lon;
      if (l.lon > maxLon) maxLon = l.lon;
    }
    final cLat = (minLat + maxLat) / 2;
    final cLon = (minLon + maxLon) / 2;
    final cosLat = math.cos(cLat * math.pi / 180).abs().clamp(0.05, 1.0);
    // **按"内容区"算覆盖，不按"整幅图框 × 1.1"**（v3.44）。
    //
    // 旧口径 `half = cols * frameWM * 0.55` 有 3 处放大叠加：
    //   ① 用整幅图框宽 392，而可用内容区只有 368.48；
    //   ② 用 0.55 而不是 0.5（多放 10%）；
    //   ③ 纵向没有扣掉图签区（图签固定占下沿 0.10 × 高度）。
    // 结果抓回来的底图在横向超出图框、纵向压进右下角图签 ——
    // 用户原话："右下角矢量轮廓和图框都重叠了"。
    //
    // 新口径：覆盖范围 = 图框实际可用内容区（多幅时按 cols/rows 拼起来的
    // 总内容区），再各留 2% 安全余量让边缘不缺数据。
    const margin = 1.02;
    final halfWU = ((cols - 1) * frameW + contentW) / 2 * margin;
    final halfHU = ((rows - 1) * frameH + contentH) / 2 * margin;
    final halfWM = halfWU * unitsPerMeter;
    final halfHM = halfHU * unitsPerMeter;
    final padLat = halfHM / 110540.0;
    final padLon = halfWM / (111320.0 * cosLat);
    return [cLat - padLat, cLon - padLon, cLat + padLat, cLon + padLon];
  }

  static BasemapData _cropByRouteBuffer(
      BasemapData bm, List<MapLabel> labels, double rangeM) {
    if (rangeM <= 0 || labels.isEmpty) return bm;

    bool near(double lat, double lon) =>
        BasemapFetcher.distToRouteM(labels, lat, lon) <= rangeM;

    final roads = <RoadPoly>[];
    for (final r in bm.roads) {
      // **按缓冲逐段裁剪**（v3.25 修"道路太长"）。
      //
      // 旧写法 `r.pts.any(near)` 是"任一点在缓冲内就保留**整条**" ——
      // 一条横贯几十公里的省道只要擦过线路附近，整条都会进图。
      // 实测用户文件：一条 10882 单位的道路（跨 14 公里）被完整导出，
      // 而线路本身只有 565×364 单位。
      //
      // 现在把折线切成"在缓冲内 / 在缓冲外"的连续段，**只保留在内的段**。
      for (final seg in _splitByRouteBuffer(r.pts, near)) {
        if (seg.length >= 2) roads.add(RoadPoly(seg, r.grade, r.name));
      }
    }
    final buildings = <BuildingPoly>[];
    for (final b in bm.buildings) {
      var hit = false;
      for (final ring in b.rings) {
        for (final p in ring) {
          // `BuildingPoly.rings` 的点是 `[lat, lon]`（与 Overpass 解析一致，
          // 见 OverpassClient.parseBuildings）—— 这里保持原顺序，不要交换。
          if (near(p[0], p[1])) {
            hit = true;
            break;
          }
        }
        if (hit) break;
      }
      if (hit) buildings.add(b);
    }
    final places = bm.places.where((p) => near(p.lat, p.lon)).toList();
    // 周边要素（电力/水系）同样按走廊裁剪后透传。旧实现重建 BasemapData
    // 时漏了 extras，走廊模式下电力/水系整层消失、报告也变回「未抓取」。
    final extras = BasemapFetcher.cropExtrasToRoute(bm.extras, labels, rangeM);

    return BasemapData(
      roads: roads,
      buildings: buildings,
      places: places,
      extras: extras,
      report: BasemapFetchReport(
        roads: DatasetReport(FetchState.ok,
            source: 'local+沿线路${rangeM.round()}m', count: roads.length),
        buildings: DatasetReport(FetchState.ok,
            source: 'local+沿线路${rangeM.round()}m', count: buildings.length),
        places: DatasetReport(FetchState.ok,
            source: 'local+沿线路${rangeM.round()}m', count: places.length),
        // extras 报告保留原抓取状态/来源/错误，只把计数更新为裁剪后条数。
        extras: DatasetReport(
          bm.report.extras.state,
          source: bm.report.extras.source,
          error: bm.report.extras.error,
          count: extras.length,
          emptyAnswer: bm.report.extras.emptyAnswer,
        ),
      ),
    );
  }

  /// 往**用户图框自带的图签格子**里填统计信息。
  ///
  /// ## 为什么需要它
  /// 用户图框（`assets/frames/frame_a3.dxf`）自带完整图签：右下角 5 行格线
  /// （块内 y = 0.70 / 6.60 / 12.49 / 18.39 / 24.29 / 30.18，每格高 ≈5.9），
  /// 而且"中国通信建设第一工程局有限公司""图号 01"等文字已经排好。
  ///
  /// 我们再画一个 120×30 的图签 → **两个框叠在一起、文字互不对齐**，
  /// 就是用户反复反馈"下方的字还是错行"的根因。
  ///
  /// ## 做法
  /// 不画框，只往**最左一列的空白格**里写工程名/日期/统计。
  /// 格子的位置直接从图框图元的 bbox 推出来（图签固定贴在右下角）。
  static void _fillFrameTitleCells(_Ctx c, FrameTemplate frame,
      {required String name,
      required int totalPoints,
      required double totalLength,
      required int scale,
      double originDx = 0,
      double originDy = 0}) {
    // **优先用实测格线**（v3.21）：从图框里扫出图签那组等距横线，
    // 按它的真实格高与格中心填字。这修掉了"字掉在格子下沿"的问题 ——
    // 之前按凭空估的 30/46% 算，与真实格线差 1~1.6 个单位。
    final measured = frame.findTitleBlockRows();

    final List<double> rowYs;
    final double x0;
    if (measured != null && measured.ys.length >= 4) {
      rowYs = measured.ys; // 已按 y 降序，格数 = 线数-1
      x0 = measured.x0;
    } else {
      // 回退：按 30 单位高、46% 宽估算（旧行为）
      const tbH = 30.0;
      final tbW = frame.width * 0.46;
      x0 = frame.width - tbW;
      rowYs = [
        for (var i = 0; i <= 5; i++) tbH - tbH / 5 * i,
      ];
    }

    final cells = rowYs.length - 1; // 格数
    final date = DateTime.now();
    final vals = <String>[
      (name.isEmpty ? '未命名项目' : name),
      '滑洲云图 ${date.year}-${date.month.toString().padLeft(2, '0')}'
          '-${date.day.toString().padLeft(2, '0')}',
      '点数 $totalPoints',
      '长度 ${_formatDistNoUnit(totalLength)}m',
      '1:$scale',
    ];

    // 往最左一列的**空白格**里写字（图框右侧已有公司名/图号，不能覆盖）。
    // 从上往下填，最多填 min(格数, 5) 行。
    final n = math.min(cells, vals.length);
    for (var i = 0; i < n; i++) {
      final top = rowYs[i];
      final bot = rowYs[i + 1];
      final cy = (top + bot) / 2; // 该格**真实**垂直中心
      final rowH = top - bot;
      final fontH = math.min(2.6, rowH * 0.52);
      // **加上图框绘制偏移**：measured/cells 都是图框内坐标（0~30），
      // 图框实际画在 dx,dy 处，文字不跟着平移就会落到框外。
      _text(c, 'TuQian', originDx + x0 + 2.0, originDy + cy, fontH, vals[i],
          centered: true, vCenterExact: true);
    }
  }

  /// 图签（无用户图框时的自带版本，120×30 五行）。
  static void _appendTitleBlock(
      _Ctx c, double minX, double minY, double maxX, double maxY,
      {required String name,
      required int totalPoints,
      required double totalLength,
      required int scale}) {
    const w = 120.0, h = 30.0;
    // 图签放在**内容下方之外**（v3.18）。
    const gapBelow = 6.0;
    final x0 = maxX - w, y0 = minY - gapBelow - h;
    final x1 = maxX, y1 = minY - gapBelow;
    const rowsCount = 5;
    final rowH = h / rowsCount; // 每行高 6.0
    _appendRect(c, 'TuQian', x0, y0, x1, y1);
    for (var i = 1; i < rowsCount; i++) {
      _appendLine(c, 'TuQian', x0, y0 + rowH * i, x1, y0 + rowH * i);
    }
    final date = DateTime.now();
    final dateStr =
        '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    final rows = <String>[
      (name.isEmpty ? '未命名项目' : name),
      '滑洲云图导出',
      dateStr,
      '总点数 $totalPoints · 总长度 ${_formatDistNoUnit(totalLength)}m',
      '比例 1:$scale（A3 幅面）',
    ];
    // **文字必须在格子里居中**（v3.19 修："下方的方框字体老是错行"）。
    //
    // 旧公式 `y0 + rowH*(i+1) - rowH/2 - 1.2`：
    //   · 每行高 6.0，字高 3.2，视觉中心应下移 0.35×3.2≈1.12 ✓ 数值接近；
    //   · 但 `_text` 默认以**基线**为插入点，而这里没告诉它要居中，
    //     再加上 `_text` 内部 centered=false，于是文字落在基线上 ——
    //     行距 6.0、字高 3.2 时，基线位置偏差明显，看着就是"错行"。
    //
    // 改为：用 `centered: true` 让 `_text` 走统一的居中放样，
    // 插入点直接给该格的几何中心，行高与字高的关系由 `_text` 内部处理。
    final fontH = math.min(3.2, rowH * 0.62); // 字高不超格高，避免压线
    for (var i = 0; i < rows.length; i++) {
      final cy = y0 + rowH * i + rowH / 2; // 该行垂直中心
      _text(c, 'TuQian', x0 + 2, cy, fontH, rows[i],
          centered: true, vCenterExact: true);
    }
  }

  /// 椭圆符号：R12 无椭圆实体，用 N 段折线闭合近似。
  static void _appendOval(_Ctx c, String layer,
      double cx, double cy, double ra, double rb) {
    const n = 16;
    var px = cx + ra, py = cy;
    for (var i = 1; i <= n; i++) {
      final th = 2 * math.pi * i / n;
      final qx = cx + ra * math.cos(th);
      final qy = cy + rb * math.sin(th);
      _appendLine(c, layer, px, py, qx, qy);
      px = qx;
      py = qy;
    }
  }

  static void _appendRect(_Ctx c, String layer,
      double x0, double y0, double x1, double y1) {
    _appendLine(c, layer, x0, y0, x1, y0);
    _appendLine(c, layer, x1, y0, x1, y1);
    _appendLine(c, layer, x1, y1, x0, y1);
    _appendLine(c, layer, x0, y1, x0, y0);
  }

  static void _appendTri(_Ctx c, String layer, double cx, double cy, double s) {
    final ax = cx, ay = cy + s;
    final bx = cx - s * 0.87, by = cy - s * 0.5;
    final px = cx + s * 0.87, py = cy - s * 0.5;
    _appendLine(c, layer, ax, ay, bx, by);
    _appendLine(c, layer, bx, by, px, py);
    _appendLine(c, layer, px, py, ax, ay);
  }

  /// 符号块定义段：人孔椭圆 / 箱体 / 引上三角 / 杆路圆叉 + **图例库块**。
  ///
  /// [catalogBlocks] 是本次导出真正用到的图例块编号（`gl001` …），
  /// 只有它们会被写成 BLOCK——整份图例有 89 个块，全塞进去会让每个 DXF
  /// 平白多出近两万行无用块定义。
  static void _appendBlocksSection(
      _Ctx c, DxfVersion version, Set<String> catalogBlocks) {
    c.sb.write('0\nSECTION\n2\nBLOCKS\n');
    // R2000 需 *Model_Space 块（实体属主 330=1F 指向它，句柄固定为 1F）。
    if (version == DxfVersion.r2000) {
      c.sb.write('0\nBLOCK\n5\n1F\n330\n0\n100\nAcDbEntity\n8\n0\n'
          '100\nAcDbBlockBegin\n2\n*Model_Space\n70\n0\n'
          '10\n0.000\n20\n0.000\n30\n0.000\n3\n*Model_Space\n1\n\n');
      c.sb.write('0\nENDBLK\n5\n${c.h.next()}\n330\n0\n100\nAcDbEntity\n8\n0\n'
          '100\nAcDbBlockEnd\n');
    }
    var b = StringBuffer();
    var bc = _Ctx(b, version, c.h);
    // 符号块基准尺寸 = **1:1000 出图比例下的纸面毫米值**（人孔 6×3.5mm、
    // 箱体 5×3mm、引上边 3mm、杆圆 r=1.2mm——通信工程制图惯例，符号远小
    // 于文字块、与字号协调）。插入时按 routeScale/1000 缩放（见符号循环）。
    _appendOval(bc, '0', 0, 0, 3.0, 1.75);
    _appendBlock(c, version, 'HZ_OVAL', b.toString());
    b = StringBuffer();
    bc = _Ctx(b, version, c.h);
    _appendRect(bc, '0', -2.5, -1.5, 2.5, 1.5);
    _appendBlock(c, version, 'HZ_BOX', b.toString());
    b = StringBuffer();
    bc = _Ctx(b, version, c.h);
    _appendTri(bc, '0', 0, 0, 1.5);
    _appendBlock(c, version, 'HZ_TRI', b.toString());
    b = StringBuffer();
    bc = _Ctx(b, version, c.h);
    bc.ent('CIRCLE', '0', 'AcDbCircle');
    bc.sb.write('10\n0\n20\n0\n30\n0\n40\n1.2\n');
    _appendLine(bc, '0', -1.2, 0, 1.2, 0);
    _appendLine(bc, '0', 0, -1.2, 0, 1.2);
    _appendBlock(c, version, 'HZ_POLE', b.toString());

    // ---- 图例库块（lispblock.dxf）：按需写出，几何直接用归一化结果 ----
    //
    // 块名 = 图块编号（gl001 / gx005_x…），与用户 CAD 图例里的块名一致，
    // 这样图纸拿到 CAD 里 explode / 再插块都还是原来那套符号体系。
    _appendCatalogBlocks(c, version, catalogBlocks);

    c.sb.write('0\nENDSEC\n');
  }

  /// 把用到的图例库块写成 BLOCK 定义。
  ///
  /// 关键点：
  /// 1. 几何先平移成以几何中心为原点：块定义里写 `原坐标 - 中心`，
  ///    INSERT 到地图点时符号自然居中（拉线 `lx001` 在 x=0..10 这类
  ///    非对称块也一样）。
  /// 2. **BLOCK 基点（组码 10/20）必须写 0,0**。DXF 渲染时实体坐标
  ///    还要再减基点，几何已减过中心、基点再写中心就是双重偏移
  ///    （非对称块整体偏一个中心距，对称块中心≈0 看不出来）。
  /// 3. 只用 R12 也认识的实体（LINE/CIRCLE/ARC/POLYLINE/TEXT）——归一化器
  ///    已经把 LWPOLYLINE/HATCH/SPLINE/ELLIPSE 降维过了。
  static void _appendCatalogBlocks(
      _Ctx c, DxfVersion version, Set<String> ids) {
    if (ids.isEmpty) return;
    final sorted = ids.toList()..sort();
    for (final id in sorted) {
      final lt = LabelType.fromId(id);
      final block = lt.block;
      if (block == null || block.isEmpty) continue;
      final bx = _blockBaseX(block);
      final by = _blockBaseY(block);
      final b = StringBuffer();
      final bc = _Ctx(b, version, c.h);
      for (final s in block.strokes) {
        _appendSymbolStroke(bc, s, bx, by);
      }
      _appendBlockAt(c, version, id, b.toString(), 0, 0);
    }
  }

  /// 图例块的基点 X：几何中心。
  static double _blockBaseX(DxfBlock b) => (b.minX + b.maxX) / 2;
  static double _blockBaseY(DxfBlock b) => (b.minY + b.maxY) / 2;

  /// 把一条归一化图元写成 DXF 实体（相对 blockBase 平移）。
  static void _appendSymbolStroke(
      _Ctx c, SymbolStroke s, double bx, double by) {
    switch (s) {
      case SymbolLine():
        _appendLine(c, '0', s.x1 - bx, s.y1 - by, s.x2 - bx, s.y2 - by);
      case SymbolCircle():
        c.ent('CIRCLE', '0', 'AcDbCircle');
        c.sb.write('10\n${_fmt(s.cx - bx)}\n20\n${_fmt(s.cy - by)}\n30\n0\n'
            '40\n${_fmt(s.r)}\n');
      case SymbolArc():
        c.ent('ARC', '0', 'AcDbArc');
        c.sb.write('10\n${_fmt(s.cx - bx)}\n20\n${_fmt(s.cy - by)}\n30\n0\n'
            '40\n${_fmt(s.r)}\n'
            '50\n${s.a0.toStringAsFixed(3)}\n'
            '51\n${s.a1.toStringAsFixed(3)}\n');
      case SymbolPoly():
        if (s.pts.length < 2) return;
        final pts = [
          for (final p in s.pts) [p[0] - bx, p[1] - by]
        ];
        _appendPolyline(c, '0', pts, closed: s.closed);
      case SymbolText():
        _text(c, '0', s.x - bx, s.y - by, s.h, s.text,
            angle: s.angle == 0 ? null : s.angle, style: true);
      default:
        // 其余（含解析器内部的 _InsertRef）在归一化阶段已消费，不会到这里。
        break;
    }
  }

  static void _appendBlock(
      _Ctx c, DxfVersion version, String name, String body) {
    _appendBlockAt(c, version, name, body, 0, 0);
  }

  /// 写 BLOCK…ENDBLK，允许指定基点（图例库块几何已居中，基点写 0,0）。
  static void _appendBlockAt(_Ctx c, DxfVersion version, String name,
      String body, double baseX, double baseY) {
    final bx = _fmt(baseX), by = _fmt(baseY);
    if (version == DxfVersion.r2000) {
      c.sb.write('0\nBLOCK\n5\n${c.h.next()}\n330\n0\n100\nAcDbEntity\n8\n0\n'
          '100\nAcDbBlockBegin\n2\n$name\n70\n0\n'
          '10\n$bx\n20\n$by\n30\n0.000\n3\n$name\n1\n\n');
    } else {
      c.sb.write('0\nBLOCK\n8\n0\n2\n$name\n70\n0\n'
          '10\n$bx\n20\n$by\n30\n0\n3\n$name\n');
    }
    c.sb.write(body);
    if (version == DxfVersion.r2000) {
      c.sb.write('0\nENDBLK\n5\n${c.h.next()}\n330\n0\n100\nAcDbEntity\n8\n0\n'
          '100\nAcDbBlockEnd\n');
    } else {
      c.sb.write('0\nENDBLK\n8\n0\n');
    }
  }

  /// 写一个 INSERT（预置符号块用）。
  ///
  /// 图例库块不走这里：它们的几何在 BLOCK 定义里已平移到以中心为原点、
  /// 基点写 0,0，对齐不靠 INSERT 偏移
  /// ——INSERT 的 11/21 是"属性对齐点"，不是几何平移，用了只会让块跑位。
  /// 该符号是否应**随线路方向旋转**。
  ///
  /// 现场习惯：井盖、人手孔、箱体这类矩形符号顺着杆路摆；
  /// 杆、拉线、警示牌等正立符号转了反而更难认。
  ///
  /// 判据优先用**图例分组**（`LabelType.group`，来自 lispblock.dxf 的图例栏）：
  ///   杆   → 不转（原有水泥杆、新建木杆…）
  ///   井   → 转  （人井、手孔、单/双/三页井…）
  ///   拉线 → 不转
  ///   设施 → 按名称关键词判断（箱/管/盖 转，牌/标 不转）
  static bool _shouldFollowRoute(LabelType lt) {
    // ① 分组说得很清楚的，直接定
    if (lt.group == '杆' || lt.group == '拉线') return false;
    if (lt.group == '井') return true;

    // ② 其余按名称关键词
    final name = lt.name;
    for (final k in const ['杆', '拉线', '拉', '警示', '牌', '标', '砖', '墩']) {
      if (name.contains(k)) return false;
    }
    for (final k in const ['井', '孔', '箱', '管', '篦', '盖']) {
      if (name.contains(k)) return true;
    }
    // ③ 兜底：不转（保守 —— 转了不好认的代价 > 不转）
    return false;
  }

  /// 每个标签点处的**线路方向角**（度，屏幕/CAD 坐标系的逆时针角）。
  ///
  /// 用途：让井/箱这类矩形符号**顺着杆路摆放**（现场图纸惯例），
  /// 而不是所有符号都朝一个方向。
  ///
  /// 取法：
  ///  · 找到该点所在的链（`buildLabelChains`），取它在链中的前/后邻；
  ///  · 有前后邻 → 用两者连线方向（转角处自然过渡）；
  ///  · 只有一侧 → 用那一侧的方向；
  ///  · 孤立点 → 0°。
  static Map<String, double> _directionDegAt(List<MapLabel> labels,
      double baseLon, double baseLat, double scaleX, double scaleY) {
    final out = <String, double>{};
    List<double> xy(MapLabel l) =>
        [(l.lon - baseLon) * scaleX, (l.lat - baseLat) * scaleY];

    for (final chain in buildLabelChains(labels)) {
      if (chain.length < 2) continue;
      for (var i = 0; i < chain.length; i++) {
        final cur = xy(chain[i]);
        List<double>? prev = i > 0 ? xy(chain[i - 1]) : null;
        List<double>? next = i < chain.length - 1 ? xy(chain[i + 1]) : null;
        double dx, dy;
        if (prev != null && next != null) {
          // 转角处：前后邻连线，方向更稳
          dx = next[0] - prev[0];
          dy = next[1] - prev[1];
        } else if (next != null) {
          dx = next[0] - cur[0];
          dy = next[1] - cur[1];
        } else if (prev != null) {
          dx = cur[0] - prev[0];
          dy = cur[1] - prev[1];
        } else {
          continue;
        }
        if (dx.abs() < 1e-9 && dy.abs() < 1e-9) continue;
        out[chain[i].id] = math.atan2(dy, dx) * 180 / math.pi;
      }
    }
    return out;
  }


  ///
  /// [rotDeg]：旋转角（度）。**符号随线路方向**是现场图纸的惯例 ——
  /// 井/箱盖多为矩形，顺着杆路摆放才看得顺；原来固定 50=0，
  /// 结果所有井方向一致（用户反馈："井为什么方向一直是一个"）。
  ///
  /// [colorRgb]：**单个图块**的颜色覆盖（0xRRGGBB，0=跟随图层默认）。
  /// 用户口径："图标颜色不是统一颜色，每个图标点都可以自定义颜色"。
  /// R2000 写 62(ACI) + 420(真彩)；R12 只写 62。
  static void _appendInsert(
      _Ctx c, String layer, String name, double x, double y,
      {double sx = 1, double sy = 1, double rotDeg = 0, int colorRgb = 0}) {
    c.ent('INSERT', layer, 'AcDbBlockReference');
    // 角度归一到 [0,360)，避免 -0.0 之类
    var rot = rotDeg % 360;
    if (rot < 0) rot += 360;
    if (colorRgb != 0) {
      c.sb.write('62\n${_aciForRgb(colorRgb)}\n');
    }
    c.sb.write('2\n$name\n'
        '10\n${_fmt(x)}\n20\n${_fmt(y)}\n30\n0\n'
        '41\n${_fmt(sx)}\n42\n${_fmt(sy)}\n50\n${rot.toStringAsFixed(1)}\n');
    if (colorRgb != 0 && c.r2000) {
      c.sb.write('420\n${colorRgb & 0xFFFFFF}\n');
    }
  }

  // ================= 配线图（DXF 内自动生成） =================

  /// 配线图（设计院沿线画法，可选附加）：把杆路主干拉直成水平主线（里程轴），
  /// 箱体按其在主干上的投影里程挂在主线上方，分支深度决定纵向层级。
  /// 超过 500m 自动分图幅（每幅一条主线，纵向堆叠），返回绘图范围
  /// [maxX, minY, maxY]（本地坐标，供整体包围盒扩展）。
  static List<double> _appendWiringDiagram(
      _Ctx c,
      List<MapLabel> labels,
      double ox,
      double oyTop,
      double baseLon,
      double baseLat,
      double scaleX,
      double scaleY,
      DxfVersion version) {
    final roots = Topology.buildTree(labels);
    Topology.assignTitles(roots);
    final nodes = Topology.flatten(roots);

    // ---- 1. 主链提取：按 lineGroupId 建索引，取累计长度最长的一条链作主干 ----
    final groups = <String, List<MapLabel>>{};
    for (final l in labels) {
      if (l.lineGroupId.isEmpty) continue;
      groups.putIfAbsent(l.lineGroupId, () => []).add(l);
    }
    var trunk = <MapLabel>[];
    var trunkLen = 0.0;
    for (final g in groups.values) {
      if (g.length < 2) continue;
      if (g.every(isTrackPoint)) continue; // 轨迹链不当杆路主干
      var len = 0.0;
      for (var i = 1; i < g.length; i++) {
        len += _segDistance(g[i - 1], g[i]);
      }
      if (len > trunkLen) {
        trunkLen = len;
        trunk = g;
      }
    }
    if (trunk.length < 2) trunk = labels; // 兜底：无连线时全部点当主干

    // ---- 2. 主干里程：沿主链累计每杆里程（段距优先 distLabel，否则 haversine）----
    final cumMile = <double>[0.0];
    final trunkCart = <List<double>>[];
    for (var i = 0; i < trunk.length; i++) {
      final l = trunk[i];
      trunkCart.add([
        (l.lon - baseLon) * scaleX,
        (l.lat - baseLat) * scaleY,
      ]);
      if (i > 0) {
        cumMile.add(cumMile[i - 1] + _segDistance(trunk[i - 1], trunk[i]));
      }
    }

    // ---- 3. 箱体节点投影到主干：里程 → 横坐标 X，分支深度 → 纵向层级 ----
    for (final n in nodes) {
      var d = 0;
      for (var p = n.parent; p != null; p = p.parent) {
        d++;
      }
      n.y = d.toDouble();
      final p0 = [
        (n.src.lon - baseLon) * scaleX,
        (n.src.lat - baseLat) * scaleY,
      ];
      final proj = _projectOnChain(p0, trunkCart, cumMile);
      // proj[1] 是纸面单位垂距（trunkCart 已除比例），换算成实地米
      // 再与 200m 阈值比较（scaleY = 110540 / (比例/1000)）。
      final projDistM = proj[1] * 110540.0 / scaleY;
      if (projDistM <= 200) {
        n.x = proj[0];
      } else {
        n.x = n.parent?.x ?? 0;
      }
    }

    // ---- 4. 分图幅：每幅 500m，纵向堆叠间距 45m ----
    const bandW = 500.0;
    final totalMile = cumMile.isEmpty ? 0.0 : cumMile.last;
    final bandCount = math.max(1, (totalMile / bandW).ceil());
    var extMaxX = ox + bandW, extMinY = oyTop - 30, extMaxY = oyTop;

    for (var band = 0; band < bandCount; band++) {
      final xs = band * bandW;
      final xe = math.min(totalMile, xs + bandW);
      final mainY = oyTop - 25 - band * 45;
      // 主干粗线（按幅裁剪，宽 0.6）。横坐标一律用**里程**（与刻度、
      // 箱体 n.x 同口径）：旧实现拿 _clipChainByMile 返回的笛卡尔纸面
      // 坐标当里程用，1:3000 下主线只有刻度/箱体跨度的 1/3。
      final clipped = _clipChainByMile(cumMile, xs, xe);
      if (clipped.length >= 2) {
        final pts = [
          for (final m in clipped) [ox + m - xs, mainY]
        ];
        _appendPolyline(c, 'PeiXianTu', pts, width: 0.6, version: version);
      }
      // 沿线每杆位置画小刻度短线
      for (var i = 0; i < trunkCart.length; i++) {
        final mi = cumMile[i];
        if (mi < xs || mi > xe) continue;
        final x = ox + mi - xs;
        _appendLine(c, 'PeiXianTu', x, mainY - 2, x, mainY + 2);
      }
      // 图幅分幅线与标注
      if (bandCount > 1) {
        _text(c, 'PeiXianTu', ox, mainY + 8, 3,
            '第 ${band + 1}/$bandCount 幅（K${(xs / 1000).toStringAsFixed(1)}-K${(xe / 1000).toStringAsFixed(1)}）');
      }

      // 本幅内的箱体
      final inBand = nodes.where((n) => n.x >= xs && n.x <= xe).toList();
      // 防重叠：同深度按 X 排序，相邻间距 ≥ 20m；父 X ≤ 子 X - 10
      final byDepth = <int, List<TopoNode>>{};
      for (final n in inBand) {
        byDepth.putIfAbsent(n.y.toInt(), () => []).add(n);
      }
      for (final d in byDepth.keys) {
        final list = byDepth[d]!..sort((a, b) => a.x.compareTo(b.x));
        for (final n in list) {
          final p = n.parent;
          if (p != null && n.x < p.x + 10) n.x = p.x + 10;
        }
        for (var i = 1; i < list.length; i++) {
          if (list[i].x < list[i - 1].x + 20) list[i].x = list[i - 1].x + 20;
        }
      }

      // 箱体：挂接虚线 + 符号 + 名称/分光比
      for (final n in inBand) {
        final x = ox + n.x - xs;
        final y = mainY + 15 * n.y;
        if (n.y >= 1) {
          _appendDashedVLine(c, 'PeiXianTu', x, mainY + 1, y - 2.2);
        }
        _appendInsert(c, 'PeiXianTu', 'HZ_BOX', x, y);
        _appendTextCentered(c, 'PeiXianTu', x, y + 2.6, 2.8, n.title);
        if (n.sub.isNotEmpty) {
          _appendTextCentered(c, 'PeiXianTu', x, y - 3.6, 2.4, n.sub);
        }
        final note = n.src.note.trim();
        if (note.isNotEmpty) {
          _appendTextCentered(c, 'PeiXianTu', x, y - 6.4, 2.4, note);
        }
      }

      // 父子连线（同幅内才画）：竖-横-竖直角线，段上标注距离与光缆型号
      for (final n in inBand) {
        final p = n.parent;
        if (p == null) continue;
        if (p.x < xs || p.x > xe) continue; // 父在邻幅：跳过（避免跨幅乱线）
        final px = ox + p.x - xs, pyTop = mainY + 15 * p.y - 2.2;
        final cx = ox + n.x - xs, cyTop = mainY + 15 * n.y + 2.2;
        final midY = (pyTop + cyTop) / 2;
        if ((cx - px).abs() < 0.01) {
          _appendLine(c, 'PeiXianTu', px, pyTop, cx, cyTop);
        } else {
          _appendLine(c, 'PeiXianTu', px, pyTop, px, midY);
          _appendLine(c, 'PeiXianTu', px, midY, cx, midY);
          _appendLine(c, 'PeiXianTu', cx, midY, cx, cyTop);
        }
        final dist = GeoUtil.haversine(p.src.lat, p.src.lon, n.src.lat, n.src.lon);
        _text(c, 'PeiXianTu', cx + 2, midY + 1.2, 2.5, dist.toStringAsFixed(1),
            style: true);
        if (n.cable.isNotEmpty) {
          _text(c, 'PeiXianTu', cx + 2, midY - 2.2, 2.5, n.cable, style: true);
        }
      }

      if (ox + bandW > extMaxX) extMaxX = ox + bandW;
      final bandBottom = mainY - 15;
      if (bandBottom < extMinY) extMinY = bandBottom;
    }

    return [extMaxX, extMinY, extMaxY];
  }

  /// 把主干里程序列按区间 [xs, xe] 裁剪，返回本幅内的里程点序列
  /// `[起始里程, 途经杆里程…, 结束里程]`（拉直图横坐标即里程，
  /// 不再返回笛卡尔坐标，避免与刻度/箱体的里程口径混算）。
  static List<double> _clipChainByMile(
      List<double> cumMile, double xs, double xe) {
    if (cumMile.isEmpty || cumMile.last < xs || cumMile.first > xe) {
      return const [];
    }
    return [
      xs,
      for (final m in cumMile)
        if (m > xs && m < xe) m,
      xe,
    ];
  }

  /// 段距（标注优先口径）——唯一实现见 [GeoUtil.segLenLabelFirst]。
  /// 原先本文件自带一份拷贝，与 csv / archive_book 的同名私有方法逐字相同却各自演化。
  static double _segDistance(MapLabel a, MapLabel b) =>
      GeoUtil.segLenLabelFirst(a, b);

  /// 点到折线链的最近投影：返回 [投影里程, 垂距(米)]。
  /// chainPts 为笛卡尔坐标，cumMile 为每点累计里程。
  static List<double> _projectOnChain(List<double> p,
      List<List<double>> chainPts, List<double> cumMile) {
    var bestDist = double.infinity, bestMile = 0.0;
    for (var i = 1; i < chainPts.length; i++) {
      final s = chainPts[i - 1], e = chainPts[i];
      final dx = e[0] - s[0], dy = e[1] - s[1];
      final len2 = dx * dx + dy * dy;
      var t = 0.0;
      if (len2 > 1e-9) {
        t = ((p[0] - s[0]) * dx + (p[1] - s[1]) * dy) / len2;
        t = t.clamp(0.0, 1.0);
      }
      final qx = s[0] + t * dx, qy = s[1] + t * dy;
      final dist =
          math.sqrt((p[0] - qx) * (p[0] - qx) + (p[1] - qy) * (p[1] - qy));
      if (dist < bestDist) {
        bestDist = dist;
        bestMile = cumMile[i - 1] + t * (cumMile[i] - cumMile[i - 1]);
      }
    }
    return [bestMile, bestDist];
  }

  /// 竖直细虚线（短线段手工断开模拟）：x 固定，从 y1 到 y2（y2 > y1）。
  static void _appendDashedVLine(_Ctx c, String layer,
      double x, double y1, double y2) {
    if (y2 <= y1) return;
    const dash = 2.0, gap = 1.2;
    var y = y1;
    while (y < y2) {
      final ye = math.min(y + dash, y2);
      _appendLine(c, layer, x, y, x, ye);
      y = ye + gap;
    }
  }

  /// 近似居中 TEXT：汉字按全宽、字母数字按半宽估宽。
  /// 估算文字宽度（图纸单位）。中文按 1.0×字高，西文数字按 0.55×字高。
  static double _textWidthM(String text, double h) {
    var w = 0.0;
    for (final r in text.runes) {
      if (r < 0x2E80) {
        w += (r == 0x20) ? 0.3 * h : 0.55 * h;
      } else {
        w += 1.0 * h;
      }
    }
    return w;
  }

  static void _appendTextCentered(_Ctx c, String layer,
      double cx, double cy, double h, String text,
      {bool style = true,
      double? angle,
      bool liftAboveLine = false,
      _LabelPlacer? placer,
      bool allowShift = false}) {
    if (text.isEmpty) return;
    final w = _textWidthM(text, h);
    var px = cx, py = cy;
    if (placer != null) {
      // 避让：同名/相邻注记不叠字（商业出图的基本要求）。
      //
      // **允许挪位（v3.39）**：地名注记传 `allowShift: true`。旧实现只在
      // 正中心试一次，撞上就整条丢掉 —— 密集区里村名几乎全军覆没，
      // 正是用户说的"村庄名字经常没有"。商业地形图的做法是给几个候选
      // 位置依次试探（右/左/上/下/四角），第一处不压别的注记就落笔，
      // 名字至少能出现在附近，而不是消失。
      final cands = <List<double>>[
        [cx, cy],
        if (allowShift) ...[
          [cx + w * 0.5 + h * 0.8, cy],
          [cx - w * 0.5 - h * 0.8, cy],
          [cx, cy + h * 1.3],
          [cx, cy - h * 1.3],
          [cx + w * 0.5 + h * 0.6, cy + h * 1.1],
          [cx - w * 0.5 - h * 0.6, cy + h * 1.1],
          [cx + w * 0.5 + h * 0.6, cy - h * 1.1],
          [cx - w * 0.5 - h * 0.6, cy - h * 1.1],
        ],
      ];
      var ok = false;
      for (final p in cands) {
        if (placer.tryAdd(p[0], p[1], w, h, angleDeg: angle ?? 0,
            name: '')) {
          px = p[0];
          py = p[1];
          ok = true;
          break;
        }
      }
      if (!ok) return;
    }
    // 水平/垂直都交给 CAD 的 72=4（正中）对齐，不再手工估算偏移。
    _text(c, layer, px, py, h, text,
        style: style,
        centered: true,
        angle: angle,
        liftAboveLine: liftAboveLine);
  }

  // ---- 通用 ----

  /// DXF 段标注的距离数字：**不带单位**（图纸单位由图层设定，即米）。
  ///
  /// 直接委托 [GeoUtil.segDistText] —— 屏上段标与图纸段标必须是同一个字符串。
  /// 这里曾经自己写 `toStringAsFixed(1)`，于是 ≥1km 的长杆档在屏幕上写「埋1.05km」、
  /// 在图上写「埋1050.0」；随后又改成"自己调 stripDotZero 但保留 km 分支"，仍会分叉。
  /// 现在规则只剩一处，再想分叉也没有地方写了。
  static String _formatDistNoUnit(double m) => GeoUtil.segDistText(m);

  static double _pointToLineDistance(List<double> point, List<double> lineStart, List<double> lineEnd) {
    final double dx = lineEnd[0] - lineStart[0];
    final double dy = lineEnd[1] - lineStart[1];
    if (dx == 0 && dy == 0) {
      // lineStart and lineEnd are the same point
      return math.sqrt((point[0] - lineStart[0]) * (point[0] - lineStart[0]) +
          (point[1] - lineStart[1]) * (point[1] - lineStart[1]));
    }
    // 点到**线段**距离：投影参数钳制到 [0,1]，不用无限直线垂距
    // （投影落在段外时垂距低估偏离，抽稀会误删拐点；与 geo simplify 同口径）。
    final double t = (((point[0] - lineStart[0]) * dx +
                (point[1] - lineStart[1]) * dy) /
            (dx * dx + dy * dy))
        .clamp(0.0, 1.0);
    final double projectionX = lineStart[0] + t * dx;
    final double projectionY = lineStart[1] + t * dy;
    final double dxProj = point[0] - projectionX;
    final double dyProj = point[1] - projectionY;
    return math.sqrt(dxProj * dxProj + dyProj * dyProj);
  }

  static List<List<double>> _simplifyPath(List<List<double>> points, double tolerance) {
    if (points.length < 3) {
      return List.from(points);
    }
    final List<bool> markers = List.filled(points.length, false);
    markers[0] = true;
    markers[points.length - 1] = true;

    _simplifyPathRecursive(points, markers, 0, points.length - 1, tolerance);

    final List<List<double>> result = <List<double>>[];
    for (int i = 0; i < points.length; i++) {
      if (markers[i]) {
        result.add(points[i]);
      }
    }
    return result;
  }

  static void _simplifyPathRecursive(
      List<List<double>> points,
      List<bool> markers,
      int startIndex,
      int endIndex,
      double tolerance) {
    double maxDistance = 0.0;
    int index = 0;
    final List<double> startPoint = points[startIndex];
    final List<double> endPoint = points[endIndex];
    for (int i = startIndex + 1; i < endIndex; i++) {
      final double distance = _pointToLineDistance(points[i], startPoint, endPoint);
      if (distance > maxDistance) {
        maxDistance = distance;
        index = i;
      }
    }
    if (maxDistance > tolerance) {
      markers[index] = true;
      _simplifyPathRecursive(points, markers, startIndex, index, tolerance);
      _simplifyPathRecursive(points, markers, index, endIndex, tolerance);
    }
  }

  // ==================== 表段 / 对象段（版本 gate） ====================

  /// 写 TABLES 段：图层表 + 文字样式表。
  /// - R2000：表头/记录均写句柄 `5` + 属主 `330` + 子类标记 `100 AcDb*`；
  ///   图层追加 `370`（线宽 1/100mm）与 `420`（真彩）。
  /// - R12：维持原样（仅 `62`/`6`，无句柄/子类标记）。
  /// 竣工红（completionRed）时杆路/管廊 ACI 改 1。
  static void _appendTables(
      _Ctx c, DxfVersion version, bool completionRed,
      {Map<String, int> colorOverrides = const {}}) {
    final specs = DxfLayers.resolve(completionRed: completionRed);
    // 用户可配颜色：key = 图层名，value = 0xRRGGBB（或 0 = 不覆盖）。
    int? rgbOf(String layer) {
      final v = colorOverrides[layer];
      return (v == null || v == 0) ? null : v;
    }

    c.sb.write('0\nSECTION\n2\nTABLES\n');
    if (version == DxfVersion.r2000) {
      final layerTableH = c.h.next();
      c.sb.write('0\nTABLE\n2\nLAYER\n5\n$layerTableH\n330\n0\n'
          '100\nAcDbSymbolTable\n70\n${specs.length}\n');
      for (final s in specs) {
        final ov = rgbOf(s.name);
        final tc = ov ?? s.trueColor;
        // ACI 跟随真彩色的主色（R12 只有 ACI，靠它表现颜色）。
        final aci = ov == null ? s.aci : _aciForRgb(ov);
        c.sb.write('0\nLAYER\n5\n${c.h.next()}\n330\n$layerTableH\n'
            '100\nAcDbSymbolTableRecord\n100\nAcDbLayerTableRecord\n'
            '2\n${s.name}\n70\n0\n62\n$aci\n6\n${s.lineType}\n');
        c.sb.write('370\n${s.lineWeight}\n');
        if (tc != null) c.sb.write('420\n$tc\n');
      }
      c.sb.write('0\nENDTAB\n');
      final styleTableH = c.h.next();
      c.sb.write('0\nTABLE\n2\nSTYLE\n5\n$styleTableH\n330\n0\n'
          '100\nAcDbSymbolTable\n70\n2\n');
      c.sb.write('0\nSTYLE\n5\n${c.h.next()}\n330\n$styleTableH\n'
          '100\nAcDbSymbolTableRecord\n100\nAcDbTextStyleTableRecord\n'
          '2\nSimSun\n70\n0\n40\n0\n41\n1\n50\n0\n71\n0\n42\n3\n'
          '3\nsimsun.ttc\n4\n\n');
      // 路名专用宋体样式（ASCII 样式名避免编码问题；fontFile=宋体 simsun.ttc）。
      // 仅 DaoLu 层路名 TEXT 引用，其他文字样式保持不变。
      c.sb.write('0\nSTYLE\n5\n${c.h.next()}\n330\n$styleTableH\n'
          '100\nAcDbSymbolTableRecord\n100\nAcDbTextStyleTableRecord\n'
          '2\nSongTi\n70\n0\n40\n0\n41\n1\n50\n0\n71\n0\n42\n3\n'
          '3\nsimsun.ttc\n4\n\n');
      c.sb.write('0\nENDTAB\n0\nENDSEC\n');
    } else {
      c.sb.write('0\nTABLE\n2\nLAYER\n70\n${specs.length}\n');
      for (final s in specs) {
        final ov = rgbOf(s.name);
        final aci = ov == null ? s.aci : _aciForRgb(ov);
        c.sb.write('0\nLAYER\n2\n${s.name}\n70\n0\n62\n$aci\n6\n${s.lineType}\n');
      }
      c.sb.write('0\nENDTAB\n');
      c.sb.write('0\nTABLE\n2\nSTYLE\n70\n2\n');
      c.sb.write('0\nSTYLE\n2\nSimSun\n70\n0\n40\n0\n41\n1\n50\n0\n71\n0\n42\n3\n3\nsimsun.ttc\n4\n\n');
      c.sb.write('0\nSTYLE\n2\nSongTi\n70\n0\n40\n0\n41\n1\n50\n0\n71\n0\n42\n3\n3\nsimsun.ttc\n4\n\n');
      c.sb.write('0\nENDTAB\n0\nENDSEC\n');
    }
  }

  /// OBJECTS 段（R2000 必需）：根命名对象字典 + ACAD_GROUP 子字典。
  static void _appendObjectsSection(_Ctx c) {
    final root = c.h.next();
    final group = c.h.next();
    c.sb.write('0\nSECTION\n2\nOBJECTS\n');
    c.sb.write('0\nDICTIONARY\n5\n$root\n330\n0\n100\nAcDbDictionary\n281\n1\n'
        '3\nACAD_GROUP\n350\n$group\n');
    c.sb.write('0\nDICTIONARY\n5\n$group\n330\n$root\n100\nAcDbDictionary\n281\n1\n');
    c.sb.write('0\nENDSEC\n');
  }

  // ==================== 底图渲染（T3） ====================

  /// 渲染底图（建筑填充(可选)→建筑轮廓→道路双线描边→路名→地名），文字统一后置输出。
  /// 返回底图几何的整体包围盒 `[minX, minY, maxX, maxY]`（供图框/图签扩展）。
  ///
  /// **所有线宽/字号均由「纸面毫米 ÷ 1000 × 出图比例 [scale]」换算为图纸米数。**
  static List<double>? _appendBasemap(
    _Ctx c,
    BasemapData bm,
    DxfVersion version,
    int scale, {
    required double baseLon,
    required double baseLat,
    required double scaleX,
    required double scaleY,
    required bool layerRoads,
    required bool layerBuildingOutline,
    required bool buildingFill,
    required bool showMinorRoadNames,
    required bool layerPlaces,
    RoadStyle roadStyle = RoadStyle.hollow,
    double roadWidthScale = 1.0,

    /// **道路总宽度（纸面毫米）**。给了就用它，不再按等级推算。
    ///
    /// 用户口径："路的宽度可以自定义，道路的线宽永远是 0.000"。
    /// 空心模式下两条边线各偏移本值的一半；线宽组码一律不写（=0.000）。
    double? roadWidthMm,
  }) {
    final acc = _Ext(double.infinity, double.infinity, -double.infinity,
        -double.infinity);
    // 底图注记共用一套避让器：路名 / 建筑名 / 地名互不叠字。
    final placer = _LabelPlacer();

    // **路面胶囊带索引（v3.41）**：建筑推离与路口修剪共用，只建一次。
    // 空心模式下边线要做路口裁剪；任何模式下建筑都要躲开路面。
    _RoadTrim? roadTrim;
    if (layerRoads || buildingFill || layerBuildingOutline) {
      roadTrim = _buildRoadTrim(bm.roads, baseLon, baseLat, scaleX, scaleY,
          scale, roadWidthScale, roadWidthMm);
    }
    // 文字后置：使底图注记压在底图几何之上（CAD 中后画者在上层）。
    // 注意：整段底图（含其文字）都先于业务层写出，故业务层仍整体置顶（P0-5）。
    // 底图文字缓冲与主体共用句柄分配器（c.h），避免重复句柄。
    final labelBuf = StringBuffer();
    final lc = _Ctx(labelBuf, version, c.h);

    // —— 地名（DiMing 层，字号按级别）—— **必须最先占位**（v3.39）
    //
    // ## 为什么排在最前面
    // [_LabelPlacer] 是"先到先得"的：谁先登记谁占位，后来的重叠注记被丢弃。
    // 旧顺序是 建筑名 → 路名 → 地名，地名排在最后 —— 城市密集区里路名把
    // 位置占满，村名/镇名几乎全被 `tryAdd` 拒掉，用户看到的就是
    // **"村庄名字经常没有"**。地名是读图的第一要素，必须优先。
    //
    // 顺序改为 地名 → 路名 → 建筑名：级别高的地名（市/县/镇）先占，
    // 村/自然村次之，路名在剩余空间里排布，建筑名最后。
    //
    // 注：本段只登记占位并写入 [labelBuf]，输出仍是后置的 ——
    // CAD 里底图注记统一压在底图几何之上，视觉层序不受影响。
    if (layerPlaces) {
      // **按级别排序后再画**：市/镇名优先占位，村/自然村名让位，
      // 保证"重要的名字一定在图上"，不会被一堆小地名先占满。
      final ranked = List<PlaceFeature>.from(bm.places)
        ..sort((a, b) => _placeRank(a.level).compareTo(_placeRank(b.level)));
      for (final p in ranked) {
        final x = (p.lon - baseLon) * scaleX;
        final y = (p.lat - baseLat) * scaleY;
        final h = _mmOf(_placeFontMm(p.level), scale);
        // 撞位时允许挪到附近（`allowShift`）。
        //
        // **不做同名去重**：地名是"点位"而不是"线要素"，重名是常态
        // （信阳 6832 个自然村里「张庄」「李湾」各出现几十次，分属不同
        // 地方），按名字去重会把后出现的整片村名抹掉。路名才需要去重
        // （一条长路沿弧长每 200 米标一次，同名是同一个实体）。
        _appendTextCentered(lc, 'DiMing', x, y, h, p.name,
            placer: placer, allowShift: true);
        acc.add(x, y);
      }
    }

    // 建筑遮挡索引（v3.51）：建筑确实被画出时才建，供道路边线裁剪。
    _BuildingClip? buildingClip;

    // —— 建筑（先填充成块、再轮廓；文字后置）——
    if (buildingFill || layerBuildingOutline) {
      // **建筑躲开路面**（v3.30 引入，v3.41 修正启用条件）。
      //
      // 用户口径："道路穿建筑而过" —— 默认导出时建筑整个压在路面上。
      //
      // 语义：路面在线性符号里只占一条线宽，但真实路面占了 land 宽度。
      // 这里把建筑按"建筑质心 → 最近路面点"的方向整体推开，推到刚好
      // 让开路面（半宽 + 0.3mm 印刷余量）。
      //
      // v3.41 的关键修正：旧实现只在 `roadWidthScale > 1`（用户手动加宽）
      // 时才启用，于是**默认配置下建筑完全不推离**。新实现无条件做，判据
      // 改成几何事实（质心是否落在路面内），与"是否加宽"解耦。
      //
      // 仍取近似（够用且快）：方向用质心方向、整栋统一平移，避免逐顶点
      // 推导致建筑变形；推出量超过 6mm 纸面就放弃（数据本身有问题时不动）。
      final ringsPerBld = <List<List<List<double>>>>[];
      for (final b in bm.buildings) {
        var rings = _toCartRings(b, baseLon, baseLat, scaleX, scaleY);
        final trim = roadTrim;
        if (trim != null && rings.isNotEmpty) {
          rings = _pushBuildingOffRoads(rings, trim);
        }
        ringsPerBld.add(rings);
        for (final ring in rings) {
          for (final p in ring) {
            acc.add(p[0], p[1]);
          }
        }
      }
      buildingClip = _BuildingClip(
          [for (final rings in ringsPerBld) ...rings]);
      if (buildingFill) {
        for (final rings in ringsPerBld) {
          if (rings.isEmpty) continue;
          _appendBuildingFill(c, rings, version);
        }
      }
      if (layerBuildingOutline) {
        for (var i = 0; i < ringsPerBld.length; i++) {
          final rings = ringsPerBld[i];
          for (final ring in rings) {
            if (ring.length >= 3) {
              _appendPolyline(c, 'JianZhu', ring,
                  closed: true, version: version);
            }
          }
          final b = bm.buildings[i];
          if (b.name.isNotEmpty && rings.isNotEmpty) {
            final o = rings.first;
            var cx = 0.0, cy = 0.0;
            for (final p in o) {
              cx += p[0];
              cy += p[1];
            }
            cx /= o.length;
            cy /= o.length;
            final h = _mmOf(1.6, scale); // 建筑名 1.6mm
            _appendTextCentered(lc, 'JianZhu', cx, cy, h, b.name,
                placer: placer);
          }
        }
      }
    }

    // —— 道路（单线/双线可选，按等级分级；路名居中标注可按等级过滤）——
    //
    // **路口修剪（v3.41）**：空心双线模式先统一把全部路面收成"胶囊带索引"，
    // 再逐条画；画的时候把落在别家路面里的边线段裁掉。旧实现每条路各自画两条
    // 偏移线、从不与相邻道路求交，于是每个路口都有四条边线穿过去 —— 这就是
    // 用户说的"交叉口衔接处多余的没有修剪掉"。
    if (layerRoads) {
      final trim = roadStyle == RoadStyle.hollow ? roadTrim : null;
      // v3.43：中心线完全重合的重复道路不画第二遍（否则出现"多余的线"）
      final dropped = roadTrim?.dropped ?? const <int>{};
      // v3.53：空心模式边线先收集、后统一处理再写出——近重合
      // 边线合并（双源残留的贴边双线）与路口转角封口都要看
      // 全图边线集合，逐条画时做不了。空心模式下 _appendRoadDualAndCenter
      // 只往 c 写 DaoLuBian（路名走 lc 缓冲后置），延后写出
      // 不改变实体相对顺序。
      final edgeSink =
          roadStyle == RoadStyle.hollow ? <List<List<double>>>[] : null;
      for (var ri = 0; ri < bm.roads.length; ri++) {
        if (dropped.contains(ri)) continue;
        _appendRoadDualAndCenter(c, lc, bm.roads[ri], baseLon, baseLat, scaleX,
            scaleY, scale, version, acc, showMinorRoadNames, placer,
            roadStyle: roadStyle, roadWidthScale: roadWidthScale,
            roadWidthMm: roadWidthMm, trim: trim, roadIdx: ri,
            buildingClip: buildingClip, edgeSink: edgeSink);
      }
      if (edgeSink != null) {
        var edges = _dedupeEdgeLines(edgeSink);
        edges = _suppressInnerParallelEdges(edges);
        edges = _cleanRoadEdges(edges);
        edges = _closeEdgeCorners(edges, buildingClip);
        edges = _joinAndFilletEdges(edges);
        for (final e in edges) {
          _appendPolyline(c, 'DaoLuBian', e, version: version);
        }
      }
    }

    // —— 周边要素：电力线（DianLi，橙）/ 水系沟渠（ShuiXi，蓝）——
    // 通信线路设计必须与电力杆线的交越/平行关系一起看，过河过沟也要有参照。
    if (bm.extras.isNotEmpty) {
      for (final e in bm.extras) {
        final layer = e.kind == 'power' ? 'DianLi' : 'ShuiXi';
        final pts = <List<double>>[];
        for (final pt in e.pts) {
          pts.add([(pt[1] - baseLon) * scaleX, (pt[0] - baseLat) * scaleY]);
        }
        if (pts.length >= 2) {
          _appendPolyline(c, layer, pts, version: version);
          for (final q in pts) {
            acc.add(q[0], q[1]);
          }
        }
      }
    }

    // 底图内部文字统一后置输出（底图几何之上；整体仍先于业务层写出）
    c.sb.write(labelBuf.toString());

    if (acc.minX > acc.maxX || acc.minY > acc.maxY) return null;
    return [acc.minX, acc.minY, acc.maxX, acc.maxY];
  }

  /// 把被路面压住的建筑整体推出路面（v3.41 重写）。
  ///
  /// **为什么重写**：旧实现只在 `roadWidthScale > 1`（用户手动加宽）时才启用，
  /// 默认配置下 `delta = halfNow - halfDef = 0`，判据 `delta <= 1e-6 → continue`
  /// 把所有路段都跳过了 —— 于是**默认导出时建筑完全不推离**，道路直接压在建筑上。
  /// 用户看到的"道路穿建筑而过"就是这么来的。
  ///
  /// 新判据不依赖"是否加宽"，而是几何事实：质心到最近中心线的距离若小于
  /// `halfW + margin`，说明建筑压进路面（或贴得太紧），沿"路面 → 质心"方向
  /// 推出到刚好让开为止。`margin` 取 0.3mm 纸面，留出印刷时两条线不粘在一起。
  ///
  /// 推出量超过 6mm 纸面就不动：最宽等级 trunk 半宽 0.90mm，即使 roadWidthScale=3
  /// 也只有 2.7mm，需要推 6mm 以上的情况只可能是数据本身把建筑画在路中央，
  /// 整栋硬挪反而制造更大的错位。
  /// 把压在路面上的建筑整体推离路面（v3.48 重写）。
  ///
  /// ## 旧实现为什么不管用
  /// 旧版只用**环集合质心**找最近路面带：质心在楼中间，大建筑
  /// （实测 b42 是 19×36 图纸单位 ≈ 57×108 米）的质心离边线很远，
  /// 即使外沿整段压在道路上，`need = halfW + margin - d` 也一直是负的，
  /// 于是**一栋都不推**。
  ///
  /// 实测 98989.dxf：68 栋里有 27 栋存在顶点距边线 < 0.5 单位（压路），
  /// 旧逻辑只覆盖其中 11 栋，**另 16 栋始终压在路上**。
  ///
  /// ## 现在的判据
  /// 逐**顶点**找最近路面带，取"需要推开量"最大的一处作为整体位移：
  ///  · `need = band.halfW + margin - d`（纸面单位）；
  ///  · 方向 = 从最近中心线点指向该顶点；
  ///  · 位移量超过 [maxPush] 就放弃（说明是跨路的大地块，强行平移会更糟）。
  static List<List<List<double>>> _pushBuildingOffRoads(
    List<List<List<double>>> rings,
    _RoadTrim trim,
  ) {
    if (rings.isEmpty || trim.bands.isEmpty) return rings;

    const margin = 0.3; // 纸面毫米
    const maxPush = 4.0; // 超过这个位移量说明不是"贴边"，别硬推

    var bestNeed = 0.0;
    var pushX = 0.0, pushY = 0.0;

    for (final ring in rings) {
      for (final p in ring) {
        final vx = p[0], vy = p[1];
        for (final c in trim.grid.near3(vx, vy)) {
          final band = trim.bands[c[0]];
          if (band.halfW <= 1e-6) continue;
          final a = band.pts[c[1]], b = band.pts[c[1] + 1];
          final dx = b[0] - a[0], dy = b[1] - a[1];
          final l2 = dx * dx + dy * dy;
          if (l2 < 1e-12) continue;
          var s = ((vx - a[0]) * dx + (vy - a[1]) * dy) / l2;
          if (s < 0) s = 0;
          if (s > 1) s = 1;
          final qx = a[0] + dx * s, qy = a[1] + dy * s;
          final ddx = vx - qx, ddy = vy - qy;
          final d = math.sqrt(ddx * ddx + ddy * ddy);
          final need = band.halfW + margin - d;
          if (need <= bestNeed) continue;
          bestNeed = need;
          if (d > 1e-9) {
            pushX = ddx / d * need;
            pushY = ddy / d * need;
          } else {
            // 顶点正压在中心线上：沿法向推开
            final l = math.sqrt(l2);
            pushX = -dy / l * need;
            pushY = dx / l * need;
          }
        }
      }
    }

    if (bestNeed <= 1e-6) return rings;
    final pushLen = math.sqrt(pushX * pushX + pushY * pushY);
    if (pushLen > maxPush) return rings;

    return [
      for (final ring in rings)
        [
          for (final p in ring) [p[0] + pushX, p[1] + pushY]
        ]
    ];
  }

  static void _appendRoadDualAndCenter(
    _Ctx c,
    _Ctx lc,
    RoadPoly rp,
    double baseLon,
    double baseLat,
    double scaleX,
    double scaleY,
    int scale,
    DxfVersion version,
    _Ext acc,
    bool showMinorRoadNames,
    _LabelPlacer placer, {
    RoadStyle roadStyle = RoadStyle.hollow,
    double roadWidthScale = 1.0,

    /// **道路总宽度（纸面毫米）**。给了就用它，不再按等级推算。
    ///
    /// 用户口径："路的宽度可以自定义，道路的线宽永远是 0.000"。
    /// 空心模式下两条边线各偏移本值的一半；线宽组码一律不写（=0.000）。
    double? roadWidthMm,

    /// 路口修剪上下文（v3.41）。非空且为空心模式时，左右边线会按
    /// "落在别家路面内"的区间切开，避免四条边线在路口互相穿透。
    _RoadTrim? trim,

    /// 建筑遮挡索引（v3.51）。非空时边线再按建筑裁剪一次，
    /// 进入建筑内部或沿立面重合的部分不画。
    _BuildingClip? buildingClip,

    /// 本路在 `trim.bands` 中的下标（用于排除自身）。
    int roadIdx = -1,

    /// 边线收集器（v3.53）。非空时空心模式的 DaoLuBian 边线
    /// 不直接写出，而是收进此列表，由调用方在全部道路画完后
    /// 统一做近重合边线合并 + 转角封口再写出（见
    /// [_dedupeEdgeLines] / [_closeEdgeCorners]）。
    List<List<List<double>>>? edgeSink,
  }) {
    final cart = <List<double>>[
      for (final p in rp.pts) [(p[1] - baseLon) * scaleX, (p[0] - baseLat) * scaleY]
    ];
    // 按等级分档简化（主干细容差保留形态，小路大容差瘦身，N4）。
    //
    // ⚠️ 容差是"米"，而 cart 已是"图纸单位"（v3.13 起 1 单位 = 比例/1000 米）。
    // 不换算的话，1:3000 下容差会被放大 3 倍解读 —— 主干道会被削得过头。
    final unitsPerMeter = scale / 1000.0;
    final simp = _simplifyPath(cart, _roadTolM(rp.grade) / unitsPerMeter);
    if (simp.length < 2) return;

    // 道路绘制（v3.30）。
    //
    // 用户口径："有的是双线，我只要单线" + "导出的道路太窄"。
    //  · single      → 一条中心线，用 polyline 全局宽度表达路宽（实心路面）
    //  · doubleLine  → 旧行为：左右两条描边线
    // 路宽来源优先级：显式 roadWidthMm > 等级默认 × roadWidthScale
    final halfW = roadWidthMm != null
        ? _mmOf(roadWidthMm, scale) / 2
        : _roadHalfWidthM(rp.grade, scale) * roadWidthScale;
    if (roadStyle == RoadStyle.solid) {
      // 实心带：一条中心线 + 全局宽度
      final w = halfW * 2;
      _appendPolyline(c, 'DaoLu', simp,
          width: w > 1e-6 ? w : 0, version: version);
    } else if (roadStyle == RoadStyle.hairline) {
      // 细线：零宽度单线
      _appendPolyline(c, 'DaoLu', simp, version: version);
    } else if (halfW > 1e-6) {
      // 空心（默认）：左右两条平行边线，中间不填充。
      //
      // **斜接补偿（v3.41）**：旧 `_offsetPolyline` 用"两侧法向归一化均值"平移，
      // 90° 弯处边线到中心线的垂距只剩 71%（=cos45°），边线变窄压线 —— 这就是
      // 用户说的"还有一点点偏差"。`_offsetPolylineMiter` 按 1/cos(θ/2) 放大。
      final left = _offsetPolylineMiter(simp, halfW);
      final right = _offsetPolylineMiter(simp, -halfW);
      if (trim != null && roadIdx >= 0) {
        // **碎段合并**（v3.34.2）：路口修剪会把一条边线切成多段，
        // 加上内置路网 13 万条的密度，图面上会冒出大量小短线。
        // 这里把首尾相接、方向连续的段接回去，再接不上的丢掉。
        // v3.51：路面修剪后、合并前再按建筑裁剪（建筑遮挡边线）。
        List<List<List<double>>> clean(List<List<double>> edge) {
          var segs = _clipRoadEdge(edge, trim, roadIdx, halfW);
          if (buildingClip != null) {
            segs = _clipSegsAgainstBuildings(segs, buildingClip);
          }
          return _mergeEdgeSegments(segs);
        }

        for (final seg in clean(left)) {
          if (edgeSink != null) {
            edgeSink.add(seg);
          } else {
            _appendPolyline(c, 'DaoLuBian', seg, version: version);
          }
        }
        for (final seg in clean(right)) {
          if (edgeSink != null) {
            edgeSink.add(seg);
          } else {
            _appendPolyline(c, 'DaoLuBian', seg, version: version);
          }
        }
      } else {
        if (left.length >= 2) {
          if (edgeSink != null) {
            edgeSink.add(left);
          } else {
            _appendPolyline(c, 'DaoLuBian', left, version: version);
          }
        }
        if (right.length >= 2) {
          if (edgeSink != null) {
            edgeSink.add(right);
          } else {
            _appendPolyline(c, 'DaoLuBian', right, version: version);
          }
        }
      }
    }

    for (final p in simp) {
      acc.add(p[0], p[1]);
    }

    // 路名等级过滤：只过滤注记，**几何（DaoLuBian）一律保留**。
    final isMajor = switch (rp.grade) {
      RoadGrade.trunk ||
      RoadGrade.primary ||
      RoadGrade.secondary ||
      RoadGrade.tertiary ||
      RoadGrade.residential => true,
      RoadGrade.service || RoadGrade.other => false,
    };
    if (rp.name.isNotEmpty && (isMajor || showMinorRoadNames)) {
      _appendRoadName(lc, rp.name, simp, rp.grade, scale, halfW, placer);
    }
  }

  /// 路名注记：**置于道路中心线上（即双线描边之间）**，字号 clamp 进双线间隙，
  /// 沿弧长每约 200 米一处（均匀分布），宋体（SongTi 样式），旋转不倒立。
  static void _appendRoadName(_Ctx lc, String name,
      List<List<double>> pts, RoadGrade grade, int scale, double halfW,
      _LabelPlacer placer) {
    // **字高与路宽脱钩（v3.34）**
    //
    // 旧实现把字高 clamp 进双线间隙（0.6×2×半宽），1:3000 下 residential
    // 只剩 0.43mm —— 图上根本看不清，看起来就是"路名排版乱、字体大小不一"。
    // 商业地形图的做法是：路名固定按等级字号，骑在路面上方，不塞进线间。
    final h = _roadLabelM(grade, scale);
    if (h < _mmOf(0.8, scale)) return;
    var totalLen = 0.0;
    for (var i = 1; i < pts.length; i++) {
      final dx = pts[i][0] - pts[i - 1][0];
      final dy = pts[i][1] - pts[i - 1][1];
      totalLen += math.sqrt(dx * dx + dy * dy);
    }
    if (totalLen < 1e-6) return;
    // 每约 200 米一处：n 处均匀分布，第 i 处（i=1..n）在弧长 totalLen*(2i-1)/(2n)
    //（n=1 时正好中点）
    // 每约 200 **米**一处：n 处均布，第 i 处在弧长 totalLen*(2i-1)/(2n)（n=1 时中点）。
    //
    // 注意：pts 是**图纸单位**（v3.13 起 1 单位 = 比例/1000 米），
    // 所以「200 米」要先换算成图纸单位；否则 1:3000 下会被当成
    // 200 单位 = 600 米，路名数量会少 3 倍。
    final spacingUnits = 200.0 / (scale / 1000.0);
    var n = math.max(1, (totalLen / spacingUnits).round());
    // 有名道路：把处数压到同名上限（v3.40）。
    //
    // 只靠 placer 的同名限次还不够——那会让接受的 3 处全挤在起点附近
    // （循环从 i=1 往后走，前三处就吃满配额）。先把 n 压到 3，
    // 三处就均布在 1/6、1/2、5/6 弧长处：两头看得见、中间也看得见，
    // 这才是一条路穿整幅图该有的标注位置。
    if (name.isNotEmpty && n > _LabelPlacer.maxPerName) {
      n = _LabelPlacer.maxPerName;
    }
    var walked = 0.0; // 已走过弧长
    var idx = 1;
    for (var i = 1; i < pts.length && idx <= n; i++) {
      final s = pts[i - 1];
      final e = pts[i];
      final dx = e[0] - s[0], dy = e[1] - s[1];
      final segLen = math.sqrt(dx * dx + dy * dy);
      while (idx <= n) {
        final target = totalLen * (2 * idx - 1) / (2 * n);
        if (target > walked + segLen) break;
        final t = segLen > 1e-9 ? (target - walked) / segLen : 0.0;
        final px = s[0] + dx * t;
        final py = s[1] + dy * t;
        // 旋转不倒立：>90 或 <-90 时 +180
        var angle = math.atan2(dy, dx) * 180 / math.pi;
        if (angle > 90 || angle < -90) angle += 180;
        // 沿**法线**平移半个路宽 + 0.7 字高：字压在路面上方，不压线、不入线间
        final len = math.sqrt(dx * dx + dy * dy);
        final nx = len > 1e-9 ? -dy / len : 0.0;
        final ny = len > 1e-9 ? dx / len : 1.0;
        final off = halfW + h * 0.7;
        final tx = px + nx * off;
        final ty = py + ny * off;
        // name 必须传：同名限次（_LabelPlacer.maxPerName）靠它生效。
        // 旧版没传 → 一条「320省道」在全境标了 514 次，就是用户说的"乱七八糟"。
        if (placer.tryAdd(tx, ty, _textWidthM(name, h), h,
            angleDeg: angle, name: name)) {
          _text(lc, 'DaoLu', tx, ty, h, name,
              angle: angle, styleName: 'SongTi', centered: true);
        }
        idx++;
      }
      walked += segLen;
    }
  }

  /// 建筑环 → 笛卡尔坐标环（丢弃 <3 点的环）。
  static List<List<List<double>>> _toCartRings(BuildingPoly b, double baseLon,
      double baseLat, double scaleX, double scaleY) {
    final out = <List<List<double>>>[];
    for (final ring in b.rings) {
      if (ring.length < 3) continue;
      out.add([
        for (final p in ring) [(p[1] - baseLon) * scaleX, (p[0] - baseLat) * scaleY]
      ]);
    }
    return out;
  }

  /// 建筑填充：R2000=`HATCH`（SOLID 图案，外环+孔）；R12=`SOLID` 三角近似（忽略孔）。
  static void _appendBuildingFill(_Ctx c,
      List<List<List<double>>> rings, DxfVersion version) {
    if (rings.isEmpty) return;
    final outer = rings.first;
    if (outer.length < 3) return;
    if (version == DxfVersion.r2000) {
      _appendHatch(c, 'JianZhuFill', rings);
    } else {
      _appendSolidFill(c, outer);
    }
  }

  /// R2000 HATCH（SOLID 图案）：以各环为多段线边界路径写入 `JianZhuFill`。
  static void _appendHatch(
      _Ctx c, String layer, List<List<List<double>>> rings) {
    final paths = <List<List<double>>>[
      for (final r in rings)
        if (r.length >= 3) r
    ];
    if (paths.isEmpty) return;
    c.ent('HATCH', layer, 'AcDbHatch');
    // v3.42：建筑填充改**纯白**（用户要求）。ACI 7 = 黑白翻转色，
    // 再叠 420 真彩 0xFFFFFF 锁定为白，避免某些查看器把 7 画成黑。
    c.sb.write('62\n7\n420\n16777215\n2\nSOLID\n'
        '70\n1\n71\n0\n91\n${paths.length}\n');
    for (final path in paths) {
      // 92=7（External|Polyline|Derived），72=无凸度，73=闭合，93=顶点数
      c.sb.write('92\n7\n72\n0\n73\n1\n93\n${path.length}\n');
      for (final p in path) {
        c.sb.write('10\n${_fmt(p[0])}\n20\n${_fmt(p[1])}\n');
      }
      c.sb.write('97\n0\n');
    }
    c.sb.write('75\n0\n76\n1\n');
  }

  /// R12 SOLID 三角近似填充（耳切三角化，逐三角形写 SOLID 四顶点实体）。
  static void _appendSolidFill(_Ctx c, List<List<double>> ring) {
    for (final t in _triangulate(ring)) {
      if (t.length < 3) continue;
      _appendSolidTri(c, 'JianZhuFill', t[0], t[1], t[2]);
    }
  }

  /// 单个三角形 → SOLID（10/11/12 为三顶点，13 取第 3 点成退化四边形）。
  static void _appendSolidTri(_Ctx c, String layer,
      List<double> a, List<double> b, List<double> d) {
    c.ent('SOLID', layer, 'AcDbTrace');
    c.sb.write('10\n${_fmt(a[0])}\n20\n${_fmt(a[1])}\n30\n0\n'
        '11\n${_fmt(b[0])}\n21\n${_fmt(b[1])}\n31\n0\n'
        '12\n${_fmt(d[0])}\n22\n${_fmt(d[1])}\n32\n0\n'
        '13\n${_fmt(d[0])}\n23\n${_fmt(d[1])}\n33\n0\n');
  }

  /// 多边形耳切三角化（自研纯 Dart）：先归一到逆时针，再逐耳裁出三角形。
  static List<List<List<double>>> _triangulate(List<List<double>> poly) {
    final pts = <List<double>>[];
    for (final p in poly) {
      if (pts.isEmpty || _dist2(pts.last, p) > 1e-12) pts.add(p);
    }
    if (pts.length >= 2 && _dist2(pts.first, pts.last) < 1e-12) {
      pts.removeLast();
    }
    final n = pts.length;
    if (n < 3) return const [];
    // 有向面积 → 统一为逆时针（凸顶点 cross > 0）
    var area2 = 0.0;
    for (var i = 0; i < n; i++) {
      final j = (i + 1) % n;
      area2 += pts[i][0] * pts[j][1] - pts[j][0] * pts[i][1];
    }
    final p2 = area2 < 0 ? pts.reversed.toList() : pts;
    final idx = List<int>.generate(n, (i) => i);
    final out = <List<List<double>>>[];
    var guard = 0;
    while (idx.length > 3 && guard < n * n) {
      guard++;
      var earFound = false;
      for (var i = 0; i < idx.length; i++) {
        final im = idx[(i - 1 + idx.length) % idx.length];
        final ic = idx[i];
        final ip = idx[(i + 1) % idx.length];
        final a = p2[im], b = p2[ic], cb = p2[ip];
        if (_cross(a, b, cb) <= 0) continue; // 凹顶点，跳过
        var contains = false;
        for (final k in idx) {
          if (k == im || k == ic || k == ip) continue;
          if (_inTri(p2[k], a, b, cb)) {
            contains = true;
            break;
          }
        }
        if (contains) continue;
        out.add([a, b, cb]);
        idx.removeAt(i);
        earFound = true;
        break;
      }
      if (!earFound) break; // 病态多边形：终止，保留已裁结果
    }
    if (idx.length == 3) {
      out.add([p2[idx[0]], p2[idx[1]], p2[idx[2]]]);
    }
    return out;
  }

  static double _cross(List<double> a, List<double> b, List<double> c) =>
      (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);

  static bool _inTri(List<double> p, List<double> a, List<double> b,
      List<double> c) {
    final d1 = _cross(a, b, p);
    final d2 = _cross(b, c, p);
    final d3 = _cross(c, a, p);
    final hasNeg = d1 < 0 || d2 < 0 || d3 < 0;
    final hasPos = d1 > 0 || d2 > 0 || d3 > 0;
    return !(hasNeg && hasPos);
  }

  static double _dist2(List<double> a, List<double> b) {
    final dx = a[0] - b[0], dy = a[1] - b[1];
    return dx * dx + dy * dy;
  }

  // ---- 纸面毫米 → 图纸单位（唯一换算入口）----

  /// 纸面毫米 → 图纸单位。
  ///
  /// ## 口径（按用户插件的实际行为对齐，v3.12）
  /// **1 纸面毫米 = 1 图纸单位**，与出图比例无关。
  ///
  /// 依据：解析用户插件产出的 `66.dxf` 实测 ——
  ///   · 字高 2.5   （插件设置里"字高 2.5"）
  ///   · 块按 xscale=1.0 插入（块本身 3.0 单位见方）
  ///   · 线宽 0.5
  /// 三者都是"图纸单位 = 设置里的毫米数"，没有乘任何比例因子。
  ///
  /// ## 旧口径为什么错
  /// 原实现是 `mm / 1000 * scale`：把 1 纸面毫米当成"1 米 × 比例"，
  /// 1:3000 时放大 3 倍 → 字高 7.5、块缩放 3.0，与插件画的差整整 3 倍
  /// （用户原话"差了好多"）。
  ///
  /// ## 关于"米"的说明
  /// 本导出器的坐标单位是**米**（本地平面投影），以往为了"纸面毫米"去乘
  /// 比例。但用户插件、以及现场照它出的图，都直接把图纸单位当毫米用
  /// （CAD 里按 1:1 画、打印时再设比例）。这里跟随用户口径：
  /// 尺寸数值 = 纸面毫米数，直接用。
  static double _mmOf(double mm, int scale) => mm;

  static double _roadHalfWidthM(RoadGrade g, int scale) =>
      _mmOf(_roadHalfWidthMm(g), scale);
  static double _roadLabelM(RoadGrade g, int scale) =>
      _mmOf(_roadLabelMm(g), scale);

  /// 等级 → 半宽（纸面毫米）。
  ///
  /// ## 历史
  /// v3.9.5 整体放大一倍（"路有点窄"）；v3.34.3 再放大 2.5 倍。
  ///
  /// ## 为什么 v3.34.3 又放大
  /// 用户："道路绝对有重复的"。实测其 dxf：49 条边线里 33 组等长线对，
  /// 间距集中在 **1.000 图纸单位**，而整幅杆路跨 344 单位。
  /// 1/344 ≈ 0.3% —— CAD 里缩放后两条边线糊成一条，看着就是"重复线"。
  ///
  /// 空心路幅的边线间距 = 2×半宽，所以半宽必须够大，两条线才分得开。
  /// 下面按"1:3000 的 A3 图上肉眼可辨"取值（纸面毫米，_mmOf 恒等）：
  /// 全宽 trunk 4.5 / residential 1.8 / service 1.2。
  static double _roadHalfWidthMm(RoadGrade g) => switch (g) {
        RoadGrade.trunk => 2.25,
        RoadGrade.primary => 1.90,
        RoadGrade.secondary => 1.50,
        RoadGrade.tertiary => 1.25,
        RoadGrade.residential => 0.90,
        RoadGrade.service => 0.60,
        RoadGrade.other => 0.50,
      };

  /// 等级 → 路名字号（纸面毫米）。
  static double _roadLabelMm(RoadGrade g) => switch (g) {
        RoadGrade.trunk => 2.0,
        RoadGrade.primary => 1.9,
        RoadGrade.secondary => 1.7,
        RoadGrade.tertiary => 1.5,
        RoadGrade.residential => 1.3,
        RoadGrade.service => 1.0,
        RoadGrade.other => 1.0,
      };

  /// 等级 → 简化容差（米，N4：主干细、小路粗）。
  static double _roadTolM(RoadGrade g) => switch (g) {
        RoadGrade.trunk => 0.5,
        RoadGrade.primary => 0.6,
        RoadGrade.secondary => 0.8,
        RoadGrade.tertiary => 1.0,
        RoadGrade.residential => 1.5,
        RoadGrade.service => 2.0,
        RoadGrade.other => 2.0,
      };

  /// 地名级别 → 优先级（数字小的先占位）。
  static int _placeRank(PlaceLevel l) => switch (l) {
        PlaceLevel.city => 0,
        PlaceLevel.town => 1,
        PlaceLevel.suburb => 2,
        PlaceLevel.village => 3,
        PlaceLevel.neighbourhood => 4,
        PlaceLevel.residential => 5,
        PlaceLevel.hamlet => 6,
      };

  /// 地名级别 → 字号（纸面毫米）。
  static double _placeFontMm(PlaceLevel l) => switch (l) {
        PlaceLevel.city => 2.8,
        PlaceLevel.suburb => 2.5,
        PlaceLevel.neighbourhood => 2.2,
        PlaceLevel.residential => 2.2,
        PlaceLevel.town => 2.2,
        PlaceLevel.village => 2.2,
        PlaceLevel.hamlet => 1.8,
      };
}
