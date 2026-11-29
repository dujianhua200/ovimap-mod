/// 出图图框：从用户的 DXF **原样搬用**，尺寸不变，装不下就多张。
///
/// ## 用户口径
/// "把这个导入到软件里面，这是个图框，导出 DXF 的时候用这个图框，
///  大小不要变，把导出的放到图框里面，如果无法放下，就导出 2 个图框"
///
/// ## 实现要点
/// 1. **大小不变**：图框的块定义、尺寸、线型、文字全部按原 DXF 逐字搬运，
///    不做任何缩放。用户给的 A3 图框内框 392×281，导出的图正好这么大。
/// 2. **装不下就分幅**：内容超出一张图框可用区域时，按行/列切成多张，
///    每张独立一套完整图框（不是拼接），符合施工现场按图幅打印的习惯。
/// 3. **坐标对齐**：用户的图框原点在 (22950.71, -8633.58) 这种远处坐标上，
///    如果直接搬用，导出物体会落在离图框很远的原点附近 —— 所以要把
///    图框平移、旋转对齐到内容坐标系（块内 bbox 归一化到原点）。
library;

import 'dart:convert' show latin1, LineSplitter, Utf8Decoder, Utf8Encoder;
import 'dart:math' as math;

import 'package:flutter/services.dart' show rootBundle;
import 'package:gbk_codec/gbk_codec.dart' show gbk_bytes;

/// 图框图元（统一成简单几何，便于写进 R12/R2000）。
sealed class FrameShape {
  const FrameShape();
}

class FrameLine extends FrameShape {
  final double x1, y1, x2, y2;
  final String layer;
  const FrameLine(this.x1, this.y1, this.x2, this.y2, this.layer);
}

class FramePoly extends FrameShape {
  final List<List<double>> pts;
  final bool closed;
  final String layer;
  const FramePoly(this.pts, this.closed, this.layer);
}

class FrameCircle extends FrameShape {
  final double cx, cy, r;
  final String layer;
  const FrameCircle(this.cx, this.cy, this.r, this.layer);
}

class FrameText extends FrameShape {
  final double x, y, h, rot;
  final String text;
  final String layer;

  /// 是否来自 DXF 的 `MTEXT`。
  ///
  /// MTEXT 的组码 10/20 是**附着点**（本图框的图签行标签都是「左上」附着，
  /// 71=1），不是基线；TEXT 的 10/20 才是基线。导出时要区别对待，
  /// 否则整行文字会高出半个字高、压到上一格的线。
  final bool mtext;

  /// 文字宽度因子（DXF 组码 41）。
  ///
  /// 用户图框里的字是**压扁**过的：`HZ` 样式宽度 0.7、`宋体` 样式 0.8。
  /// 导出若不带上这个系数，字宽会多出 25%~43%，右侧直接顶出图框边界
  /// （用户截图里「单项负责人」「专业负责人」「公司名」出框就是这个）。
  final double widthFactor;

  const FrameText(this.x, this.y, this.h, this.rot, this.text, this.layer,
      {this.mtext = false, this.widthFactor = 1.0});
}

/// 解析好的图框。
class FrameTemplate {
  /// 图框线稿（已归一化：左下角在原点）。
  final List<FrameShape> shapes;

  /// 图框原始尺寸（图面单位）。
  final double width;
  final double height;

  /// 是否把图签文字吸附到所在格的几何中心。
  ///
  /// 原版图框（用户给的 `图框.dxf`）整张是一个块参照，图签文字本来就按
  /// 格子设计好位置、写在自己的附着点上 —— 再吸附反而会破坏它
  /// （实测「审  核」被吸到「部门主管」那一格）。这类图框按**原始坐标**
  /// 落笔即可，所以标记为 false。
  final bool snapText;

  const FrameTemplate(this.shapes, this.width, this.height,
      {this.snapText = true});

  /// 可用内容区（留出图框边距 + 图签/图例区）。
  ///
  /// 图签在图框右下、图例在左下，都是压在图面上的，所以要预留。
  double get contentInset => math.max(8.0, width * 0.03);

  double get contentWidth => width - contentInset * 2;
  double get contentHeight => height - contentInset * 2 - height * 0.10;

  /// 平移整份图框：让它的左下角落在 (dx, dy)。
  FrameTemplate translated(double dx, double dy) {
    List<FrameShape> moved = [];
    for (final s in shapes) {
      switch (s) {
        case FrameLine l:
          moved.add(FrameLine(l.x1 + dx, l.y1 + dy, l.x2 + dx, l.y2 + dy,
              l.layer));
        case FramePoly p:
          moved.add(FramePoly(
              [for (final q in p.pts) [q[0] + dx, q[1] + dy]],
              p.closed,
              p.layer));
        case FrameCircle cc:
          moved.add(FrameCircle(cc.cx + dx, cc.cy + dy, cc.r, cc.layer));
        case FrameText t:
          moved.add(FrameText(
              t.x + dx, t.y + dy, t.h, t.rot, t.text, t.layer,
              mtext: t.mtext, widthFactor: t.widthFactor));
      }
    }
    return FrameTemplate(moved, width, height, snapText: snapText);
  }

  /// 从图框里**实测**图签格位（v3.21）。
  ///
  /// ## 为什么必须实测
  /// 之前 `_fillFrameTitleCells` 按凭空估的 "30 单位高、46% 宽" 算格子，
  /// 而用户图框的真实格线是 y = 0.70 / 6.60 / 12.49 / 18.39 / 24.29 / 30.18，
  /// 格高 5.89~5.90（不是 6.0）。估出来的中心和真实中心差 1~1.6 个单位，
  /// 文字就掉到格子下沿 —— 用户说的"字老错行，没在表格内"。
  ///
  /// ## 识别方法
  /// 图签是"右下角一组等距水平线"。做法：
  ///  · 取所有水平线，按 y 聚类；
  ///  · 找连续 4~6 条、间距相近（±15%）、且都落在右下角（x 起点偏右）的那组；
  ///  · 返回这组线的 y 值（从高到低）与其 x 范围。
  ///
  /// 找不到就返回 null，调用方回退到估算。
  ({List<double> ys, double x0, double x1})? findTitleBlockRows() {
    // 收集水平线（y 相同即水平）
    final hs = <({double y, double x0, double x1})>[];
    for (final s in shapes) {
      if (s is FrameLine && (s.y1 - s.y2).abs() < 0.01) {
        final a = math.min(s.x1, s.x2), b = math.max(s.x1, s.x2);
        hs.add((y: (s.y1 + s.y2) / 2, x0: a, x1: b));
      }
    }
    if (hs.length < 4) return null;

    // 按 y 降序
    hs.sort((a, b) => b.y.compareTo(a.y));

    // 图签在右下角：x 起点应大于图框宽度的一半
    final rightHalf = width * 0.42;

    // 找"最短的那批横线"作为候选（图签格线通常比图框边框短）
    final cand = hs.where((h) => h.x0 >= rightHalf - width * 0.05).toList();
    if (cand.length < 4) return null;

    // 从候选里找 4~6 条间距一致的连续组
    ({List<double> ys, double x0, double x1})? best;
    var bestScore = double.infinity;

    for (var start = 0; start < cand.length; start++) {
      final group = <({double y, double x0, double x1})>[cand[start]];
      for (var k = start + 1; k < cand.length; k++) {
        final prev = group.last;
        final d = prev.y - cand[k].y;
        if (d <= 0.05) continue; // 同一条线的重复
        if (d > 20) break; // 跨度太大，不是同一组格线
        group.add(cand[k]);
        if (group.length > 6) break;
      }
      if (group.length < 4) continue;

      // 间距一致性：标准差越小越好
      final gaps = <double>[
        for (var i = 1; i < group.length; i++) group[i - 1].y - group[i].y
      ];
      final mean = gaps.reduce((a, b) => a + b) / gaps.length;
      if (mean < 1.0 || mean > 15) continue;
      var varSum = 0.0;
      for (final g in gaps) {
        varSum += (g - mean) * (g - mean);
      }
      final sd = math.sqrt(varSum / gaps.length);
      if (sd / mean > 0.15) continue; // 间距不齐，不是图签

      if (sd < bestScore) {
        bestScore = sd;
        best = (
          ys: [for (final g in group) g.y],
          x0: group.map((g) => g.x0).reduce(math.min),
          x1: group.map((g) => g.x1).reduce(math.max),
        );
      }
    }
    return best;
  }

  /// 给定内容尺寸，算需要几行几列图框。
  ({int cols, int rows}) tilesFor(double contentW, double contentH) {
    final cols = math.max(1, (contentW / contentWidth).ceil());
    final rows = math.max(1, (contentH / contentHeight).ceil());
    return (cols: cols, rows: rows);
  }

  /// **替换图框里写死的工程名**（v3.20 引入，v3.44 改为结构识别）。
  ///
  /// ## 为什么不能只匹配固定字符串
  /// 用户口径："内置的有个图框叫工程专用的图框，`新县浒湾乡柳店村、黄墩村、
  /// 李寺村扩容工程` 这个变成工程名字，随着名字的变化而变化"。
  ///
  /// v3.20 只匹配 `新县福星园三期`（老图框 frame_a3.dxf 里的示例名），
  /// 而「工程专用」图框（frame_gongcheng.dxf）里写死的是
  /// `新县浒湾乡柳店村、黄墩村、李寺村扩容工程`，永远匹配不到 ——
  /// 用户导出的图纸上永远是图框自带那个旧工程名。
  ///
  /// ## 做法：识别"这一格是工程名"而不是"这一串字是某个名字"
  /// 判据（任一成立即视为工程名格）：
  ///  1. 文字里含 [placeholder]（老图框的示例名，向后兼容）；
  ///  2. 文字里含「工程」但**不含「公司/局/院」**（排除施工单位名，
  ///     例如 `中国通信建设第一工程局有限公司` 不能被替换）；
  ///  3. 位于图签图层（`2_RDCAD`）且字高在 2.0~2.6 之间 —— 工程专用
  ///     图框里工程名那一行的字高是 2.3587，而公司名是 3.538、图号 2.9484、
  ///     标题字 2.457，靠字高即可区分开。
  ///
  /// 命中后**整条文字替换**为新工程名（不是 replaceAll 拼接）。
  FrameTemplate replaceProjectName(String newName,
      {String placeholder = '新县福星园三期'}) {
    final name = newName.trim();
    if (name.isEmpty) return this;
    final out = <FrameShape>[];
    for (final s in shapes) {
      if (s is FrameText) {
        final raw = s.text.trim();
        // 图签图层：工程专用图框里工程名/公司名/图号都在 `2_RDCAD`，
        // 而图面注记（工程量表标题、材料表、钉位…）在 `BZ1`/`$BORDER`。
        // 判据必须带图层约束，否则「工程量表」这种含"工程"的注记
        // 会被误当成工程名改写（实测 frame_gongcheng.dxf 里
        // `工程量表` @ layer=BZ1, h=2.5, len=4 就是误伤样本）。
        final inTitle = s.layer == '2_RDCAD' || s.layer.isEmpty;
        final isProject = raw.contains(placeholder) ||
            (inTitle &&
                raw.contains('工程') &&
                !raw.contains('公司') &&
                !raw.contains('局') &&
                !raw.contains('院')) ||
            (s.layer == '2_RDCAD' && s.h >= 2.0 && s.h <= 2.6 && raw.length >= 5);
        if (isProject) {
          out.add(FrameText(s.x, s.y, s.h, s.rot, name, s.layer,
              mtext: s.mtext, widthFactor: s.widthFactor));
          continue;
        }
      }
      out.add(s);
    }
    return FrameTemplate(out, width, height, snapText: snapText);
  }
}

/// 可选图框规格（用户口径："弄个选择，比如选择 A3 或者 A4"）。
enum FrameSize {
  /// 原图框（用户自己画的 A3 内框，392×281）。
  legacy('新块（A3 内框）', 'assets/frames/frame_a3.dxf', 392, 281),

  /// 标准 A3 图框（从 A4模板.dxf 提取，420×297）。
  a3('A3 标准图框', 'assets/frames/frame_tk_a3.dxf', 420, 297),

  /// 标准 A4 图框（从 A4模板.dxf 提取，297×210）。
  a4('A4 标准图框', 'assets/frames/frame_tk_a4.dxf', 297, 210),

  /// 工程专用（用户提供的整套图框，原版原样，392×281）。
  ///
  /// 这份图框在 DXF 里是**一个块参照**：模型空间只有一个 `INSERT`，
  /// 真正的线框、图签、指北针都在 BLOCKS 段的 `A4图框` 块里。
  /// 因此不能按「取第一个非空块」的老办法解析（那样会抓到块表里
  /// 无关的地形/签名块），必须顺着 INSERT 找到目标块再展开。
  project('工程专用', 'assets/frames/frame_gongcheng.dxf', 392, 281);

  const FrameSize(this.label, this.asset, this.widthMm, this.heightMm);

  final String label;
  final String asset;
  final double widthMm;
  final double heightMm;

  /// 宽高比（供 UI 画小预览用）。
  double get aspect => widthMm / heightMm;
}

/// 加载内置图框。
///
/// 支持多套图框（A3/A4/原图框），按 [FrameSize] 选择；
/// 每套单独缓存，切换时不重复解析。
class FrameLibrary {
  FrameLibrary._();
  static final Map<FrameSize, FrameTemplate> _cache = {};
  static bool enabled = true;

  /// 默认图框规格（与旧行为一致：用户画的 A3 内框）。
  static FrameSize defaultSize = FrameSize.legacy;

  static Future<FrameTemplate?> load([FrameSize? size]) async {
    if (!enabled) return null;
    final s = size ?? defaultSize;
    final c = _cache[s];
    if (c != null) return c;
    try {
      final raw = await rootBundle.load(s.asset);
      final bytes = raw.buffer.asUint8List();
      // AS-IS 文本：图框 DXF 的 `$DWGCODEPAGE = ANSI_936`（中文 GBK）。
      // 解析只用 ASCII 组码/数值，中文按 GBK 还原（见 _decodeDxfText）。
      final text = latin1.decode(bytes);
      final t = parseDxfFrame(text);
      _cache[s] = t;
      return t;
    } catch (_) {
      return null;
    }
  }

  static void setForTest(FrameTemplate? t, [FrameSize? size]) {
    if (t == null) {
      _cache.remove(size ?? defaultSize);
    } else {
      _cache[size ?? defaultSize] = t;
    }
  }

  static void resetForTest() => _cache.clear();
}

/// 清理 MTEXT 的富文本控制码，只留可读文字。
///
/// ## 为什么必须清
/// 用户图框的 MTEXT 原文长这样（`$DWGCODEPAGE = ANSI_936`）：
///
///     {\fSimSun|b0|i0|c134|p2;\H1.2x;专业负责人}
///
/// 我们把它当**纯文字**写进导出的 `TEXT` 实体，CAD 打开时看到
/// `\fSimSun|b0|...` 这种非法转义 → **"无效或不完整的 DXF 输入，图形被放弃"**。
/// 这正是用户导出后打不开的直接原因。
///
/// ## 清理规则
/// · 去掉 `\f<字体>|b|i|c|p;`、`\H<倍数>x;`、`\W<倍数>x;` 等格式指令；
/// · 去掉成对的 `{ }` 分组符；
/// · `\P` 换行 → 空格（TEXT 不支持多行）；
/// · `%%d/%%c/%%p` 等 AutoCAD 控制码保留（它们是合法的）；
/// · 中文按 **GBK** 还原（文件声明 ANSI_936，直接 latin1 解出来是乱码）。
String _cleanMText(String raw) {
  var s = _decodeDxfText(raw);

  // 反复剥离，处理嵌套
  for (var guard = 0; guard < 8; guard++) {
    final before = s;
    // \fSimSun|b0|i0|c134|p2;   /  \H1.2x;  /  \W0.8x;  /  \C1;  /  \T1.1;
    s = s.replaceAll(
        RegExp(r'\\[fFWHCTQAhwq][^;\\{}]*;'), '');
    // \P（换行）、\~（不换行空格）
    s = s.replaceAll(RegExp(r'\\P'), ' ');
    s = s.replaceAll(RegExp(r'\\~'), ' ');
    // 其它反斜杠转义（\L \O \K \o 等单字符开关）
    s = s.replaceAll(RegExp(r'\\[LOKlo]'), '');
    // 成组花括号
    s = s.replaceAll('{', '').replaceAll('}', '');
    if (s == before) break;
  }

  // 收尾：只去首尾空白。**不合并内部空格** —— 图框里「审  核」「图  例」
  // 这种排版空格是设计的一部分，压掉会变成「审 核」。
  s = s.replaceAll(RegExp(r'^\s+|\s+$'), '');
  return s;
}

/// DXF 文本还原中文。
///
/// ## 坑：`$DWGCODEPAGE` 会撒谎
/// 用户图框头部写的是 `ANSI_936`（GBK），但实际字节是 **UTF-8**：
/// `\xe5\xae\xa1` = UTF-8 的「审」，按 GBK 解就报错/乱码。
/// （很多国内 CAD 插件导出 DXF 时都这样：抄了 R12 的头部模板，
///  内容却按现代 UTF-8 写。）
///
/// ## 策略：先 UTF-8，失败再 GBK
/// 解析器全程用 `latin1` 读（保证组码/数值不错位），
/// 所以这里要把 char 还原成字节再按正确编码解码。
/// 顺序很重要：UTF-8 校验很严（非法序列必抛），能当探测器用；
/// 解不出来时再退回 GBK（老图纸常见）。
String _decodeDxfText(String s) {
  var hasHigh = false;
  for (final c in s.codeUnits) {
    if (c > 0x7F) {
      hasHigh = true;
      break;
    }
  }
  if (!hasHigh) return s;

  final bytes = <int>[];
  for (final c in s.codeUnits) {
    if (c <= 0xFF) {
      bytes.add(c);
    } else {
      bytes.addAll(Utf8Encoder().convert(String.fromCharCode(c)));
    }
  }

  // ① UTF-8（严格：非法序列会抛）
  try {
    return const Utf8Decoder().convert(bytes);
  } catch (_) {}
  // ② GBK / GB18030（老 R12 图纸）
  try {
    return gbk_bytes.decode(bytes);
  } catch (_) {}
  // ③ 都失败：原样返回（绝不因编码问题丢掉整份图框）
  return s;
}


FrameTemplate parseDxfFrame(String text) {
  final lines = const LineSplitter().convert(text.replaceAll('\r', ''));
  // 组成 (code, value) 对
  final pairs = <List<String>>[];
  for (var i = 0; i + 1 < lines.length; i += 2) {
    pairs.add([lines[i].trim(), lines[i + 1]]);
  }

  // 收集 BLOCKS 段里每个块的实体
  final blocks = <String, List<FrameShape>>{};
  // 每个块内部又引用了哪些块（INSERT），带插入点/缩放/旋转
  final blockInserts = <String, List<_InsertRef>>{};
  // **同时收集 ENTITIES 段**（v3.26）：
  // ezdxf 提取出的图框把实体放在 modelspace 里，不在 BLOCKS。
  // 两种来源都要支持，否则新图框会解析成空。
  final entities = <FrameShape>[];
  /// 模型空间里的块参照（v3.34）。
  ///
  /// 用户给的部分图框在 DXF 里是「模型空间只有一个 INSERT，整张图框是一个块」，
  /// 这时 ENTITIES 里**没有任何几何**，只有块名 —— 必须顺着它进块里展开。
  final topInserts = <_InsertRef>[];
  /// 字体样式名 → 宽度因子（组码 41）。
  ///
  /// 用户图框的字是压扁的：`HZ` 样式宽 0.7、`宋体` 宽 0.8。
  /// 不把这个系数带进导出，字宽会多出 25%~43%，右侧顶出框。
  final styleWidths = <String, double>{};
  var i = 0;
  while (i < pairs.length) {
    if (pairs[i][0] == '0' && pairs[i][1].trim() == 'SECTION') {
      final secName = (i + 1 < pairs.length && pairs[i + 1][0] == '2')
          ? pairs[i + 1][1].trim()
          : '';
      if (secName == 'TABLES') {
        _parseStyleWidths(pairs, i + 2, styleWidths);
        // 继续往下扫（TABLES 里的 STYLE 之后还有别的表）
      }
      if (secName == 'BLOCKS') {
        i = _parseBlocks(pairs, i + 2, blocks, blockInserts, styleWidths);
        continue;
      }
      if (secName == 'ENTITIES') {
        i = _parseEntities(pairs, i + 2, entities, topInserts, styleWidths);
        continue;
      }
    }
    i++;
  }

  // modelspace 里有实体 → 直接用它（新提取的 A3/A4 图框走这条）
  if (entities.isNotEmpty) {
    return _normalize(entities);
  }

  // **模型空间只有一个块参照**（v3.34 工程专用图框走这条）：
  // 顺着 INSERT 进目标块展开，不在块表里随便挑一个。
  // 老办法「取第一个非空块」在这里会抓到无关块（地形线、签名块），
  // 解析出来根本不是图框。
  if (topInserts.isNotEmpty) {
    _InsertRef? target;
    var best = -1;
    for (final ins in topInserts) {
      final sh = blocks[ins.block];
      if (sh == null || sh.isEmpty) continue;
      // 打分：实体越多越好；带外框多边形（LWPOLYLINE）的再加权，
      // 保证优先选中真正带图框边框的那个块。
      var poly = 0;
      for (final s in sh) {
        if (s is FramePoly) poly++;
      }
      final score = sh.length + poly * 10;
      if (score > best) {
        best = score;
        target = ins;
      }
    }
    if (target != null) {
      final flat = <FrameShape>[];
      _flatten(target.block, blocks, blockInserts, target.x, target.y,
          target.sx, target.sy, target.rot, flat, <String>{});
      if (flat.isNotEmpty) return _normalize(flat, snapText: false);
    }
  }

  // 否则取 BLOCKS 里"含最多几何"的块（用户手画图框走这条）
  String? rootName;
  for (final e in blocks.entries) {
    if (e.value.isNotEmpty) {
      rootName ??= e.key;
    }
  }
  if (rootName == null) {
    return const FrameTemplate([], 420, 297);
  }

  // 展开嵌套 INSERT：把内层块图元按插入点/缩放/旋转搬进父块坐标系
  //
  // 这里**不展开嵌套**（expandNested: false），保持既有图框的原有解析结果，
  // 避免这次新增图框顺带改动老图框的导出内容。
  final flat = <FrameShape>[];
  _flatten(rootName, blocks, blockInserts, 0, 0, 1, 1, 0, flat, <String>{},
      expandNested: false);

  if (flat.isEmpty) return const FrameTemplate([], 420, 297);
  return _normalize(flat);
}

/// 把一组图元归一化：整体平移到左下角在原点，返回 [FrameTemplate]。
FrameTemplate _normalize(List<FrameShape> flat, {bool snapText = true}) {
  if (flat.isEmpty) return const FrameTemplate([], 420, 297);

  // 归一化：整体平移到左下角在原点
  var minX = double.infinity, minY = double.infinity;
  var maxX = -double.infinity, maxY = -double.infinity;
  void acc(double x, double y) {
    if (x < minX) minX = x;
    if (x > maxX) maxX = x;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
  }

  for (final s in flat) {
    switch (s) {
      case FrameLine l:
        acc(l.x1, l.y1);
        acc(l.x2, l.y2);
      case FramePoly p:
        for (final q in p.pts) {
          acc(q[0], q[1]);
        }
      case FrameCircle c:
        acc(c.cx - c.r, c.cy - c.r);
        acc(c.cx + c.r, c.cy + c.r);
      case FrameText t:
        acc(t.x, t.y);
    }
  }

  if (!minX.isFinite || !minY.isFinite) {
    return const FrameTemplate([], 420, 297);
  }

  final dx = -minX, dy = -minY;
  final out = <FrameShape>[];
  for (final s in flat) {
    switch (s) {
      case FrameLine l:
        out.add(FrameLine(
            l.x1 + dx, l.y1 + dy, l.x2 + dx, l.y2 + dy, l.layer));
      case FramePoly p:
        out.add(FramePoly(
            [for (final q in p.pts) [q[0] + dx, q[1] + dy]], p.closed, p.layer));
      case FrameCircle c:
        out.add(FrameCircle(c.cx + dx, c.cy + dy, c.r, c.layer));
      case FrameText t:
        out.add(FrameText(t.x + dx, t.y + dy, t.h, t.rot, t.text, t.layer,
            mtext: t.mtext, widthFactor: t.widthFactor));
    }
  }

  return FrameTemplate(out, maxX - minX, maxY - minY, snapText: snapText);
}

/// 从 TABLES 段里扫出所有 `STYLE` 记录的宽度因子（组码 41）。
///
/// ## 为什么必须带这个系数
/// 用户图框的 `HZ` 样式宽度因子是 **0.7**、`宋体` 是 **0.8** —— 图签文字
/// 是压扁排的。导出时若按默认 1.0 写字，宽度凭空多出 25%~43%，
/// 「单项负责人」「专业负责人」「公司名」就会顶出右边框（用户实拍）。
void _parseStyleWidths(
    List<List<String>> pairs, int start, Map<String, double> out) {
  var j = start;
  while (j < pairs.length) {
    if (pairs[j][0] == '0' && pairs[j][1].trim() == 'ENDSEC') return;
    if (pairs[j][0] == '0' && pairs[j][1].trim() == 'STYLE') {
      String? nm;
      var w = 1.0;
      var k = j + 1;
      while (k < pairs.length && pairs[k][0] != '0') {
        if (pairs[k][0] == '2') nm = pairs[k][1].trim();
        if (pairs[k][0] == '41') {
          w = double.tryParse(pairs[k][1].trim()) ?? 1.0;
        }
        k++;
      }
      if (nm != null && nm.isNotEmpty && w > 0) out[nm] = w;
      j = k;
      continue;
    }
    j++;
  }
}

/// 解析 ENTITIES 段（modelspace）里的图元，直接追加到 [out]。
///
/// 与 [_parseBlocks] 的区别：这里没有"块"的概念，遇到 ENDSEC 就结束。
int _parseEntities(List<List<String>> pairs, int start, List<FrameShape> out,
    List<_InsertRef> inserts, Map<String, double> styleWidths) {
  var i = start;
  var entType = '';
  var ent = <String, String>{};
  final lwVertices = <List<double>>[];
  double? pendingX;

  void flushEnt() {
    if (entType.isEmpty) {
      ent = {};
      lwVertices.clear();
      pendingX = null;
      return;
    }
    // 块参照：本身没有几何，只记下它引用了哪个块 —— 由调用方进块展开。
    if (entType == 'INSERT') {
      _collectInsert(ent, inserts);
      entType = '';
      ent = {};
      lwVertices.clear();
      pendingX = null;
      return;
    }
    final s = _shapeFromEntity(entType, ent, lwVertices, styleWidths);
    if (s != null) out.add(s);
    entType = '';
    ent = {};
    lwVertices.clear();
    pendingX = null;
  }

  while (i < pairs.length) {
    final code = pairs[i][0];
    final value = pairs[i][1];
    if (code == '0') {
      final v = value.trim();
      if (v == 'ENDSEC') {
        flushEnt();
        return i + 1;
      }
      flushEnt();
      entType = v;
      i++;
      continue;
    }
    if (entType.isNotEmpty) {
      ent[code] = value.trim();
      if (entType == 'LWPOLYLINE') {
        if (code == '10') {
          pendingX = double.tryParse(value.trim());
        } else if (code == '20' && pendingX != null) {
          lwVertices.add([pendingX!, double.tryParse(value.trim()) ?? 0]);
          pendingX = null;
        }
      }
    }
    i++;
  }
  flushEnt();
  return i;
}

int _parseBlocks(List<List<String>> pairs, int start,
    Map<String, List<FrameShape>> out,
    Map<String, List<_InsertRef>> inserts,
    Map<String, double> styleWidths) {
  var i = start;
  String? curName;
  var curShapes = <FrameShape>[];

  // 临时收集当前实体的组码
  var entType = '';
  var ent = <String, String>{};
  // LWPOLYLINE 的全部顶点（组码 10/20 成对重复出现）
  final lwVertices = <List<double>>[];
  double? pendingX;

  void flushEnt() {
    if (curName == null || entType.isEmpty) {
      entType = '';
      ent = {};
      lwVertices.clear();
      pendingX = null;
      return;
    }
    // 块内嵌块参照：只记录引用关系，展开由 _flatten 统一做（带缩放/旋转）。
    if (entType == 'INSERT') {
      final list = inserts.putIfAbsent(curName, () => <_InsertRef>[]);
      _collectInsert(ent, list);
      entType = '';
      ent = {};
      lwVertices.clear();
      pendingX = null;
      return;
    }
    final s = _shapeFromEntity(entType, ent, lwVertices, styleWidths);
    if (s != null) curShapes.add(s);
    entType = '';
    ent = {};
    lwVertices.clear();
    pendingX = null;
  }

  while (i < pairs.length) {
    final code = pairs[i][0];
    final value = pairs[i][1];
    if (code == '0') {
      final v = value.trim();
      if (v == 'ENDSEC') {
        flushEnt();
        if (curName != null) out[curName] = curShapes;
        return i + 1;
      }
      if (v == 'BLOCK') {
        flushEnt();
        curName = null;
        curShapes = [];
        // 下一个 code 2 是块名
        var j = i + 1;
        while (j < pairs.length && pairs[j][0] != '0') {
          if (pairs[j][0] == '2') {
            curName = pairs[j][1].trim();
            break;
          }
          j++;
        }
      } else if (v == 'ENDBLK') {
        flushEnt();
        if (curName != null) out[curName] = curShapes;
        curName = null;
        curShapes = [];
      } else {
        flushEnt();
        entType = v;
      }
      i++;
      continue;
    }
    if (entType.isNotEmpty) {
      ent[code] = value.trim();
      // LWPOLYLINE / POLYLINE 的顶点：组码 10 与 20 成对出现
      if (entType == 'LWPOLYLINE') {
        if (code == '10') {
          pendingX = double.tryParse(value.trim());
        } else if (code == '20' && pendingX != null) {
          lwVertices.add([pendingX!, double.tryParse(value.trim()) ?? 0]);
          pendingX = null;
        }
      }
    }
    i++;
  }
  if (curName != null) out[curName] = curShapes;
  return i;
}

FrameShape? _shapeFromEntity(String type, Map<String, String> e,
    List<List<double>> lwVertices, Map<String, double> styleWidths) {
  double d(String k, [double def = 0]) => double.tryParse(e[k] ?? '') ?? def;
  final layer = e['8'] ?? '0';
  // 文字宽度因子：TEXT 看实体自己的 41，MTEXT 看它所用样式的 41
  final wf = type == 'TEXT'
      ? d('41', 1.0)
      : (styleWidths[e['7']?.trim()] ?? 1.0);
  switch (type) {
    case 'LINE':
      return FrameLine(d('10'), d('20'), d('11'), d('21'), layer);
    case 'LWPOLYLINE':
      // ⚠️ LWPOLYLINE 的顶点是**多个 10/20 对**，不是单个 10/20。
      // 早期实现只取第一对，导致图框外框（4 顶点矩形 392×281）被截成两个点，
      // 解析出来的图框宽度只剩 176 —— 图框就画残了。
      // 这里由 _parseBlocks 收集全部顶点后传入（见 lwVertices）。
      final pts = <List<double>>[];
      for (final p in lwVertices) {
        pts.add([p[0], p[1]]);
      }
      if (pts.length < 2) return null;
      // 组码 70 第 0 位 = 闭合
      final flags = int.tryParse(e['70'] ?? '0') ?? 0;
      return FramePoly(pts, (flags & 1) == 1, layer);
    case 'CIRCLE':
      return FrameCircle(d('10'), d('20'), d('40'), layer);
    case 'TEXT':
      return FrameText(d('10'), d('20'), d('40', 2.5), d('50'),
          _cleanMText(e['1'] ?? ''), layer, widthFactor: wf);
    case 'MTEXT':
      return FrameText(d('10'), d('20'), d('40', 2.5), d('50'),
          _cleanMText(e['1'] ?? ''), layer, mtext: true, widthFactor: wf);
    default:
      return null;
  }
}

/// 把块 [name] 展开成扁平图元，并施加「插入点 + 缩放 + 旋转」变换。
///
/// ## 为什么必须处理缩放
/// 用户的图框块内部还嵌了一个 0.6 倍缩放的符号块（`*X10`）。
/// 旧实现只做平移、不认缩放，等于把符号按原尺寸贴上去 ——
/// 位置对、大小错，图面会溢出到框外。旋转同理，这里一并算进去，
/// 保证「原版图框一个图元都不改」。
void _flatten(String name, Map<String, List<FrameShape>> blocks,
    Map<String, List<_InsertRef>> inserts, double ox, double oy,
    double sx, double sy, double rot,
    List<FrameShape> out, Set<String> seen,
    {bool expandNested = true}) {
  if (seen.contains(name)) return;
  final shapes = blocks[name];
  if (shapes == null) return;
  seen.add(name);

  final rad = rot * math.pi / 180;
  final co = math.cos(rad), si = math.sin(rad);
  // 先缩放+旋转，再平移到插入点
  double tx(double x, double y) => ox + x * sx * co - y * sy * si;
  double ty(double x, double y) => oy + x * sx * si + y * sy * co;
  final avg = (sx.abs() + sy.abs()) / 2;

  for (final s in shapes) {
    switch (s) {
      case FrameLine l:
        out.add(FrameLine(
            tx(l.x1, l.y1), ty(l.x1, l.y1),
            tx(l.x2, l.y2), ty(l.x2, l.y2), l.layer));
      case FramePoly p:
        out.add(FramePoly([
          for (final q in p.pts) [tx(q[0], q[1]), ty(q[0], q[1])]
        ], p.closed, p.layer));
      case FrameCircle c:
        out.add(
            FrameCircle(tx(c.cx, c.cy), ty(c.cx, c.cy), c.r * avg, c.layer));
      case FrameText t:
        out.add(FrameText(tx(t.x, t.y), ty(t.x, t.y), t.h * avg,
            t.rot + rot, t.text, t.layer,
            mtext: t.mtext, widthFactor: t.widthFactor));
    }
  }

  // 展开本块内部引用的块参照（递归，带累积变换）
  //
  // [expandNested] 只对「新图框」开启：老的 frame_a3.dxf 同样是三层块参照
  // （11新块 → zw$1E3A → *X1），一旦展开会凭空多出 736 条指北针线，
  // 改变既有图框的导出结果。既有的东西不碰，这是本次改动的边界。
  if (expandNested) {
    for (final ins in inserts[name] ?? const <_InsertRef>[]) {
      _flatten(ins.block, blocks, inserts, tx(ins.x, ins.y), ty(ins.x, ins.y),
          sx * ins.sx, sy * ins.sy, rot + ins.rot, out, seen,
          expandNested: expandNested);
    }
  }

  seen.remove(name);
}

/// 一个块参照（INSERT）：引用了哪个块 + 插入点 + 缩放 + 旋转。
///
/// 只保存引用关系，不产生几何；真正的图元由 [_flatten] 进目标块里取。
class _InsertRef {
  final String block;
  final double x, y;
  final double sx, sy;
  final double rot;
  const _InsertRef(this.block, this.x, this.y, this.sx, this.sy, this.rot);
}

/// 把一个 INSERT 实体的组码读成 [_InsertRef]。
///
/// 组码 41/42 是 X/Y 缩放，缺省为 1（不写就代表 1，不能当 0 处理，
/// 否则整块会被缩成一点）。
void _collectInsert(Map<String, String> e, List<_InsertRef> into) {
  final name = (e['2'] ?? '').trim();
  if (name.isEmpty) return;
  double n(String k, [double def = 0]) =>
      double.tryParse((e[k] ?? '').trim()) ?? def;
  into.add(_InsertRef(name, n('10'), n('20'), n('41', 1), n('42', 1), n('50')));
}
