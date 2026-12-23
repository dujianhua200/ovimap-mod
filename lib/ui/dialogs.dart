import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../export/basemap.dart';
import '../export/basemap_file_import.dart';
import '../export/cadcraft_send.dart';
import '../export/csv.dart';
import '../geo/geo_convert.dart';
import '../export/dxf.dart';
import '../export/dxf_version.dart';
import '../export/frame_template.dart';
import '../export/kml.dart';
import '../export/local_basemap.dart';
import '../export/overpass.dart';
import '../export/topo.dart';
import '../export/topo_png.dart';
import '../geo/geo_util.dart';
import '../models/map_label.dart';
import '../services/export_saver.dart';
import '../services/photos.dart';
import '../services/platform_caps.dart';
import '../services/tile_cache.dart';
import '../state/app_state.dart';
import 'cadcraft_dialogs.dart';
import 'design_tokens.dart';
import 'desktop/source_panel.dart';

// ================= 通用样式 =================

// 颜色真源已迁到 `design_tokens.dart`（TokC）。下面这些名字保留为**编译期转发
// 别名**：历史调用点（散布在几十个文件里）一行都不用改，但值只有一份，
// 以后调整配色只改令牌文件一处。
const Color kPanelBg = TokC.panel;
const Color kBarBg = TokC.bar;
const Color kAccent = TokC.accent;
const Color kGreen = TokC.ok;
const Color kTextMain = TokC.textMain;
const Color kTextSub = TokC.textSub;

/// 常驻侧栏底色（不透明，避免侧栏透出地图）。
const Color kPanelSolidBg = TokC.panelSolid;

/// 浮起卡片 / 列表项底色。
const Color kCardBg = TokC.card;

/// 输入框填充底色。
const Color kFieldBg = TokC.field;

/// 危险操作色（删除、体检 error）。
const Color kDanger = TokC.danger;

/// 警示色（竣工模式、体检 warn、超限）。
const Color kWarn = TokC.warn;

/// 提示 / 占位文字色。
const Color kTextHint = TokC.textHint;

/// 「出图颜色」色块：点一下弹出颜色选择，选完回调 0xRRGGBB（0=默认色）。
///
/// 用户口径："导出的标签颜色实现可选，现在只有黑色，我希望有好几种颜色可选"。
/// 提供 12 个常用色 + 「默认」，足够覆盖现场打印/出图的区分需求。
Widget _colorChip(String label, int current, ValueChanged<int> onPick) {
  const presets = <String, int>{
    '默认': 0,
    '黑': 0x000000,
    '白': 0xFFFFFF,
    '红': 0xFF0000,
    '橙': 0xFF7F00,
    '黄': 0xFFFF00,
    '绿': 0x00C000,
    '青': 0x00FFFF,
    '蓝': 0x0000FF,
    '紫': 0x8000FF,
    '品红': 0xFF00FF,
    '灰': 0x808080,
  };
  final shown = current == 0 ? const Color(0xFF7A7A7A) : Color(current);
  return Padding(
    padding: const EdgeInsets.only(right: 6),
    child: PopupMenuButton<int>(
      tooltip: '$label颜色',
      onSelected: onPick,
      itemBuilder: (ctx) => [
        for (final e in presets.entries)
          PopupMenuItem<int>(
            value: e.value,
            height: 36,
            child: Row(children: [
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: e.value == 0
                      ? const Color(0xFF7A7A7A)
                      : Color(e.value),
                  border: Border.all(color: const Color(0x44000000)),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Text(e.key, style: const TextStyle(fontSize: 13)),
              if (e.value == current) ...[
                const Spacer(),
                const Icon(Icons.check, size: 15, color: kAccent),
              ],
            ]),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: kFieldBg,
          borderRadius: BorderRadius.circular(TokR.s),
          border: Border.all(color: TokC.divider, width: 0.6),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 11,
            height: 11,
            decoration: BoxDecoration(color: shown, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(label,
              style: const TextStyle(color: kTextMain, fontSize: 12)),
        ]),
      ),
    ),
  );
}

InputDecoration dec(String hint) => InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(color: kTextHint, fontSize: TokFs.body),
      filled: true,
      fillColor: kFieldBg,
      isDense: true,
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(TokR.m),
        borderSide: BorderSide.none,
      ),
    );

Future<void> showDarkDialog(
  BuildContext context, {
  required String title,
  Widget? content,
  List<Widget>? actions,
  bool barrierDismissible = true,
  double? width, // null = 沿用 Flutter 默认；传入则固定该宽度（不撑满整窗）
  double maxHeightFactor = 0.8, // 指定 width 时，内容区最高占视口比例
}) {
  // 默认调用方（不传 width）完全保持旧行为：title/content/actions 走 AlertDialog 默认槽位，
  // 不改 insetPadding / contentPadding / constraints，视觉不变。只有传 width 的新面板才收口。
  final narrow = MediaQuery.of(context).size.width < 600;
  if (width == null) {
    return showDialog(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (ctx) => AlertDialog(
        backgroundColor: kPanelBg,
        // 手机窄屏：默认边距（左右 40 + 内容 24）会把选项挤没，
        // 收窄边距让内容区尽量宽，选项一行放得下。
        // 宽屏（iPad 横屏）用边距把对话框限到 600 宽居中：
        // 本 Flutter 版本 AlertDialog constraints 会被视口撑满，不可靠。
        insetPadding: narrow
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 24)
            : EdgeInsets.symmetric(
                horizontal: (MediaQuery.of(context).size.width - 600) / 2 > 24
                    ? (MediaQuery.of(context).size.width - 600) / 2
                    : 24,
                vertical: 24),
        titlePadding: narrow
            ? const EdgeInsets.fromLTRB(16, 16, 16, 4)
            : null,
        contentPadding: narrow
            ? const EdgeInsets.fromLTRB(16, 8, 16, 4)
            : null,
        actionsPadding: narrow
            ? const EdgeInsets.fromLTRB(8, 4, 8, 8)
            : null,
        title: Text(title,
            style: const TextStyle(color: kTextMain, fontSize: 16)),
        content: content,
        actions: actions,
      ),
    );
  }

  // 传 width 时：本 Flutter 版本的 AlertDialog 会按视口把对话框撑满（仅用 SizedBox 包 content
  // 无法收口），故直接约束对话框自身：min==max==width 锁定宽度，maxHeight 限制高度（内容可滚动）。
  // insetPadding 保留默认（不贴边）。默认分支不传 constraints，旧对话框视觉完全不变。
  final vh = MediaQuery.of(context).size.height;
  return showDialog(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: (ctx) => AlertDialog(
      backgroundColor: kPanelBg,
      title: Text(title,
          style: const TextStyle(color: kTextMain, fontSize: 16)),
      content: content,
      actions: actions,
      constraints: BoxConstraints(
        minWidth: width > MediaQuery.of(context).size.width - 24
            ? MediaQuery.of(context).size.width - 24
            : width,
        maxWidth: width > MediaQuery.of(context).size.width - 24
            ? MediaQuery.of(context).size.width - 24
            : width,
        maxHeight: vh * maxHeightFactor,
      ),
      insetPadding: EdgeInsets.symmetric(
          horizontal: narrow ? 12 : 24, vertical: 24),
    ),
  );
}

Widget darkTextBtn(String text, VoidCallback onTap, {Color color = kAccent}) =>
    TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        minimumSize: const Size(64, 44),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      ),
      child: Text(text,
          style: TextStyle(color: color, fontSize: 15, fontWeight: FontWeight.w600)),
    );

/// 底部弹出面板统一风格的条目：点按先关面板再执行。
/// 由原 `home_page` 私有 `_sheetTile` 提升为公有，供 `tools_menu` / `settings_menu` 复用。
Widget sheetTile(BuildContext context, String text, VoidCallback onTap) =>
    ListTile(
      dense: true,
      onTap: () {
        Navigator.pop(context);
        onTap();
      },
      title: Text(text,
          style: const TextStyle(color: kTextMain, fontSize: 13.5)),
    );

/// 面板分组标题（如"成果与资料""地图"）。
Widget sheetGroupTitle(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(text, style: const TextStyle(color: kTextSub, fontSize: 12)),
    );

/// 段标注自动补距离：委托 [GeoUtil.segDistText]（米、整数不留 ".0"）。
///
/// 这里曾经自己调 `fmtSegLen` 再手动去尾 —— 与地图段标、DXF 标注是两套实现，
/// 一到 ≥1km 的长杆档就会分叉（一处 "1.05km"、一处 "1050"）。规则已收敛到
/// [GeoUtil.segDistText]，本函数只作既有调用点的兼容壳。
String _segAutoDistText(double d) => GeoUtil.segDistText(d);

/// 段标注敷设前缀快捷键：埋/管/吊/架/钉/槽/桥/顶棚/暗/竖 + 数字（如 管45.3）
/// 点击 = 把前缀替换到距离数字前面：
/// - 输入框已有数字 → 保留数字（换前缀直接点）；
/// - 输入框无数字 → 用 [autoDist]（当前段到上一点的自动距离，按 [_segAutoDistText]
///   口径，去掉 ".0" 毛刺）自动补上数字，实现"42 → 埋42"；
/// - 拿不到距离（[autoDist] 为 null，如首点无上一点）则退化为只填前缀。
Widget segPrefixChips(TextEditingController ctl, {double? autoDist}) {
  return Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final p in const [
        '埋', '管', '吊', '架', '钉', '槽', '桥', '顶棚', '暗', '竖',
      ])
        ActionChip(
          label: Text(p,
              style: const TextStyle(color: kTextMain, fontSize: 12.5)),
          backgroundColor: TokC.field,
          side: BorderSide.none,
          visualDensity: VisualDensity.compact,
          onPressed: () {
            final m = RegExp(r'[0-9][0-9.]*').firstMatch(ctl.text);
            final num = m?.group(0);
            final digit = num ??
                (autoDist == null ? null : _segAutoDistText(autoDist));
            ctl.text = p + (digit ?? '');
          },
        ),
      ActionChip(
        label: const Text('清除',
            style: TextStyle(color: kTextSub, fontSize: 12)),
        backgroundColor: TokC.field,
        side: BorderSide.none,
        visualDensity: VisualDensity.compact,
        onPressed: () => ctl.text = '',
      ),
    ],
  );
}

void toast(BuildContext context, String msg) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(msg),
      duration: const Duration(milliseconds: 1800),
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(24, 0, 24, 120),
    ));
}

/// 盘留数字显示：整数不带小数点，否则保留 1 位。
String fmtSlack(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

/// 交付生成文件给用户（导出统一出口）。
///
/// 桌面（Windows）=「另存为」对话框；移动端 = 系统分享。具体分支收敛在
/// [ExportSaver.saveOrShare]，此处仅作旧调用点的兼容包装（签名不变）。
Future<bool> shareFile(BuildContext context, File f) =>
    ExportSaver.saveOrShare(context, f);

/// 多文件一次交付（CadCraft 的 GeoJSON+DXF 文件对）：一次分享面板带齐
/// 全部文件，不再连续弹两个面板让用户逐个选目标。
Future<bool> shareFiles(BuildContext context, List<File> files) =>
    ExportSaver.saveOrShareFiles(context, files);

// ================= 草稿覆盖确认 / 收藏点删除确认 =================

/// 当前草稿是否「未保存到收藏」且会被 [targetCid] 覆盖：
/// 草稿非空、且尚未绑定收藏工程（activeCollectionId 为空）。
/// 已绑定收藏的草稿每次改动都同步写回收藏文件（AppState._saveDraft），
/// 切换工程不丢数据，不应每次弹确认打断浏览；打开的正是当前工程更不用。
bool draftNeedsDiscardConfirm(AppState st, {String? targetCid}) {
  if (st.labels.isEmpty) return false;
  if (targetCid != null && st.activeCollectionId == targetCid) return false;
  return st.activeCollectionId.isEmpty;
}

/// 打开收藏 / 新建工程 / 导入工程文件前，若有未保存草稿先确认：
/// 保存草稿（走保存收藏对话框，存完才继续）/ 放弃草稿 / 取消。
/// 返回 true 表示可以继续执行覆盖动作。
Future<bool> confirmDiscardUnsavedDraft(
  BuildContext context,
  AppState st, {
  required String action,
  String? targetCid,
}) async {
  if (!draftNeedsDiscardConfirm(st, targetCid: targetCid)) return true;
  final picked = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: kPanelBg,
      title: const Text('草稿尚未保存',
          style: TextStyle(color: kTextMain, fontSize: 16)),
      content: Text(
        '当前有 ${st.labels.length} 个未保存到收藏的点。$action会覆盖这份草稿，'
        '覆盖后无法恢复。',
        style: const TextStyle(color: kTextMain, fontSize: 13),
      ),
      actions: [
        darkTextBtn('取消', () => Navigator.pop(ctx, 'cancel'),
            color: kTextSub),
        darkTextBtn('放弃草稿', () => Navigator.pop(ctx, 'discard'),
            color: TokC.danger),
        darkTextBtn('保存草稿', () => Navigator.pop(ctx, 'save'),
            color: kGreen),
      ],
    ),
  );
  if (picked == 'discard') return true;
  if (picked == 'save' && context.mounted) {
    await showFinishDialog(context, st);
    // 保存成功后 finishCollection 会清空草稿；仍非空说明用户在保存
    // 对话框里取消或保存失败——不继续覆盖，草稿原样保留。
    return st.labels.isEmpty;
  }
  return false;
}

/// 可见收藏（overlay）里的点删除不可撤销（撤销栈只管草稿），
/// 删除前必须确认。返回 true 才删。
Future<bool> confirmRemoveOverlayLabel(
    BuildContext context, MapLabel label) async {
  final nm = label.name.trim().isEmpty ? label.type.name : label.name.trim();
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: kPanelBg,
      title: const Text('删除收藏点',
          style: TextStyle(color: kTextMain, fontSize: 16)),
      content: Text('确定删除收藏工程里的「$nm」？此删除不可撤销。',
          style: const TextStyle(color: kTextMain, fontSize: 13)),
      actions: [
        darkTextBtn('取消', () => Navigator.pop(ctx, false), color: kTextSub),
        darkTextBtn('删除', () => Navigator.pop(ctx, true),
            color: TokC.danger),
      ],
    ),
  );
  return ok == true;
}

// ================= 标签属性 =================

/// 标签属性编辑（名称/备注/段标注/距离/敷设方式/管孔/分光比）。
Future<void> showLabelProperties(
  BuildContext context,
  AppState st,
  MapLabel label, {
  String title = '标签属性',
  String sourceCid = '',
}) async {
  // 撤销口径：一次编辑=一步，但**懒压**——打开时只存旧快照字符串，
  // 保存时比对内容真的变了才把旧快照压入撤销栈。打开即压会产生空撤销步，
  // 且 pushUndoSnapshot 会清重做栈：用户只是打开看看再取消，重做就没了。
  final beforeSnap =
      sourceCid.isEmpty ? st.currentSnapshotString : null;
  final originalPhotos = List<String>.from(label.photoPaths);
  final originalAttachmentFiles = label.attachments.map((a) => a.file).toSet();
  var committed = false;
  final nameCtl = TextEditingController(text: label.name);
  final noteCtl = TextEditingController(text: label.note);
  final segLabelCtl = TextEditingController(text: label.distLabel);
  final distCtl = TextEditingController(
      text: label.distanceM != null ? label.distanceM!.toStringAsFixed(1) : '');
  final holesCtl =
      TextEditingController(text: label.holes > 0 ? '${label.holes}' : '');
  final usedCtl = TextEditingController(
      text: label.usedHoles > 0 ? '${label.usedHoles}' : '');
  final ratioCtl = TextEditingController(text: label.splitterRatio);
  final slackCtl = TextEditingController(
      text: label.slackM > 0 ? fmtSlack(label.slackM) : '');
  final segCableCtl = TextEditingController(text: label.segCable);
  var segKind = label.segKind;
  // 段标注 chip 自动补距离：取同线组上一链点的段距（与地图渲染口径一致）。
  final _prevChain = st.previousChainLabel(label);
  final _segAutoDist = _prevChain == null
      ? null
      : (label.distanceM ??
          GeoUtil.haversine(
              _prevChain.lat, _prevChain.lon, label.lat, label.lon));
  final isWell = ['manhole', 'handwell', 'pipe'].contains(label.typeId);
  final isTopoBox = label.type.isTopoNode;
  var photos = List<String>.from(label.photoPaths);
  // v3.57 通信表单：杆（杆高/拉线）、接头盒（型号/芯数）、箱体端口、附件
  final isPole = isPoleLabel(label);
  final isJoint = isJointLabel(label);
  final isBox = isBoxLabel(label);
  final poleHeightCtl = TextEditingController(
      text: label.poleHeightM > 0 ? fmtSlack(label.poleHeightM) : '');
  final guyCountCtl =
      TextEditingController(text: label.guyCount > 0 ? '${label.guyCount}' : '');
  final guyKindCtl = TextEditingController(text: label.guyKind);
  final jointModelCtl = TextEditingController(text: label.jointModel);
  final jointCoresCtl = TextEditingController(
      text: label.jointCores > 0 ? '${label.jointCores}' : '');
  final portTotalCtl = TextEditingController(
      text: label.portTotal > 0 ? '${label.portTotal}' : '');
  final portUsedCtl =
      TextEditingController(text: label.portUsed > 0 ? '${label.portUsed}' : '');
  var attachments = [for (final a in label.attachments) a.clone()];
  // 单点标签颜色（RGB，0=跟随类型/全局设置；与桌面右键菜单同口径）
  var iconColor = label.iconColor;

  await showDarkDialog(
    context,
    title: title,
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
                controller: nameCtl,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('标签名称')),
            const SizedBox(height: 8),
            TextField(
                controller: noteCtl,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('备注')),
            const SizedBox(height: 8),
            const Text('此点标签颜色（只改这一个点）',
                style: TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 4),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final e in const <String, int>{
                '跟随默认': 0,
                '大红': 0xD32F2F,
                '橙色': 0xEF6C00,
                '金黄': 0xF9A825,
                '草绿': 0x2E7D32,
                '青色': 0x00838F,
                '宝蓝': 0x1565C0,
                '紫色': 0x6A1B9A,
                '玫红': 0xAD1457,
                '纯黑': 0x000000,
                '纯白': 0xFFFFFF,
              }.entries)
                InkWell(
                  onTap: () => setSt(() => iconColor = e.value),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    decoration: BoxDecoration(
                      color: TokC.field,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: iconColor == e.value ? kAccent : TokC.divider,
                        width: iconColor == e.value ? 1.6 : 0.6,
                      ),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Container(
                        width: 13,
                        height: 13,
                        decoration: BoxDecoration(
                          color: e.value == 0
                              ? const Color(0xFFB0BEC5)
                              : Color(e.value | 0xFF000000),
                          shape: BoxShape.circle,
                          border:
                              Border.all(color: const Color(0x33000000)),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(e.key,
                          style: const TextStyle(
                              color: kTextMain, fontSize: 11)),
                    ]),
                  ),
                ),
            ]),
            _photoStripSection(context, label, photos, setSt),
            if (label.seq > 1) ...[
              const SizedBox(height: 8),
              TextField(
                  controller: segLabelCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('本段标注（如：埋42.5 / 架38，留空自动显示距离）')),
              const SizedBox(height: 6),
              segPrefixChips(segLabelCtl, autoDist: _segAutoDist),
              const SizedBox(height: 8),
              TextField(
                  controller: distCtl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('到上一点距离（米，留空自动）')),
              const SizedBox(height: 8),
              TextField(
                  controller: slackCtl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('本段接头盘留（米，结算用量=丈量+盘留）')),
              const SizedBox(height: 8),
              TextField(
                  controller: segCableCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('本段光缆型号（如 48芯GYTS，沿线标注并计入材料统计）')),
              const SizedBox(height: 8),
              const Text('本段敷设方式（决定连线颜色）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(
                children: [
                  for (final kv in const {
                    0: '默认',
                    1: '架空',
                    2: '埋地',
                    3: '管道'
                  }.entries)
                    Expanded(
                      child: RadioListTile<int>(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(kv.value,
                            style: const TextStyle(
                                color: kTextMain, fontSize: 12)),
                        value: kv.key,
                        groupValue: segKind,
                        activeColor: kAccent,
                        onChanged: (v) => setSt(() => segKind = v!),
                      ),
                    ),
                ],
              ),
            ],
            if (isWell) ...[
              const SizedBox(height: 8),
              const Text('管孔（可选）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: holesCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('总孔数（如 12）'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: usedCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('已占用孔数（如 4）'))),
              ]),
            ],
            if (isTopoBox) ...[
              const SizedBox(height: 8),
              const Text('光分路器分光比（可选，如 1:8 / 1:16 / 1:32）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              const SizedBox(height: 4),
              TextField(
                  controller: ratioCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('分光比')),
            ],
            if (isPole) ...[
              const SizedBox(height: 8),
              const Text('杆（可选，杆高进工程量分列）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: poleHeightCtl,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('杆高（米，如 8 / 10）'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: guyCountCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('拉线条数'))),
              ]),
              const SizedBox(height: 8),
              TextField(
                  controller: guyKindCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('拉线类型（如 普通 / 撑杆 / 高桩）')),
              Wrap(spacing: 6, children: [
                for (final k in const ['普通', '撑杆', '高桩', '四方拉线'])
                  ActionChip(
                    label: Text(k, style: const TextStyle(fontSize: 11)),
                    onPressed: () => guyKindCtl.text = k,
                  ),
              ]),
            ],
            if (isJoint) ...[
              const SizedBox(height: 8),
              const Text('接头盒（可选）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: jointModelCtl,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('型号（如 24芯卧式）'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: jointCoresCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('芯数'))),
              ]),
            ],
            if (isBox) ...[
              const SizedBox(height: 8),
              const Text('箱体端口（可选，已用≤总数）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: portTotalCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('端口总数（如 16）'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: portUsedCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('已用端口'))),
              ]),
            ],
            _attachmentSection(context, label, attachments, setSt),
          ],
        ),
      ),
    ),
    actions: [
      // 续画分支 / 拖动点位仅对草稿（编辑态）有效；收藏工程里的点点开即可改名/备注/拍照。
      if ((st.mode == AppMode.edit || st.mode == AppMode.view) &&
          sourceCid.isEmpty) ...[
        if (label.typeId != 'text' && label.typeId != 'track')
          darkTextBtn('从此点续画分支', () {
            Navigator.pop(context);
            st.setMode(AppMode.edit);
            st.startRouteFrom(label);
            toast(context,
                '已从「${label.name.isEmpty ? label.type.name : label.name}」开始新分支杆路，继续点地图绘制');
          }, color: kGreen),
        darkTextBtn('拖动点位', () {
          Navigator.pop(context);
          st.draggingLabelId = label.id;
          st.refreshUi();
          toast(context,
              '拖动模式：在地图上点一下，把「${label.name.isEmpty ? label.type.name : label.name}」移到那里');
        }),
      ],
      if (st.hasFix && st.curLat != null && st.curLon != null)
        darkTextBtn('移到当前定位', () {
          if (sourceCid.isEmpty &&
              (label.lat != st.curLat || label.lon != st.curLon)) {
            st.pushUndoSnapshot(); // 移位可撤销（打开弹窗不再预压快照）
          }
          label.lat = st.curLat!;
          label.lon = st.curLon!;
          if (sourceCid.isEmpty) {
            st.updateLabel(label);
          } else {
            st.updateOverlayLabel(sourceCid, label);
          }
          Navigator.pop(context);
          toast(context, '已把「${label.name.isEmpty ? label.type.name : label.name}」移到当前定位位置');
        }, color: kGreen),
      darkTextBtn('删除点', () async {
        if (sourceCid.isEmpty) {
          Navigator.pop(context);
          st.removeLabel(label); // 草稿删除自带快照，可撤销
        } else {
          // 收藏点删除不可撤销，先确认；确认框叠在本弹窗之上。
          if (!await confirmRemoveOverlayLabel(context, label)) return;
          if (context.mounted) Navigator.pop(context);
          await st.removeOverlayLabel(sourceCid, label);
        }
      }, color: TokC.danger),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        label.name = nameCtl.text.trim();
        label.note = noteCtl.text.trim();
        label.segKind = segKind;
        label.splitterRatio = ratioCtl.text.trim();
        label.distLabel = segLabelCtl.text.trim();
        final d = double.tryParse(distCtl.text.trim());
        label.distanceM = (d != null && d > 0) ? d : null;
        final sk = double.tryParse(slackCtl.text.trim());
        label.slackM = (sk != null && sk > 0) ? sk : 0;
        label.segCable = segCableCtl.text.trim();
        label.holes = int.tryParse(holesCtl.text.trim()) ?? 0;
        label.usedHoles = int.tryParse(usedCtl.text.trim()) ?? 0;
        // v3.57 通信表单字段
        final ph = double.tryParse(poleHeightCtl.text.trim());
        label.poleHeightM = (ph != null && ph > 0) ? ph : 0;
        label.guyCount = int.tryParse(guyCountCtl.text.trim()) ?? 0;
        label.guyKind = guyKindCtl.text.trim();
        label.jointModel = jointModelCtl.text.trim();
        label.jointCores = int.tryParse(jointCoresCtl.text.trim()) ?? 0;
        label.portTotal = int.tryParse(portTotalCtl.text.trim()) ?? 0;
        label.portUsed = int.tryParse(portUsedCtl.text.trim()) ?? 0;
        label.attachments = attachments;
        label.iconColor = iconColor;
        // 照片增删随保存提交：弹窗内只改本地 photos 列表，取消不生效；
        // overlay 点走 updateOverlayLabel 写回收藏文件（旧代码照片即时
        // updateLabel，overlay 时写的是草稿，收藏文件根本没更新）。
        label.photoPaths = List<String>.from(photos);
        if (label.portTotal > 0 && label.portUsed > label.portTotal) {
          toast(context, '提示：已用端口超过端口总数，已保存，请核对');
        }
        committed = true;
        Navigator.pop(context);
        if (sourceCid.isEmpty) {
          // 懒压：内容真的变了才压旧快照（并清重做）；没变不产生空撤销步。
          if (beforeSnap != null &&
              st.currentSnapshotString != beforeSnap) {
            st.pushUndoSnapshotString(beforeSnap);
          }
          st.updateLabel(label);
        } else {
          st.updateOverlayLabel(sourceCid, label);
        }
      }),
    ],
  );
  if (!committed) {
    // 取消/关闭：弹窗内新挂的照片与附件文件已拷贝进 photos/，但引用
    // 没有提交——删掉这些孤儿文件，label 本身未被改动。
    for (final rel in photos) {
      if (!originalPhotos.contains(rel)) {
        await PhotoService.deleteFile(rel);
      }
    }
    for (final a in attachments) {
      if (!originalAttachmentFiles.contains(a.file)) {
        await PhotoService.deleteFile(a.file);
      }
    }
  }
}


/// 竣工模式逐点弹窗（用户 2026-12-13 明确要求恢复）：
/// 地图上点出的距离肯定不准，竣工资料要的是实测丈量值——
/// 每落一点（第 2 点起）自动弹出本框，改完距离保存，再点下一点。
/// 设计模式不弹（连续打点不打断）；首点无上一点不弹。
Future<void> showCompletionSegDialog(
    BuildContext context, AppState st, MapLabel label) async {
  final prev = st.previousChainLabel(label);
  if (prev == null) return; // 无上一点不弹，也不能先压空快照清重做
  // 懒压：打开只存旧快照，保存且内容变了才压（撤销只回退本次距离
  // 修改，不撤刚落的点；跳过/无改动不产生空撤销步、不清重做）。
  final beforeSnap = st.currentSnapshotString;
  final auto = GeoUtil.haversine(prev.lat, prev.lon, label.lat, label.lon);
  final distCtl = TextEditingController(
      text: (label.distanceM ?? auto).toStringAsFixed(1));
  final slackCtl = TextEditingController(
      text: label.slackM > 0 ? fmtSlack(label.slackM) : '');
  var prefix = '';
  final m = RegExp(r'^[^0-9]+').firstMatch(label.distLabel);
  if (m != null) prefix = m.group(0)!;
  await showDarkDialog(
    context,
    title: '竣工距离 · 第 ${label.seq} 点',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('地图自动距离 ${auto.toStringAsFixed(1)} 米，改成实测丈量值：',
              style: const TextStyle(color: kTextSub, fontSize: 12.5)),
          const SizedBox(height: 8),
          TextField(
            controller: distCtl,
            autofocus: true,
            keyboardType:
                const TextInputType.numberWithOptions(decimal: true),
            style: const TextStyle(
                color: kTextMain, fontSize: 22, fontWeight: FontWeight.bold),
            decoration: dec('到上一点距离（米）'),
            onTap: () => distCtl.selection = TextSelection(
                baseOffset: 0, extentOffset: distCtl.text.length),
          ),
          const SizedBox(height: 10),
          const Text('敷设方式（可选，点选后标注如「架42.5」）',
              style: TextStyle(color: kTextSub, fontSize: 12)),
          const SizedBox(height: 6),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final p in const [
              '埋', '管', '吊', '架', '钉', '槽', '桥', '顶棚', '暗', '竖',
            ])
              InkWell(
                onTap: () => setSt(() => prefix = prefix == p ? '' : p),
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: prefix == p ? kAccent : Colors.white,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: prefix == p ? kAccent : TokC.divider),
                  ),
                  child: Text(p,
                      style: TextStyle(
                          color: prefix == p ? Colors.white : kTextMain,
                          fontSize: 14,
                          fontWeight: FontWeight.w600)),
                ),
              ),
          ]),
          const SizedBox(height: 10),
          TextField(
            controller: slackCtl,
            keyboardType:
                const TextInputType.numberWithOptions(decimal: true),
            style: const TextStyle(color: kTextMain, fontSize: 15),
            decoration: dec('本段接头盘留（米，可留空）'),
          ),
        ],
      ),
    ),
    actions: [
      darkTextBtn('跳过（用自动）', () => Navigator.pop(context),
          color: kTextSub),
      darkTextBtn('保存', () {
        final d = double.tryParse(distCtl.text.trim());
        if (d != null && d > 0) {
          label.distanceM = d;
          label.distLabel =
              prefix.isEmpty ? '' : '$prefix${_segAutoDistText(d)}';
        }
        final sk = double.tryParse(slackCtl.text.trim());
        label.slackM = (sk != null && sk > 0) ? sk : 0;
        Navigator.pop(context);
        if (st.currentSnapshotString != beforeSnap) {
          st.pushUndoSnapshotString(beforeSnap);
        }
        st.updateLabel(label);
      }),
    ],
  );
}

// ---- 现场取证照片（奥维标签附件式） ----

/// 属性对话框内的照片缩略图条：拍照/相册挂接，点击看大图，长按删除。
Widget _photoStripSection(BuildContext context, MapLabel label,
    List<String> photos, void Function(void Function()) setSt) {
  // 照片增删只改弹窗本地列表，随「保存」提交、取消不生效（旧代码即时
  // updateLabel 落盘，取消也生效；overlay 点还写错到草稿）。
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 8),
      Text('现场取证照片${photos.isEmpty ? '' : ' ${photos.length} 张'}（点缩略图看大图，长按删除）',
          style: const TextStyle(color: kTextSub, fontSize: 11)),
      const SizedBox(height: 6),
      Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Expanded(
          child: photos.isEmpty
              ? const Text('尚无照片，可拍照或从相册挂接',
                  style: TextStyle(color: Color(0xFF78828E), fontSize: 12))
              : SizedBox(
                  height: 68,
                  // 横向 ListView（viewport）在 AlertDialog 算 intrinsic
                  // 宽度时会抛错；照片数量有限，横向滚动 Row 即可。
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(children: [
                      for (var i = 0; i < photos.length; i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        GestureDetector(
                      onTap: () => _showPhotoViewer(context, photos[i]),
                      onLongPress: () async {
                        final del = await showDialog<bool>(
                          context: context,
                          builder: (dctx) => AlertDialog(
                            backgroundColor: kPanelBg,
                            title: const Text('删除照片？',
                                style: TextStyle(
                                    color: kTextMain, fontSize: 15)),
                            content: Text('保存后移除该照片；点「取消」则不生效。照片文件保留，可在设置里清理孤儿文件。',
                                style: const TextStyle(
                                    color: kTextSub, fontSize: 12)),
                            actions: [
                              TextButton(
                                  onPressed: () =>
                                      Navigator.pop(dctx, false),
                                  child: const Text('取消')),
                              TextButton(
                                  onPressed: () => Navigator.pop(dctx, true),
                                  child: const Text('删除',
                                      style: TextStyle(
                                          color: TokC.danger))),
                            ],
                          ),
                        );
                        if (del != true) return;
                        photos.removeAt(i); // 只改本地列表，保存才提交
                        setSt(() {});
                      },
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: FutureBuilder<String>(
                          future: PhotoService.absPath(photos[i]),
                          builder: (c, snap) => snap.hasData
                              ? Image.file(File(snap.data!),
                                  width: 64,
                                  height: 64,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Container(
                                      width: 64,
                                      height: 64,
                                      color: TokC.field,
                                      child: const Icon(Icons.broken_image,
                                          color: kTextSub, size: 20)))
                              : Container(
                                  width: 64,
                                  height: 64,
                                  color: TokC.field),
                        ),
                        ),
                        ),
                      ],
                    ]),
                  ),
                ),
        ),
        IconButton(
          // 桌面无相机：入口降级为「选择图片文件」。
          tooltip: PlatformCaps.hasCamera ? '拍照取证' : '选择图片文件',
          icon: Icon(PlatformCaps.hasCamera ? Icons.photo_camera : Icons.folder_open,
              color: kAccent, size: 22),
          onPressed: () => _pickAndAttachPhoto(
              context, label, photos, ImageSource.camera, setSt),
        ),
        IconButton(
          tooltip: '从相册选择',
          icon: const Icon(Icons.photo_library, color: kAccent, size: 22),
          onPressed: () => _pickAndAttachPhoto(
              context, label, photos, ImageSource.gallery, setSt),
        ),
      ]),
    ],
  );
}

Future<void> _pickAndAttachPhoto(
    BuildContext context,
    MapLabel label,
    List<String> photos,
    ImageSource src,
    void Function(void Function()) setSt) async {
  try {
    String? path;
    if (src == ImageSource.camera && !PlatformCaps.hasCamera) {
      // 桌面无相机：降级为「选择图片文件」（file_picker），仍走 PhotoService.importFile。
      final picked = await FilePicker.platform.pickFiles(type: FileType.image);
      if (picked == null || picked.files.isEmpty) return; // 用户取消：静默返回
      final f = picked.files.first;
      path = f.path;
      if ((path == null || path.isEmpty) && f.bytes != null) {
        // 少数平台只给内存字节：落临时文件后走同一条拷贝链路。
        final tmp = File('${Directory.systemTemp.path}/${f.name}');
        await tmp.writeAsBytes(f.bytes!, flush: true);
        path = tmp.path;
      }
    } else {
      final f = await ImagePicker()
          .pickImage(source: src, maxWidth: 2560, imageQuality: 85);
      path = f?.path;
    }
    if (path == null || path.isEmpty) return;
    final rel = await PhotoService.importFile(label.id, path);
    if (rel == null) {
      if (context.mounted) toast(context, '照片保存失败');
      return;
    }
    photos.add(rel); // 只进本地列表，保存才写 label.photoPaths 并落盘
    setSt(() {});
  } catch (e) {
    if (context.mounted) toast(context, '获取照片失败：$e');
  }
}

/// 附件区（v3.57）：文档/音频等非照片附件，带说明；只删引用不删文件。
Widget _attachmentSection(BuildContext context, MapLabel label,
    List<Attachment> attachments, void Function(void Function()) setSt) {
  String kindName(String k) => switch (k) {
        'photo' => '照片',
        'doc' => '文档',
        'audio' => '录音',
        _ => '其他',
      };
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 8),
      Row(children: [
        Expanded(
          child: Text('附件${attachments.isEmpty ? '' : ' ${attachments.length} 个'}（文档/录音等，带说明）',
              style: const TextStyle(color: kTextSub, fontSize: 11)),
        ),
        TextButton.icon(
          icon: const Icon(Icons.attach_file, size: 16, color: kAccent),
          label: const Text('添加附件',
              style: TextStyle(color: kAccent, fontSize: 12)),
          onPressed: () async {
            final picked = await FilePicker.platform.pickFiles();
            if (picked == null || picked.files.isEmpty) return;
            final f = picked.files.first;
            var path = f.path;
            if ((path == null || path.isEmpty) && f.bytes != null) {
              final tmp = File('${Directory.systemTemp.path}/${f.name}');
              await tmp.writeAsBytes(f.bytes!, flush: true);
              path = tmp.path;
            }
            if (path == null || path.isEmpty) return;
            final rel = await PhotoService.importFile(label.id, path);
            if (rel == null) {
              if (context.mounted) toast(context, '附件保存失败');
              return;
            }
            attachments.add(Attachment(
              file: rel,
              kind: PhotoService.attachmentKind(f.name),
              ts: DateTime.now().millisecondsSinceEpoch,
            ));
            setSt(() {});
          },
        ),
      ]),
      for (var i = 0; i < attachments.length; i++)
        Row(children: [
          const Icon(Icons.insert_drive_file_outlined,
              color: kTextSub, size: 16),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${kindName(attachments[i].kind)} · ${attachments[i].file}'
              '${attachments[i].caption.isEmpty ? '' : ' · ${attachments[i].caption}'}',
              style: const TextStyle(color: kTextMain, fontSize: 12),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.edit_note, color: kTextSub, size: 18),
            tooltip: '编辑说明',
            onPressed: () async {
              final ctl =
                  TextEditingController(text: attachments[i].caption);
              String? cap;
              await showDarkDialog(
                context,
                title: '附件说明',
                width: 420,
                content: TextField(
                    controller: ctl,
                    style: const TextStyle(color: kTextMain, fontSize: 14),
                    decoration: dec('说明（如 竣工单扫描件）')),
                actions: [
                  darkTextBtn('取消', () => Navigator.pop(context),
                      color: kTextSub),
                  darkTextBtn('保存', () {
                    cap = ctl.text.trim();
                    Navigator.pop(context);
                  }),
                ],
              );
              if (cap != null) {
                attachments[i].caption = cap!;
                setSt(() {});
              }
            },
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.delete_outline, color: TokC.danger, size: 18),
            tooltip: '移除附件（只删引用，不删文件）',
            onPressed: () => setSt(() => attachments.removeAt(i)),
          ),
        ]),
    ],
  );
}

/// 照片大图查看（双指缩放/平移）。
Future<void> _showPhotoViewer(BuildContext context, String relName) async {
  final abs = await PhotoService.absPath(relName);
  if (!context.mounted) return;
  await showDarkDialog(
    context,
    title: '取证照片',
    content: SizedBox(
      height: 340,
      child: InteractiveViewer(
        maxScale: 4,
        child: Center(
          child: Image.file(File(abs),
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const Text('照片文件不存在',
                  style: TextStyle(color: kTextSub))),
        ),
      ),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}


/// 文字标注落点后立即输入内容。
Future<void> showTextPrompt(
    BuildContext context, AppState st, MapLabel label) async {
  final ctl = TextEditingController();
  await showDarkDialog(
    context,
    title: '文字标注',
    content: TextField(
        controller: ctl,
        autofocus: true,
        style: const TextStyle(color: kTextMain, fontSize: 14),
        decoration: dec('输入标注文字（如：这里转角、预留2孔）')),
    actions: [
      darkTextBtn('删除', () {
        st.removeLabel(label);
        Navigator.pop(context);
      }, color: TokC.danger),
      darkTextBtn('确定', () {
        label.name = ctl.text.trim();
        if (label.name.isEmpty) {
          st.removeLabel(label);
        } else {
          st.updateLabel(label);
        }
        Navigator.pop(context);
      }),
    ],
  );
}

// ================= 保存收藏 =================

Future<void> showFinishDialog(BuildContext context, AppState st) async {
  if (st.labels.isEmpty) {
    toast(context, '草稿为空，无需保存');
    return;
  }
  final nameCtl = TextEditingController(text: st.projectName);
  var folder = st.folderId;
  final folders = st.folders;

  await showDarkDialog(
    context,
    title: '保存收藏',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
              controller: nameCtl,
              autofocus: st.projectName.isEmpty,
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('项目名称')),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            value: folders.any((f) => f.id == folder) ? folder : '',
            dropdownColor: TokC.field,
            isExpanded: true,
            style: const TextStyle(color: kTextMain, fontSize: 13),
            decoration: dec('所属文件夹'),
            items: [
              for (final f in folders)
                DropdownMenuItem(value: f.id, child: Text(f.name)),
            ],
            onChanged: (v) => setSt(() => folder = v ?? ''),
          ),
          const SizedBox(height: 10),
          Text('共 ${st.labels.length} 个点 · ${st.editModeName == 'completion' ? '竣工模式' : '设计模式'}',
              style: const TextStyle(color: kTextSub, fontSize: 12)),
        ],
      ),
    ),
    actions: [
      darkTextBtn('新建文件夹', () async {
        final fCtl = TextEditingController();
        var done = false; // 与左栏 _addFolder 同口径：回车/按钮只许建一次
        Future<void> submit() async {
          if (done) return;
          done = true;
          Navigator.pop(context);
          final f = await st.store.addFolder(fCtl.text.trim());
          await st.refreshCollections();
          if (context.mounted) {
            // 重新打开保存对话框并选中新文件夹
            st.folderId = f.id;
            showFinishDialog(context, st);
          }
        }

        await showDarkDialog(context,
            title: '新建文件夹',
            content: TextField(
                controller: fCtl,
                autofocus: true,
                onSubmitted: (_) => submit(),
                style: const TextStyle(color: kTextMain),
                decoration: dec('文件夹名称')),
            actions: [
              darkTextBtn('取消', () => Navigator.pop(context),
                  color: kTextSub),
              darkTextBtn('创建', () => submit(), color: kGreen),
            ]);
      }, color: kGreen),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () async {
        st.projectName = nameCtl.text.trim();
        st.folderId = folder;
        Navigator.pop(context);
        try {
          await st.finishCollection();
          if (context.mounted) toast(context, '已保存到收藏');
        } catch (e) {
          if (context.mounted) toast(context, '保存失败：$e');
        }
      }, color: kGreen),
    ],
  );
}

// ================= 导出 =================

Future<void> showExportDialog(BuildContext context, List<MapLabel> labels,
    String name,
    {String segPrefix = '', AppState? st, String bridgeCid = ''}) async {
  if (labels.isEmpty) {
    toast(context, '没有可导出的数据');
    return;
  }

  await showDarkDialog(
    context,
    title: '导出成果',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _exportTile('📐 DXF 路由图（CAD 可直接打开）', () async {
              Navigator.pop(context);
              await showDxfOptions(context, labels, name, segPrefix: segPrefix);
            }),
            _exportTile('🌍 KML（谷歌地球 / 奥维）', () async {
              Navigator.pop(context);
              try {
                final f = await KmlExporter.export(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '导出失败：$e');
              }
            }),
            _exportTile('📋 杆点坐标 CSV（Excel）', () async {
              Navigator.pop(context);
              try {
                final f = await CsvExporter.exportPoles(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '导出失败：$e');
              }
            }),
            _exportTile('🔌 芯线占用表 CSV（含校验）', () async {
              Navigator.pop(context);
              try {
                final (f, warns) =
                    await CsvExporter.exportCoreTable(name, labels);
                if (context.mounted) {
                  toast(context,
                      warns > 0 ? '导出完成，发现 $warns 条告警' : '导出完成，校验全部通过');
                  shareFile(context, f);
                }
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            _exportTile('🖼 配线拓扑图 PNG', () async {
              Navigator.pop(context);
              try {
                final f = await TopoPngExporter.render(labels, name, 1400);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            _exportTile('📊 材料统计表 CSV（分类数量/分段长度/盘留）', () async {
              Navigator.pop(context);
              try {
                final f = await CsvExporter.exportMaterialStats(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            _exportTile('🧾 工程量清单 CSV（451 号文口径）', () async {
              Navigator.pop(context);
              try {
                final f = await CsvExporter.exportBoq(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            if (st != null && bridgeCid.isNotEmpty)
              _exportTile('📤 发送到 CadCraft（标签+轨迹，经同步桥接）', () async {
                Navigator.pop(context);
                await showCadcraftBridgeSendDialog(context, st,
                    labels: labels, cid: bridgeCid, name: name);
              }),
            _exportTile('📤 发送到 CadCraft（GeoJSON + 带地理参照 DXF 文件）',
                () async {
              Navigator.pop(context);
              try {
                final r =
                    await CadcraftSend.generate(name: name, labels: labels);
                if (!context.mounted) return;
                if (r.warnings.isNotEmpty) {
                  toast(context, 'DXF 警告：${r.warnings.join('；')}');
                }
                // GeoJSON+DXF 一次分享带齐，不再连续弹两个分享面板。
                await shareFiles(context, [r.geojsonFile, r.dxfFile]);
              } catch (e) {
                if (context.mounted) toast(context, '导出失败：$e');
              }
            }),
          ],
        ),
      ),
    ),
    actions: [darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub)],
  );
}

Widget _exportTile(String title, VoidCallback onTap) => InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
        margin: const EdgeInsets.only(bottom: 4),
        decoration: BoxDecoration(
          color: TokC.field,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(children: [
          Expanded(
              child: Text(title,
                  style: const TextStyle(color: kTextMain, fontSize: 13))),
          const Icon(Icons.chevron_right, color: kTextSub, size: 18),
        ]),
      ),
    );

Future<void> showDxfOptions(BuildContext context, List<MapLabel> labels,
    String name,
    {String segPrefix = ''}) async {
  // 选项记忆：下次导出默认沿用上次勾选
  final prefs = await SharedPreferences.getInstance();
  bool opt(String k, bool def) => prefs.getBool(k) ?? def;
  var symbols = opt('dxfSymbols', true);
  var surroundings = opt('dxfSurroundings', true);
  var stakes = opt('dxfStakes', true);
  var legend = opt('dxfLegend', true);
  var redline = opt('dxfRedline', false);
  var straightened = opt('dxfStraightened', false);
  // —— 本次新增 ——
  // 默认 **R12**（已用 ezdxf 严格打开验证；最广兼容）。R2000 可选且同样结构合法。
  var version = (prefs.getString('dxfVersion') ?? 'r12') == 'r2000'
      ? DxfVersion.r2000
      : DxfVersion.r12;
  var layerRoads = opt('dxfLayerRoads', true);
  var layerBldOutline = opt('dxfLayerBldOutline', true);
  // 建筑轮廓图源（v3.50）：自动合并（默认）/ 只用网络 / 只用内置
  var buildingSource =
      BuildingSource.fromName(prefs.getString('dxfBuildingSource'));
  // 道路图源（v3.53）：自动合并（默认）/ 只用网络 / 只用内置
  var roadSource = RoadSource.fromName(prefs.getString('dxfRoadSource'));
  var layerBldFill = opt('dxfLayerBldFill', false); // 建筑填充默认关
  var minorRoadNames = opt('dxfMinorRoadNames', false); // 小路也标路名默认关
  var layerPlaces = opt('dxfLayerPlaces', true);
  var tdtFallback = opt('dxfTdtFallback', true);
  var refreshBasemap = false;
  // 本地开源矢量底图（离线）：一次导入、项目级长期复用。
  final localStore = await LocalBasemapStore.open();
  var hasLocal = localStore.exists();
  BasemapData? localBm = hasLocal ? await localStore.load() : null;
  if (localBm == null) hasLocal = false;
  final localMeta = localStore.meta();
  var useLocal = hasLocal && opt('dxfUseLocal', true);
  // 底图外扩范围：预设档位 + 自定义。
  // 自定义值直接恢复（不再强制回落到默认档）；不在预设档位里时
  // UI 显示为「自定义(xxx)」并选中。
  const rangeOptions = <double>[30, 50, 100, 200, 300, 500, 880];
  // 默认 **沿线 50m**（线路设计口径：用户明确"轨迹附近 50 米就好"）。
  // 原默认 880m → 100m → 现在 50m；用户手选过的值仍按记忆走。
  var rangeM = prefs.getDouble('dxfRangeM') ?? 50;
  // **底图覆盖口径（v3.34）**
  // true  = 整幅图框（默认）：图框内整幅图都有底图，这是商业出图口径；
  // false = 沿线走廊：只看杆路两侧 rangeM 米（旧口径，出图会大面积空白）。
  var coverageFrame = opt('dxfCoverageFrame', true);
  final corridorCtl =
      TextEditingController(text: prefs.getString('dxfCorridor') ?? '0');

  // —— 出图口径（用户指定，现场统一）——
  // 比例固定 1:3000：自动估算会随线路长度漂移，同一段路两次导出对不上。
  // 0 表示"自动"（旧行为，保留给临时查看用）。
  var fixedScale = prefs.getInt('dxfFixedScale') ?? 3000;
  // 杆路多段线全局宽度（纸面毫米）：用户指定 0.5mm。
  var rodWidthMm = prefs.getDouble('dxfRodWidthMm') ?? 0.5;
  // 是否在符号上方写名称：默认关（用户口径"块中间没有原字"）。
  var showNames = opt('dxfShowNames', false);

  // —— 道路样式与宽度（v3.30）——
  var roadStyle = RoadStyle.values.firstWhere(
    (s) => s.name == (prefs.getString('dxfRoadStyle') ?? ''),
    orElse: () => RoadStyle.hollow,
  );
  var roadWidthScale = prefs.getDouble('dxfRoadWidthScale') ?? 1.0;
  // 道路总宽度（纸面毫米）。用户口径："路的宽度可以自定义，
  // 道路的线宽永远是 0.000"。0 = 按等级默认。
  var roadWidthMm = prefs.getDouble('dxfRoadWidthMm') ?? 0.0;
  var mergeDualRoads = prefs.getBool('dxfMergeDualRoads') ?? true;

  // —— 图框（用户 DXF，原样搬用，尺寸不变）——
  var useFrame = opt('dxfUseFrame', true);
  // 图框规格（用户口径："弄个选择，比如选择 A3 或者 A4"）
  var frameSize = FrameSize.values.firstWhere(
    (s) => s.name == (prefs.getString('dxfFrameSize') ?? ''),
    orElse: () => FrameLibrary.defaultSize,
  );

  // —— 出图颜色（用户口径："标签的颜色实现可选，现在只有黑色"）——
  // 值为 0xRRGGBB，0 = 用图层默认色。三个常用项：符号/距离/杆路。
  var labelColor = prefs.getInt('dxfLabelColor') ?? 0;
  var distColor = prefs.getInt('dxfDistColor') ?? 0;
  var rodColor = prefs.getInt('dxfRodColor') ?? 0;

  // —— 字体高度与标签倍率（用户可调）——
  var distFontMm = prefs.getDouble('dxfDistFontMm') ?? 2.5;
  var symbolScale = prefs.getDouble('dxfSymbolScale') ?? 1.0;
  // 指北针（圆+三角）与图签栏，用户可关
  var showNorth = opt('dxfShowNorth', true);
  var showTitle = opt('dxfShowTitle', true);

  // —— 搜索/兜底 key（导出与"底图检测"共用同一份，口径一致）——
  // 天地图 key：用户自定义优先，未配置则用内置兜底（单一来源）
  final userKey = prefs.getString(AppState.prefTdtKey)?.trim() ?? '';
  final tdtKey = userKey.isEmpty ? AppState.builtinTdtKey : userKey;
  // 高德 key：用户自定义优先，未配置则用内置兜底（开箱即用，搜索/地名兜底优选高德）
  final userAmapKey = prefs.getString(AppState.prefAmapKey)?.trim() ?? '';
  final amapKey = userAmapKey.isEmpty ? AppState.builtinAmapKey : userAmapKey;
  // Overpass 端点（底图数据源）：用户自定义优先、内置兜底；留空=全走内置境外镜像
  final overpassEndpoints =
      prefs.getString(AppState.prefOverpassEndpoints)?.trim() ?? '';
  // 高德/天地图检索 POI 实测为 GCJ-02；按用户设置决定是否纠偏（默认开）
  final convertGcj =
      prefs.getString(AppState.prefTdtCoordSys) != AppState.tdtCoordWgs84;

  // —— 导出前"底图抓到了什么"（R1-3）——
  // 用户反馈"导出来没东西却不知道为什么"：这里在**导出前**把三数据集的
  // 抓取结果（含失败原因）直接摊开，并提供「重试抓取」入口。
  BasemapFetchReport? probeReport;
  String probeError = '';
  bool probing = false;
  bool probeStarted = false;
  bool dialogOpen = true;

  Future<void> runProbe(
      {required bool refresh, required StateSetter refreshUi}) async {
    if (probing) return;
    probing = true;
    probeError = '';
    refreshUi(() {});
    try {
      // 探测与正式导出同一覆盖口径，否则"抓到了多少"和"导出了多少"对不上。
      final probeFrame = useFrame ? await FrameLibrary.load(frameSize) : null;
      final probeBbox = coverageFrame
          ? DxfExporter.coverageBboxFor(
              labels, probeFrame, fixedScale > 0 ? fixedScale : 3000)
          : null;
      final data = await BasemapFetcher.fetchFor(
        labels,
        rangeM: rangeM,
        bboxOverride: probeBbox,
        corridorMode: probeBbox == null,
        tdtKey: tdtKey,
        amapKey: amapKey,
        overpassEndpoints: overpassEndpoints,
        useTdt: tdtFallback,
        convertGcj: convertGcj,
        refresh: refresh,
        buildingSource: buildingSource,
        roadSource: roadSource,
      );
      probeReport = data.report;
    } catch (e) {
      probeError = '$e';
    }
    probing = false;
    if (dialogOpen) refreshUi(() {});
  }

  /// 底图抓取结果卡片（导出前可见 + 重试入口）。
  Widget probeCard(StateSetter refreshUi) {
    const small = TextStyle(color: kTextSub, fontSize: 11);
    final children = <Widget>[];
    if (probing) {
      children.add(const Row(children: [
        SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 2)),
        SizedBox(width: 8),
        Text('正在抓取底图…', style: small),
      ]));
    } else if (probeError.isNotEmpty) {
      children.add(Text('底图检测失败：$probeError',
          style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11)));
    } else if (probeReport != null) {
      final rep = probeReport!;
      final bad = !rep.hasVector;
      children.add(Text(
        '底图：${rep.summaryLine}',
        style: TextStyle(
            color: bad ? const Color(0xFFFF8A80) : kGreen, fontSize: 11.5),
      ));
      for (final s in rep.statusLines()) {
        children.add(Padding(
            padding: const EdgeInsets.only(top: 2), child: Text('· $s', style: small)));
      }
      if (bad) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            rep.anyEmptyAnswer
                ? '数据源返回空（疑似底图镜像故障，不是您的范围问题）：'
                    '请点「重试抓取（忽略缓存）」换镜像再取一次。'
                : '道路与建筑均为空：本次导出不会有矢量底图。'
                    '如需地形/建筑请放大范围或改用「导入 GeoJSON 底图」。',
            style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11),
          ),
        ));
      }
    } else {
      children.add(const Text('底图：未检测（点「检测底图」先看抓取结果再导出）',
          style: small));
    }
    children.add(const SizedBox(height: 2));
    children.add(Wrap(children: [
      TextButton(
        onPressed: probing
            ? null
            : () => runProbe(refresh: false, refreshUi: refreshUi),
        child: const Text('检测底图',
            style: TextStyle(color: kAccent, fontSize: 12.5)),
      ),
      TextButton(
        onPressed:
            probing ? null : () => runProbe(refresh: true, refreshUi: refreshUi),
        child: const Text('重试抓取（忽略缓存）',
            style: TextStyle(color: kAccent, fontSize: 12.5)),
      ),
    ]));
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
  }

  Widget subOption(String title, bool value, ValueChanged<bool> onChanged) =>
      CheckboxListTile(
        dense: true,
        contentPadding: const EdgeInsets.only(left: 16),
        title: Text(title,
            style: const TextStyle(color: kTextMain, fontSize: 12.5)),
        value: value,
        activeColor: kAccent,
        onChanged: (v) => onChanged(v ?? false),
      );

  await showDarkDialog(
    context,
    title: 'DXF 导出选项',
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        // 打开即自动检测一次（缓存命中几乎瞬时，未命中也不阻塞导出操作）。
        if (surroundings && !probeStarted) {
          probeStarted = true;
          Future<void>.microtask(
              () => runProbe(refresh: false, refreshUi: setSt));
        }
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('输出符号块（杆/井/箱按图例）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: symbols,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => symbols = v ?? true),
          ),
          // —— 出图口径（现场统一）——
          // 比例：固定 1:3000（可改）。自动估算会随线路长度漂移，
          // 同一段路两次导出对不上，交付时很麻烦。
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 2),
            child: Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              const Text('出图比例 1:',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 96,
                child: DropdownButtonFormField<int>(
                  value: const [0, 500, 1000, 2000, 2500, 3000, 5000, 10000]
                          .contains(fixedScale)
                      ? fixedScale
                      : 3000,
                  isDense: true,
                  dropdownColor: kPanelBg,
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('比例'),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('自动')),
                    DropdownMenuItem(value: 500, child: Text('500')),
                    DropdownMenuItem(value: 1000, child: Text('1000')),
                    DropdownMenuItem(value: 2000, child: Text('2000')),
                    DropdownMenuItem(value: 2500, child: Text('2500')),
                    DropdownMenuItem(value: 3000, child: Text('3000')),
                    DropdownMenuItem(value: 5000, child: Text('5000')),
                    DropdownMenuItem(value: 10000, child: Text('10000')),
                  ],
                  onChanged: (v) => setSt(() => fixedScale = v ?? 3000),
                ),
              ),
              const Text('杆路线宽(mm)',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 80,
                child: TextFormField(
                  initialValue: rodWidthMm.toString(),
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('0.5'),
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (v) =>
                      rodWidthMm = double.tryParse(v.trim()) ?? 0.5,
                ),
              ),
            ]),
          ),
          // —— 道路样式与宽度（v3.30，用户："有的是双线，我只要单线"+"太窄"）——
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 2),
            child: Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              const Text('道路',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(width: 10),
              for (final s in RoadStyle.values) ...[
                InkWell(
                  onTap: () => setSt(() => roadStyle = s),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: roadStyle == s
                          ? kAccent.withValues(alpha: 0.18)
                          : TokC.field,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: roadStyle == s ? kAccent : TokC.divider,
                        width: roadStyle == s ? 1.4 : 0.6,
                      ),
                    ),
                    child: Text(s.label,
                        style: TextStyle(
                          color: roadStyle == s ? kAccent : kTextMain,
                          fontSize: 12,
                        )),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              const SizedBox(width: 10),
              const Text('宽度(mm)',
                  style: TextStyle(color: kTextSub, fontSize: 12.5)),
              const SizedBox(width: 6),
              SizedBox(
                width: 70,
                child: TextFormField(
                  initialValue:
                      roadWidthMm > 0 ? roadWidthMm.toString() : '',
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('按等级'),
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (v) => roadWidthMm =
                      (double.tryParse(v.trim()) ?? 0).clamp(0.0, 20.0),
                ),
              ),
            ]),
          ),
          // 加宽时建筑随之外移的说明
          if (roadWidthMm > 0 || roadWidthScale > 1.0)
            const Padding(
              padding: EdgeInsets.only(left: 4, bottom: 4),
              child: Text('路加宽后，贴近道路的建筑会自动向外让开相同距离',
                  style: TextStyle(color: kTextSub, fontSize: 11.5)),
            ),
          if (roadStyle == RoadStyle.hollow)
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('合并双向车道、主辅道路的内侧线',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              subtitle: const Text('只保留道路走廊外侧边线；关闭后保留上下行各自边线',
                  style: TextStyle(color: kTextSub, fontSize: 11.5)),
              value: mergeDualRoads,
              activeColor: kAccent,
              onChanged: (v) => setSt(() => mergeDualRoads = v ?? true),
            ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('符号上方写名称（关＝只留图块，块中间干净）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: showNames,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => showNames = v ?? false),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('指北针（圆 + 正三角形符号）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: showNorth,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => showNorth = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('图签统计栏（左下角方框）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: showTitle,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => showTitle = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('使用图框（尺寸不变，装不下自动分幅）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: useFrame,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => useFrame = v ?? true),
          ),
          // 图框规格选择（A3 / A4 / 新块）
          if (useFrame)
            Padding(
              padding: const EdgeInsets.only(left: 4, top: 2, bottom: 6),
              child: Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                const Text('图框规格：',
                    style: TextStyle(color: kTextSub, fontSize: 12.5)),
                const SizedBox(width: 6),
                for (final s in FrameSize.values) ...[
                  InkWell(
                    onTap: () => setSt(() => frameSize = s),
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: frameSize == s
                            ? kAccent.withValues(alpha: 0.18)
                            : TokC.field,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: frameSize == s ? kAccent : TokC.divider,
                          width: frameSize == s ? 1.4 : 0.6,
                        ),
                      ),
                      child: Text(
                        '${s.label}（${s.widthMm.round()}×'
                        '${s.heightMm.round()}）',
                        style: TextStyle(
                          color: frameSize == s ? kAccent : kTextMain,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
              ]),
            ),
          // —— 字高与倍率（用户可调）——
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 2),
            child: Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              const Text('距离字高(mm)',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 74,
                child: TextFormField(
                  initialValue: distFontMm.toString(),
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('2.5'),
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (v) =>
                      distFontMm = double.tryParse(v.trim()) ?? 2.5,
                ),
              ),
              const Text('标签倍数',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 74,
                child: TextFormField(
                  initialValue: symbolScale.toString(),
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('1'),
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (v) =>
                      symbolScale = double.tryParse(v.trim()) ?? 1.0,
                ),
              ),
            ]),
          ),
          // —— 出图颜色（用户口径：不要只有黑色，要好几种可选）——
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 2),
            child: Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              const Text('出图颜色：',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(width: 4),
              _colorChip('符号', labelColor, (v) => setSt(() => labelColor = v)),
              _colorChip('距离', distColor, (v) => setSt(() => distColor = v)),
              _colorChip('杆路', rodColor, (v) => setSt(() => rodColor = v)),
            ]),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('杆路里程桩号（K0+000，竣工核对快）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: stakes,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => stakes = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('图例栏自动生成（图框内左下角）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: legend,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => legend = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('竣工图红色描边（杆路/管廊红色）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: redline,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => redline = v ?? false),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('附加拉直沿线配线图（长杆路分幅）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: straightened,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => straightened = v ?? false),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('管廊双线（输入走廊宽度米，0=单中心线）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: (double.tryParse(corridorCtl.text.trim()) ?? 0) > 0,
            activeColor: kAccent,
            onChanged: (v) => setSt(
                () => corridorCtl.text = v == true ? '2' : '0'),
          ),
          TextField(
              controller: corridorCtl,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('走廊宽度（米），如 2')),
          const Divider(color: TokC.divider),
          // —————— DXF 版本 ——————
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('R2000 专业格式（图层线宽/真彩/建筑填充 HATCH；默认 R12 最广兼容）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: version == DxfVersion.r2000,
            activeColor: kAccent,
            onChanged: (v) => setSt(() =>
                version = (v ?? false) ? DxfVersion.r2000 : DxfVersion.r12),
          ),
          if (version == DxfVersion.r2000)
            const Padding(
              padding: EdgeInsets.only(left: 16, bottom: 2),
              child: Text('提示：部分老 CAD 打开 R2000 可能提示"修复"；不确定就用 R12。',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
            ),
          const Divider(color: TokC.divider),
          // —————— 底图数据源与图层 ——————
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('自动添加周边底图矢量（建筑轮廓/道路/地名，联网·首次后离线复用）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: surroundings,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => surroundings = v ?? false),
          ),
          if (surroundings) ...[
            subOption('道路（分级双线描边 + 居中路名）', layerRoads,
                (v) => setSt(() => layerRoads = v)),
            if (layerRoads) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
                  child: Text('道路图源',
                      style: TextStyle(color: kTextSub, fontSize: 11)),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('自动合并（推荐）',
                            style: TextStyle(fontSize: 12)),
                        selected: roadSource == RoadSource.auto,
                        onSelected: (_) =>
                            setSt(() => roadSource = RoadSource.auto),
                      ),
                      ChoiceChip(
                        label: const Text('只用网络',
                            style: TextStyle(fontSize: 12)),
                        selected: roadSource == RoadSource.networkOnly,
                        onSelected: (_) =>
                            setSt(() => roadSource = RoadSource.networkOnly),
                      ),
                      ChoiceChip(
                        label: const Text('只用内置离线',
                            style: TextStyle(fontSize: 12)),
                        selected: roadSource == RoadSource.bundledOnly,
                        onSelected: (_) =>
                            setSt(() => roadSource = RoadSource.bundledOnly),
                      ),
                    ],
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 4),
                  child: Text(
                      switch (roadSource) {
                        RoadSource.auto =>
                          '网络道路优先，内置道路去重后补空白处（小路最全）',
                        RoadSource.networkOnly =>
                          '只画联网抓到的道路，与建筑精细轮廓同源；覆盖低的区域小路会少',
                        RoadSource.bundledOnly =>
                          '只画离线包里的道路，覆盖最全、无网可用；超出信阳覆盖时自动回落网络',
                      },
                      style: const TextStyle(color: kTextSub, fontSize: 10.5)),
                ),
              ),
            ],
            subOption('建筑轮廓', layerBldOutline,
                (v) => setSt(() => layerBldOutline = v)),
            if (layerBldOutline) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
                  child: Text('建筑轮廓图源',
                      style: TextStyle(color: kTextSub, fontSize: 11)),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('自动合并（推荐）',
                            style: TextStyle(fontSize: 12)),
                        selected: buildingSource == BuildingSource.auto,
                        onSelected: (_) =>
                            setSt(() => buildingSource = BuildingSource.auto),
                      ),
                      ChoiceChip(
                        label: const Text('只用网络精细',
                            style: TextStyle(fontSize: 12)),
                        selected: buildingSource == BuildingSource.networkOnly,
                        onSelected: (_) => setSt(
                            () => buildingSource = BuildingSource.networkOnly),
                      ),
                      ChoiceChip(
                        label: const Text('只用内置离线',
                            style: TextStyle(fontSize: 12)),
                        selected: buildingSource == BuildingSource.bundledOnly,
                        onSelected: (_) => setSt(
                            () => buildingSource = BuildingSource.bundledOnly),
                      ),
                    ],
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 4),
                  child: Text(
                      switch (buildingSource) {
                        BuildingSource.auto =>
                          '网络精细轮廓优先，内置粗矩形只补空白处（已去重）',
                        BuildingSource.networkOnly =>
                          '只画联网抓到的精细轮廓，与道路同源；覆盖低的区域建筑会少',
                        BuildingSource.bundledOnly =>
                          '只画离线包里的粗矩形，覆盖最全、无网可用；超出信阳覆盖时自动回落网络',
                      },
                      style: const TextStyle(color: kTextSub, fontSize: 10.5)),
                ),
              ),
            ],
            subOption('建筑填充（默认关，R2000=HATCH / R12=SOLID）', layerBldFill,
                (v) => setSt(() => layerBldFill = v)),
            subOption('小路也标路名（service/other，默认关）', minorRoadNames,
                (v) => setSt(() => minorRoadNames = v)),
            subOption('地名 / 小区名', layerPlaces,
                (v) => setSt(() => layerPlaces = v)),
            subOption('天地图地名兜底（OSM 缺名时补）', tdtFallback,
                (v) => setSt(() => tdtFallback = v)),
            subOption('刷新底图（忽略缓存，重新联网抓取）', refreshBasemap,
                (v) => setSt(() => refreshBasemap = v)),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, top: 6, bottom: 2),
                child: Text('底图覆盖范围',
                    style: TextStyle(color: kTextSub, fontSize: 11)),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, bottom: 4),
                child: Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      label: Text('整幅图框（推荐）',
                          style: const TextStyle(fontSize: 12)),
                      selected: coverageFrame,
                      onSelected: (_) => setSt(() => coverageFrame = true),
                    ),
                    ChoiceChip(
                      label: Text('沿线走廊',
                          style: const TextStyle(fontSize: 12)),
                      selected: !coverageFrame,
                      onSelected: (_) => setSt(() => coverageFrame = false),
                    ),
                    for (final r in rangeOptions)
                      ChoiceChip(
                        label: Text('${r.toInt()}m',
                            style: const TextStyle(fontSize: 12)),
                        selected: rangeM == r,
                        onSelected: (_) => setSt(() => rangeM = r),
                      ),
                    ChoiceChip(
                      label: Text(
                          rangeOptions.contains(rangeM)
                              ? '自定义…'
                              : '自定义(${rangeM.toInt()}m)',
                          style: TextStyle(
                              fontSize: 12,
                              color: rangeOptions.contains(rangeM)
                                  ? null
                                  : kAccent)),
                      selected: !rangeOptions.contains(rangeM),
                      onSelected: (_) async {
                        final v = await _promptCustomRange(context, rangeM);
                        if (v == null) return;
                        // 确认即持久化：下次打开直接恢复自定义值
                        await prefs.setDouble('dxfRangeM', v);
                        setSt(() => rangeM = v);
                      },
                    ),
                  ],
                ),
              ),
            ),
            // 底图数据源（Overpass 端点）提示：让用户导出前一眼看到走的哪条路
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
                child: Text(
                    '底图数据源（Overpass）：'
                    '${OverpassEndpoints.resolve(overpassEndpoints).length} 个端点'
                    '${overpassEndpoints.trim().isEmpty ? '（全内置·境外，可能较慢；可在设置里填自建反代）' : '（自定义优先）'}',
                    style: const TextStyle(color: kTextSub, fontSize: 10.5)),
              ),
            ),
            // R1-3：导出前把底图抓取结果摊开（含失败原因 + 重试入口）
            if (surroundings) probeCard(setSt),
            const Divider(color: TokC.divider),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
                child: Text('本地开源矢量底图（离线，无网也能出图）',
                    style: TextStyle(color: kTextSub, fontSize: 11)),
              ),
            ),
            if (hasLocal)
              subOption('优先使用已导入的本地底图', useLocal,
                  (v) => setSt(() => useLocal = v)),
            if (hasLocal)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Text(
                      '已导入：道路 ${localBm?.roads.length ?? 0} · 建筑 ${localBm?.buildings.length ?? 0} · 地名 ${localBm?.places.length ?? 0}'
                      '${(localMeta['sourceName'] as String?)?.isNotEmpty == true ? '（${localMeta['sourceName']}）' : ''}',
                      style: const TextStyle(color: kGreen, fontSize: 11)),
                ),
              )
            else
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Text('未导入：可导入自行下载的开源数据（GeoJSON：Polygon=建筑 / LineString=道路 / Point=地名）',
                      style: TextStyle(color: kTextSub, fontSize: 11)),
                ),
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Row(children: [
                  TextButton(
                    onPressed: () async {
                      final bm = await _showImportGeoJsonDialog(context);
                      if (bm == null) return;
                      localBm = bm;
                      hasLocal = true;
                      useLocal = true;
                      setSt(() {});
                    },
                    child: const Text('导入 GeoJSON 底图…',
                        style: TextStyle(color: kAccent, fontSize: 12.5)),
                  ),
                  if (hasLocal)
                    TextButton(
                      onPressed: () async {
                        final s = await LocalBasemapStore.open();
                        await s.clear();
                        localBm = null;
                        hasLocal = false;
                        useLocal = false;
                        setSt(() {});
                      },
                      child: const Text('清除本地底图',
                          style: TextStyle(color: kTextSub, fontSize: 12.5)),
                    ),
                ]),
              ),
            ),
          ],
          const Text('坐标系：以第一个点为原点的本地平面（米）',
              style: TextStyle(color: kTextSub, fontSize: 11)),
        ],
        ),
      );
      },
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('导出', () async {
        Navigator.pop(context);
        // 记住本次勾选，下次默认沿用
        prefs.setBool('dxfSymbols', symbols);
        prefs.setBool('dxfSurroundings', surroundings);
        prefs.setBool('dxfStakes', stakes);
        prefs.setBool('dxfLegend', legend);
        prefs.setBool('dxfRedline', redline);
        prefs.setBool('dxfStraightened', straightened);
        prefs.setString('dxfCorridor', corridorCtl.text.trim());
        prefs.setString(
            'dxfVersion', version == DxfVersion.r12 ? 'r12' : 'r2000');
        prefs.setBool('dxfLayerRoads', layerRoads);
        prefs.setBool('dxfLayerBldOutline', layerBldOutline);
        prefs.setString('dxfBuildingSource', buildingSource.name);
        prefs.setString('dxfRoadSource', roadSource.name);
        prefs.setBool('dxfLayerBldFill', layerBldFill);
        prefs.setBool('dxfMinorRoadNames', minorRoadNames);
        prefs.setBool('dxfLayerPlaces', layerPlaces);
        prefs.setBool('dxfTdtFallback', tdtFallback);
        prefs.setBool('dxfUseLocal', useLocal);
        prefs.setDouble('dxfRangeM', rangeM);
        prefs.setBool('dxfCoverageFrame', coverageFrame);
        // 出图口径：记住比例 / 线宽 / 是否写名称
        prefs.setInt('dxfFixedScale', fixedScale);
        prefs.setDouble('dxfRodWidthMm', rodWidthMm);
        prefs.setBool('dxfShowNames', showNames);
        // 图框与颜色
        prefs.setBool('dxfUseFrame', useFrame);
        prefs.setString('dxfFrameSize', frameSize.name);
        prefs.setString('dxfRoadStyle', roadStyle.name);
        prefs.setDouble('dxfRoadWidthScale', roadWidthScale);
        prefs.setDouble('dxfRoadWidthMm', roadWidthMm);
        prefs.setBool('dxfMergeDualRoads', mergeDualRoads);
        prefs.setInt('dxfLabelColor', labelColor);
        prefs.setInt('dxfDistColor', distColor);
        prefs.setInt('dxfRodColor', rodColor);
        prefs.setDouble('dxfDistFontMm', distFontMm);
        prefs.setDouble('dxfSymbolScale', symbolScale);
        prefs.setBool('dxfShowNorth', showNorth);
        prefs.setBool('dxfShowTitle', showTitle);
        // 进度弹窗（不可点掉）：底图联网抓取慢时此前只有一闪而过的
        // toast，用户以为「没反应」。生成完/失败都明确关弹窗给结果。
        showDarkDialog(context,
            title: '正在生成 DXF',
            barrierDismissible: false,
            content: const Row(children: [
              SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5)),
              SizedBox(width: 14),
              Expanded(
                child: Text('正在生成图纸（含周边底图抓取，网络慢时请稍等）…',
                    style: TextStyle(color: kTextMain, fontSize: 13)),
              ),
            ]));
        try {
          final corridor =
              double.tryParse(corridorCtl.text.trim()) ?? 0;
          final r = await DxfExporter.export(
            name: name,
            labels: labels,
            includeLabelSymbols: symbols,
            corridorWidth: corridor,
            includeSurroundings: surroundings,
            showStakes: stakes,
            showLegend: legend,
            completionRed: redline,
            straightenedWiring: straightened,
            version: version,
            rangeM: rangeM,
            coverage: coverageFrame
                ? BasemapCoverage.frame
                : BasemapCoverage.corridor,
            layerRoads: layerRoads,
            layerBuildingOutline: layerBldOutline,
            buildingSource: buildingSource,
            roadSource: roadSource,
            buildingFill: layerBldFill,
            showMinorRoadNames: minorRoadNames,
            layerPlaces: layerPlaces,
            segPrefix: segPrefix,
            placesTdtFallback: tdtFallback,
            tdtKey: tdtKey,
            // 高德 key（用户自配）：有则地名兜底优先用高德，无则回落天地图
            amapKey: amapKey,
            // Overpass 端点（用户自建反代优先、内置兜底）：留空=全走内置
            overpassEndpoints: overpassEndpoints,
            convertGcj: convertGcj,
            refreshBasemap: refreshBasemap,
            // 本地开源矢量底图（离线优先）；未勾选则走缓存/联网抓取。
            localBasemap: (surroundings && useLocal) ? localBm : null,
            // 出图口径（用户指定）：固定比例、杆路线宽、是否写名称
            fixedScale: fixedScale,
            rodLineWidthMm: rodWidthMm,
            showLabelNames: showNames,
            // 图框：用户 DXF 原样搬用（尺寸不变，装不下自动分幅）
            frame: useFrame ? await FrameLibrary.load(frameSize) : null,
            // 颜色覆盖：用户在"出图颜色"里选的自定义色
            colorOverrides: {
              if (labelColor != 0) 'BiaoQian': labelColor,
              if (distColor != 0) 'JuLi': distColor,
              if (rodColor != 0) 'GanLu': rodColor,
            },
            // 字高与符号倍率（用户可调；断线间隙随倍率自适应）
            distFontMm: distFontMm,
            symbolScale: symbolScale,
            // 指北针 / 图签栏（用户："方框和中间是正三角形的符号不要"）
            showNorthArrow: showNorth,
            showTitleBlock: showTitle,
            // 让"底图范围"档位对注入的本地底图也生效
            clipInjectedBasemap: true,
            // 道路样式与宽度（v3.30）
            roadStyle: roadStyle,
            roadWidthScale: roadWidthScale,
            roadWidthMm: roadWidthMm > 0 ? roadWidthMm : null,
            mergeDualCarriageways: mergeDualRoads,
          ).timeout(const Duration(seconds: 90),
              onTimeout: () => throw Exception(
                  '导出超时（90秒）：底图联网抓取太慢。可关掉「周边底图」再导出，或换个网络重试'));
          if (context.mounted) {
            Navigator.of(context, rootNavigator: true).pop();
            // 等进度弹窗退场动画结束再弹系统分享面板：iPad 上两个
            // popover 撞车会让分享面板静默不出现（用户实测「没反应」）。
            await Future<void>.delayed(const Duration(milliseconds: 350));
            if (!context.mounted) return;
            // 非致命警告 / 底图三态结构化说明（文件仍正常分享）
            if (r.warnings.isNotEmpty) {
              toast(context, r.warnings.join('\n'));
            }
            // 导出成功 → 弹系统分享面板（选共享给谁/用什么应用打开）
            final ok = await shareFile(context, r.file);
            if (!ok && context.mounted) {
              showDarkDialog(context,
                  title: 'DXF 已生成',
                  content: Text(
                      '文件已生成，但分享面板没弹出来。\n${r.file.path}',
                      style: const TextStyle(
                          color: kTextMain, fontSize: 13)),
                  actions: [
                    darkTextBtn('取消', () => Navigator.pop(context),
                        color: kTextSub),
                    darkTextBtn('重新分享', () async {
                      Navigator.pop(context);
                      await Future<void>.delayed(
                          const Duration(milliseconds: 350));
                      if (context.mounted) {
                        await shareFile(context, r.file);
                      }
                    }),
                  ]);
            }
          }
        } catch (e) {
          if (context.mounted) {
            Navigator.of(context, rootNavigator: true).pop();
            showDarkDialog(context,
                title: '导出失败',
                content: Text('$e',
                    style:
                        const TextStyle(color: kTextMain, fontSize: 13)),
                actions: [
                  darkTextBtn(
                      '知道了', () => Navigator.pop(context)),
                ]);
          }
        }
      }),
    ],
  );
  // 对话框已关闭：底图检测若仍在跑，不再回调 setSt（避免对已卸载节点刷新）
  dialogOpen = false;
}

/// R1：自定义底图外扩范围（米，限 20~5000）。
/// 合法输入确认后返回该值（调用方负责持久化）；取消返回 null；
/// 非法输入 toast 提示且弹窗保留，返回 null。
Future<double?> _promptCustomRange(BuildContext context, double current) async {
  final ctl = TextEditingController(text: current.toStringAsFixed(0));
  double? confirmed;
  await showDarkDialog(
    context,
    title: '自定义底图范围（米）',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'^\d*(\.\d*)?$')),
          ],
          style: const TextStyle(color: kTextMain, fontSize: 14),
          decoration: dec('20 ~ 5000 米，如 150'),
        ),
        const SizedBox(height: 6),
        const Text('导出矢量底图时按杆路线路外扩该范围（20~5000 米）。',
            style: TextStyle(color: kTextSub, fontSize: 11)),
      ],
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('确定', () {
        final v = double.tryParse(ctl.text.trim());
        if (v == null || v < 20 || v > 5000) {
          toast(context, '请输入 20~5000 之间的范围（米）');
          return;
        }
        confirmed = v;
        Navigator.pop(context);
      }),
    ],
  );
  return confirmed;
}

// ================= 图源管理 =================

/// 图源 / 图层对话框入口。实现已整体迁移到 `desktop/source_panel.dart` 的
/// `showSourcePanel`（定宽 480 的紧凑面板），此处仅做薄委托，保持既有调用方
/// （toolbar / home_page / settings_menu / menu_model）无感。
Future<void> showSourceDialog(BuildContext context, AppState st) async {
  await showSourcePanel(context, st);
}

Future<void> showAddCustomSource(BuildContext context, AppState st) async {
  final nameCtl = TextEditingController();
  final urlCtl = TextEditingController();
  final zoomCtl = TextEditingController(text: '18');
  var datumSel = 0;
  var overlay = false;

  await showDarkDialog(
    context,
    title: '添加自定义图源',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
                controller: nameCtl,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('名称（如：公司内网卫星图）')),
            const SizedBox(height: 8),
            TextField(
                controller: urlCtl,
                style: const TextStyle(color: kTextMain, fontSize: 12),
                decoration: dec(
                    'URL 模板，如 https://host/tile/{z}/{x}/{y}.png')),
            const SizedBox(height: 8),
            TextField(
                controller: zoomCtl,
                keyboardType: TextInputType.number,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('最大缩放级别（如 18）')),
            const SizedBox(height: 8),
            const Text('瓦片坐标系（选错会偏移 300-500 米）',
                style: TextStyle(color: kTextSub, fontSize: 11)),
            Row(
              children: [
                for (final kv in const {0: 'WGS-84', 1: 'GCJ-02', 2: 'BD-09'}.entries)
                  Expanded(
                    child: RadioListTile<int>(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(kv.value,
                          style:
                              const TextStyle(color: kTextMain, fontSize: 12)),
                      value: kv.key,
                      groupValue: datumSel,
                      activeColor: kAccent,
                      onChanged: (v) => setSt(() => datumSel = v!),
                    ),
                  ),
              ],
            ),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('作为透明注记叠加层',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              value: overlay,
              activeColor: kAccent,
              onChanged: (v) => setSt(() => overlay = v ?? false),
            ),
          ],
        ),
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('添加', () {
        if (nameCtl.text.trim().isEmpty || urlCtl.text.trim().isEmpty) {
          toast(context, '名称与 URL 不能为空');
          return;
        }
        st.addCustomSource(
          nameCtl.text.trim(),
          urlCtl.text.trim(),
          datumSel,
          int.tryParse(zoomCtl.text.trim()) ?? 18,
          overlay: overlay,
        );
        Navigator.pop(context);
        toast(context, '已添加并切换');
        st.applySource(st.customSources.last);
      }),
    ],
  );
}

// ================= 离线下载 =================

Future<void> showOfflineDialog(BuildContext context, AppState st,
    MapController controller, CacheTileProvider provider) async {
  final cam = controller.camera;
  var targetZoom = cam.zoom.round() + 1;
  if (targetZoom > st.curSource.maxZoom) targetZoom = st.curSource.maxZoom;

  int estimate(double z) => OfflineDownload.instance
      .estimateTiles(cam.visibleBounds, z.round());

  await showDarkDialog(
    context,
    title: '离线区域下载',
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        final est = estimate(targetZoom.toDouble());
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('下载「当前屏幕范围」的瓦片，之后无网络也能看',
                style: TextStyle(color: kTextSub, fontSize: 12)),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Text('下载至级别 ',
                    style: TextStyle(color: kTextMain, fontSize: 13)),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: targetZoom > 3
                      ? () => setSt(() => targetZoom--)
                      : null,
                  icon: const Icon(Icons.remove_circle_outline,
                      color: kAccent),
                ),
                Text('$targetZoom',
                    style: const TextStyle(
                        color: kTextMain,
                        fontSize: 18,
                        fontWeight: FontWeight.bold)),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: targetZoom < st.curSource.maxZoom
                      ? () => setSt(() => targetZoom++)
                      : null,
                  icon:
                      const Icon(Icons.add_circle_outline, color: kAccent),
                ),
              ],
            ),
            Text(
                est > 6000
                    ? '约 $est 张瓦片（过多，请放大地图或降低级别）'
                    : '约 $est 张瓦片',
                style: TextStyle(
                    color: est > 6000
                        ? const Color(0xFFFF8A80)
                        : kTextSub,
                    fontSize: 12)),
          ],
        );
      },
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('开始下载', () {
        Navigator.pop(context);
        _runOffline(context, st, provider, cam.visibleBounds, targetZoom);
      }),
    ],
  );
}

Future<void> _runOffline(BuildContext context, AppState st,
    CacheTileProvider provider, LatLngBounds bounds, int zoom) async {
  await showDialog(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _OfflineProgressDialog(
      provider: provider,
      bounds: bounds,
      zoom: zoom,
    ),
  );
}

class _OfflineProgressDialog extends StatefulWidget {
  final CacheTileProvider provider;
  final LatLngBounds bounds;
  final int zoom;
  const _OfflineProgressDialog({
    required this.provider,
    required this.bounds,
    required this.zoom,
  });

  @override
  State<_OfflineProgressDialog> createState() => _OfflineProgressDialogState();
}

class _OfflineProgressDialogState extends State<_OfflineProgressDialog> {
  int done = 0;
  int total = 1;
  int fresh = 0;
  bool finished = false;
  String? error;

  @override
  void initState() {
    super.initState();
    OfflineDownload.instance.cancel(); // 复位取消标志
    _start();
  }

  Future<void> _start() async {
    try {
      await OfflineDownload.instance.download(
        provider: widget.provider,
        boundsDisp: widget.bounds,
        targetZoom: widget.zoom,
        onProgress: (d, t, f) {
          if (!mounted) return;
          setState(() {
            done = d;
            total = t;
            fresh = f;
          });
        },
      );
      if (!mounted) return;
      setState(() => finished = true);
      await Future.delayed(const Duration(milliseconds: 400));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        error = '$e';
        finished = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: kPanelBg,
      title: Text(finished ? '离线下载完成' : '正在下载离线瓦片',
          style: const TextStyle(color: kTextMain, fontSize: 15)),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        LinearProgressIndicator(
            value: total == 0 ? 0 : done / total, color: kAccent),
        const SizedBox(height: 10),
        Text(
            error ??
                (finished
                    ? '共 $total 张，新下载 $fresh 张'
                    : '$done / $total（新下载 $fresh 张）'),
            style: const TextStyle(color: kTextSub, fontSize: 12)),
      ]),
      actions: finished
          ? [darkTextBtn('关闭', () => Navigator.pop(context))]
          : [
              darkTextBtn('取消下载', () {
                OfflineDownload.instance.cancel();
              }, color: TokC.danger),
            ],
    );
  }
}

// ================= 采集设置 =================

Future<void> showCollectionSettings(BuildContext context, AppState st) async {
  final prefixCtl = TextEditingController(text: st.numPrefix);
  final segPrefixCtl = TextEditingController(text: st.segPrefix);
  var autoNum = st.autoNumber;

  await showDarkDialog(
    context,
    title: '采集设置',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('杆子编号（默认关；开=打点/自动杆路/布杆都命名 GK-1、GK-2…）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: autoNum,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => autoNum = v ?? false),
          ),
          TextField(
              controller: prefixCtl,
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('编号前缀（默认 GK）')),
          const SizedBox(height: 10),
          TextField(
              controller: segPrefixCtl,
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('段标前缀（如 埋／架，留空则只显示数字）')),
        ],
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        st.setAutoNumber(autoNum, prefixCtl.text);
        st.setSegPrefix(segPrefixCtl.text);
        Navigator.pop(context);
        toast(context, '已保存设置');
      }),
    ],
  );
}

Future<void> showTiandituKeyDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController(text: st.prefs.getString(AppState.prefTdtKey) ?? '');
  var coordSys = st.tdtCoordSys;
  await showDarkDialog(
    context,
    title: '天地图 Key',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
              controller: ctl,
              style: const TextStyle(color: kTextMain, fontSize: 12),
              decoration: dec('天地图开发者 key（留空隐藏天地图源）')),
          const SizedBox(height: 12),
          const Text('天地图地名坐标系',
              style: TextStyle(color: kTextSub, fontSize: 12)),
          // 天地图检索 POI 实测为 GCJ-02 火星坐标（瓦片才是 WGS84），
          // 默认自动纠偏；测绘用户可关掉对照原始返回坐标。
          RadioListTile<String>(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('GCJ-02 火星坐标（自动纠偏为 WGS-84）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: AppState.tdtCoordGcj02,
            groupValue: coordSys,
            activeColor: kAccent,
            onChanged: (v) =>
                setSt(() => coordSys = v ?? AppState.tdtCoordGcj02),
          ),
          RadioListTile<String>(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('WGS-84（不转换，保留原始返回坐标）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: AppState.tdtCoordWgs84,
            groupValue: coordSys,
            activeColor: kAccent,
            onChanged: (v) =>
                setSt(() => coordSys = v ?? AppState.tdtCoordGcj02),
          ),
        ],
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        st.setTiandituKey(ctl.text);
        st.setTdtCoordSys(coordSys);
        Navigator.pop(context);
        toast(context, '已保存，图源列表已更新');
      }),
    ],
  );
}

/// 高德 Key 设置（第二十批新增）。
///
/// 高德**有内置 key（开箱即用）**：未填写时搜索与 DXF 地名兜底自动使用内置 key
/// （`AppState.builtinAmapKey`）。若用户有自己的「Web 服务」类型 key，可在
/// [https://console.amap.com] 申请后填入覆盖内置值；「清空」即恢复使用内置 key。
Future<void> showAmapKeyDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController(text: st.userAmapKey);
  await showDarkDialog(
    context,
    title: '高德 Key',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
            controller: ctl,
            style: const TextStyle(color: kTextMain, fontSize: 12),
            decoration: dec('高德 Web 服务 key（留空=用内置 key）')),
        const SizedBox(height: 8),
        const Text(
          '默认已内置高德 key，开箱即用地名搜索/兜底即优选高德，无需填写。\n'
          '如需用自己的 key：申请 https://console.amap.com → 应用管理 → 创建新应用 '
          '→ 添加 Key → 服务平台选「Web 服务」，填入后覆盖内置值。\n'
          '高德返回为 GCJ-02 火星坐标，本 app 自动纠偏为 WGS-84 后落图。',
          style: TextStyle(color: kTextSub, fontSize: 11),
        ),
      ],
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('清空', () {
        st.setAmapKey('');
        Navigator.pop(context);
        toast(context, '已清空，恢复使用内置高德 Key');
      }, color: kTextSub),
      darkTextBtn('保存', () {
        st.setAmapKey(ctl.text);
        Navigator.pop(context);
        toast(context, ctl.text.trim().isEmpty
            ? '已清空，恢复使用内置高德 Key'
            : '已保存，搜索与底图地名优先使用高德');
      }),
    ],
  );
}

/// Overpass 端点（底图数据源）设置。
///
/// 背景：底图的道路/建筑来自 OSM Overpass，内置镜像**全在境外**，抓取慢且不稳。
/// 用户可用 Cloudflare Worker / 自建服务器架一个反代，把地址填在这里 →
/// 底图抓取会**优先走自建反代**，内置镜像退居兜底。支持换行 / 逗号 / 分号分隔。
///
/// **校验策略（整体拦截）**：保存时若存在不以 `http://` / `https://` 开头的非法项，
/// 弹窗保留并给出中文提示，**不写入任何内容**。理由：面向非程序员，若静默丢弃
/// 手误写成 `ovp.xxx.com`（漏了协议头）的地址，用户会以为"填好了却没生效"，
/// 反而更困惑；整体拦截能逼用户当场改对。
Future<void> showOverpassEndpointsDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController(text: st.overpassEndpoints);
  final custom = OverpassEndpoints.splitCustom(st.overpassEndpoints).toSet();
  final effective = OverpassEndpoints.resolve(st.overpassEndpoints);
  await showDarkDialog(
    context,
    title: 'Overpass 端点（底图数据源）',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctl,
              minLines: 2,
              maxLines: 5,
              keyboardType: TextInputType.url,
              style: const TextStyle(color: kTextMain, fontSize: 12),
              decoration: dec('每行一个（或用逗号/分号分隔），如：\n'
                  'https://ovp.你的域名.com/'),
            ),
            const SizedBox(height: 8),
            const Text(
              '留空则使用内置的公共镜像（均为境外，可能较慢）。\n'
              '如你自建了反代（Cloudflare Worker / 自建服务器），把地址填在这里会优先使用。\n'
              '例：https://ovp.你的域名.com/\n'
              '地址必须以 http:// 或 https:// 开头。',
              style: TextStyle(color: kTextSub, fontSize: 11),
            ),
            const SizedBox(height: 10),
            Text('当前生效端点：${effective.length} 个（自定义在前，绿色=你的反代）',
                style: const TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 4),
            for (var i = 0; i < effective.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  '${i + 1}. ${effective[i]}',
                  style: TextStyle(
                      color: custom.contains(effective[i]) ? kGreen : kTextSub,
                      fontSize: 10.5),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('清空（恢复内置）', () {
        st.setOverpassEndpoints('');
        Navigator.pop(context);
        toast(context, '已清空，恢复使用内置 Overpass 镜像');
      }, color: kTextSub),
      darkTextBtn('保存', () {
        final items = OverpassEndpoints.splitCustom(ctl.text);
        final invalid = items
            .where((e) => !OverpassEndpoints.isValidEndpoint(e))
            .toList();
        if (invalid.isNotEmpty) {
          // 整体拦截：保留弹窗、不写入，提示哪几项非法
          toast(context,
              '地址需以 http:// 或 https:// 开头，请检查：${invalid.join('、')}');
          return;
        }
        st.setOverpassEndpoints(ctl.text);
        Navigator.pop(context);
        toast(
            context,
            items.isEmpty
                ? '已清空，恢复使用内置 Overpass 镜像'
                : '已保存 ${items.length} 个自定义端点，底图抓取将优先使用');
      }),
    ],
  );
}

// ================= 地图标签外观 =================

/// 「打点颜色」：采集中长按符号条弹出的快捷色板。
///
/// 与「设置 → 地图标签颜色」写的是**同一个** `AppState.labelColor`，
/// 只是入口更顺手：正在打点时不用退出采集流程去翻设置。
///
/// 用户口径："打点的时候标签颜色可选，只有黑色，看着太单调"。
Future<void> showDotColorDialog(BuildContext context, AppState st) {
  const presets = <String, int>{
    '跟随符号类型': 0,
    '纯黑': 0xFF000000,
    '大红': 0xFFD32F2F,
    '橙色': 0xFFEF6C00,
    '金黄': 0xFFF9A825,
    '草绿': 0xFF2E7D32,
    '青色': 0xFF00838F,
    '宝蓝': 0xFF1565C0,
    '紫色': 0xFF6A1B9A,
    '玫红': 0xFFAD1457,
    '纯白': 0xFFFFFFFF,
  };
  return showDarkDialog(
    context,
    title: '打点颜色',
    content: SizedBox(
      width: 340,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '选完立刻生效：地图上已打的点、之后打的点都变成这个颜色。',
            style: TextStyle(color: kTextSub, fontSize: 12, height: 1.5),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final e in presets.entries)
                InkWell(
                  onTap: () {
                    st.setLabelColor(e.value);
                    Navigator.pop(context);
                    toast(context, e.value == 0
                        ? '已恢复「跟随符号类型」'
                        : '打点颜色已改为「${e.key}」');
                  },
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    width: 104,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                    decoration: BoxDecoration(
                      color: TokC.field,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: st.labelColor == e.value
                            ? kAccent
                            : TokC.divider,
                        width: st.labelColor == e.value ? 1.6 : 0.6,
                      ),
                    ),
                    child: Row(children: [
                      Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          color: e.value == 0
                              ? const Color(0xFFB0BEC5)
                              : Color(e.value),
                          shape: BoxShape.circle,
                          border: Border.all(
                              color: const Color(0x33000000), width: 0.8),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(e.key,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: kTextMain, fontSize: 11.5)),
                      ),
                    ]),
                  ),
                ),
            ],
          ),
        ],
      ),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

/// 「地图标签颜色」：选一个颜色，地图上所有符号本体立刻跟着变。
///
/// 用户口径："标签的颜色实现可选，现在只有黑色，我希望有好几种颜色可选"。
/// 只影响**地图渲染** —— 出图（DXF）的颜色在导出对话框中单独设置。
///
/// 「跟随类型」= 清除自定义色，恢复每个符号类型自带的颜色
/// （杆紫、井青、箱绿……），在需要一眼分辨类型时更好用。
Future<void> showLabelColorDialog(BuildContext context, AppState st) {
  // 常用色板：浅色/深色底图都要看得清，所以饱和度都压得较高。
  const presets = <String, int>{
    '跟随类型（默认）': 0,
    '深灰·线稿': 0xFF37474F,
    '纯黑': 0xFF000000,
    '大红': 0xFFD32F2F,
    '橙色': 0xFFEF6C00,
    '金黄': 0xFFF9A825,
    '草绿': 0xFF2E7D32,
    '青色': 0xFF00838F,
    '宝蓝': 0xFF1565C0,
    '紫色': 0xFF6A1B9A,
    '玫红': 0xFFAD1457,
    '纯白': 0xFFFFFFFF,
  };

  return showDarkDialog(
    context,
    title: '地图标签颜色',
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '只改地图上的符号颜色；导出的 DXF 走自己的图层色规范，不受影响。',
            style: TextStyle(color: kTextSub, fontSize: 12, height: 1.5),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final e in presets.entries)
                InkWell(
                  onTap: () {
                    st.setLabelColor(e.value);
                    Navigator.pop(context);
                    toast(context, e.value == 0
                        ? '已恢复「跟随符号类型」的颜色'
                        : '标签颜色已改为「${e.key}」');
                  },
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    width: 118,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 9),
                    decoration: BoxDecoration(
                      color: TokC.field,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: st.labelColor == e.value
                            ? kAccent
                            : TokC.divider,
                        width: st.labelColor == e.value ? 1.6 : 0.6,
                      ),
                    ),
                    child: Row(children: [
                      Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          // 0 = 类型默认：用灰白渐变示意"不固定"
                          color: e.value == 0
                              ? const Color(0xFFB0BEC5)
                              : Color(e.value),
                          shape: BoxShape.circle,
                          border: Border.all(
                              color: const Color(0x33000000), width: 0.8),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(e.key,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: kTextMain, fontSize: 12)),
                      ),
                    ]),
                  ),
                ),
            ],
          ),
        ],
      ),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

// ================= 说明类 =================

Future<void> showDatumHelp(BuildContext context, AppState st) => showDarkDialog(
      context,
      title: '坐标系说明',
      content: Text(
        '本图当前按 ${GeoConvert.datumName(st.datum)} 显示。\n\n'
        '· GPS 原始坐标为 WGS-84；国内卫星/街道图通常带 GCJ-02 偏移。\n'
        '· 所有采集数据一律以 WGS-84 保存，显示时自动纠偏，导出不受影响。\n'
        '· 切换图源时坐标系随图源自动设置；自定义源请在添加时选择。',
        style: const TextStyle(color: kTextMain, fontSize: 13),
      ),
      actions: [darkTextBtn('知道了', () => Navigator.pop(context))],
    );

Future<void> showAbout(BuildContext context) => showDarkDialog(
      context,
      title: '滑洲云图 3.0',
      content: const Text(
        '面向通信工程勘察设计与竣工测量的地图工具。\n\n'
        '· 设计/竣工双模式 · 符号库对齐联通线路图例\n'
        '· 定位航向箭头跟随手机方向 · 重名工程自动续号不覆盖\n'
        '· 收藏树 · 测距测面 · 轨迹记录 · 离线下载\n'
        '· DXF / KML / CSV / 配线图导出 · 拓扑芯线校验',
        style: TextStyle(color: kTextMain, fontSize: 13),
      ),
      actions: [darkTextBtn('关闭', () => Navigator.pop(context))],
    );

Future<void> showTopoGuide(BuildContext context) => showDarkDialog(
      context,
      title: '拓扑连线怎么用',
      content: SingleChildScrollView(
        child: Text(
          '1. 画杆路：正常放置水泥杆/人孔等，自动连线。\n\n'
          '2. 放箱体：光交、分光器箱、分纤盒、ONU箱、机房、基站、引上是独立点，'
          '不会打断杆路线，画完杆路后单独放置即可。\n\n'
          '3. 保存项目后：收藏夹项目右侧点「⚡拓扑」。\n\n'
          '4. 连线：点起点箱体（如光交）→ 点终点箱体（如分光箱）→ 选光缆规格'
          '（6芯/12芯/24芯/48芯…）→ 保存；重复直到全部连完。可「撤销连线」。\n\n'
          '5. 出图：导出里选 DXF（路由图+配线图同图框）/ 配线拓扑图 PNG / 芯线占用表。\n\n'
          '6. 分支杆路：采集中长按任一已存点 →「从此点续画新杆路」。\n\n'
          '编号规则：有名称用你的名称；没名称按类型自动编号（光交-1、分纤盒-2…）。',
          style: const TextStyle(color: kTextMain, fontSize: 12.5, height: 1.4),
        ),
      ),
      actions: [darkTextBtn('知道了', () => Navigator.pop(context))],
    );

/// 拓扑连线后选择光缆规格。
Future<void> showCableDialog(
    BuildContext context, AppState st, MapLabel target) async {
  final ctl = TextEditingController(text: target.cableSpec);
  await showDarkDialog(
    context,
    title: '选择连接光缆',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final c in const ['6芯', '12芯', '24芯', '48芯', '96芯', '144芯'])
              ActionChip(
                label: Text(c, style: const TextStyle(color: kTextMain, fontSize: 12)),
                backgroundColor: TokC.field,
                side: BorderSide.none,
                onPressed: () => ctl.text = c,
              ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
            controller: ctl,
            style: const TextStyle(color: kTextMain, fontSize: 14),
            decoration: dec('光缆规格（如：架空48芯GYTS-01）')),
      ],
    ),
    actions: [
      darkTextBtn('跳过', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        target.cableSpec = ctl.text.trim();
        target.cableCores = Topology.parseCores(target.cableSpec);
        st.store.saveCollectionLabels(st.topoCid, st.topoColl);
        Navigator.pop(context);
      }),
    ],
  );
}

/// 续画杆路确认。
Future<void> showContinueRouteDialog(
    BuildContext context, AppState st, MapLabel near) async {
  final nm = near.name.trim().isNotEmpty ? near.name.trim() : near.type.name;
  await showDarkDialog(
    context,
    title: '从 [$nm] 续画杆路？',
    content: const Text(
      '会以此点为起点新建一条杆路线组，之后点地图就是画第二条杆路（分支/另一侧），两点自动连到该起点。',
      style: TextStyle(color: kTextMain, fontSize: 13),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('开始续画', () {
        st.startRouteFrom(near);
        Navigator.pop(context);
        toast(context, '已从此点开始新杆路，继续点地图绘制');
      }),
    ],
  );
}

/// 浏览模式长按上下文卡。
Future<void> showContextCard(BuildContext context, AppState st,
    double dispLat, double dispLon) async {
  final w = st.toWgs(dispLat, dispLon);
  await showDarkDialog(
    context,
    title: '位置操作',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'WGS-84：${w[0].toStringAsFixed(6)}, ${w[1].toStringAsFixed(6)}\n'
          '${GeoConvert.datumName(st.datum)}：${dispLat.toStringAsFixed(6)}, ${dispLon.toStringAsFixed(6)}',
          style: const TextStyle(color: kTextMain, fontSize: 13),
        ),
        const SizedBox(height: 6),
        // 现场高程（Open-Meteo 免 key，按坐标缓存；设计/竣工估塔高、抄平都用得上）
        FutureBuilder<double?>(
          future: fetchElevation(w[0], w[1]),
          builder: (c, snap) {
            String txt;
            if (snap.connectionState != ConnectionState.done) {
              txt = '高程：查询中…';
            } else if (snap.hasData) {
              txt = '高程：约 ${snap.data!.toStringAsFixed(0)} 米';
            } else {
              txt = '高程：查询失败（网络原因）';
            }
            return Text(txt,
                style: const TextStyle(
                    color: Color(0xFF9CCC65), fontSize: 12.5));
          },
        ),
      ],
    ),
    actions: [
      darkTextBtn('复制坐标', () {
        Navigator.pop(context);
        // 剪贴板
        _copyToClipboard('${w[0].toStringAsFixed(6)},${w[1].toStringAsFixed(6)}');
        toast(context, '已复制 WGS-84 坐标');
      }),
      darkTextBtn('在此放「${st.curType.name}」', () {
        Navigator.pop(context);
        st.setMode(AppMode.edit);
        st.addLabelAtWgs(w[0], w[1]);
      }),
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

// ---- 高程查询（Open-Meteo Elevation API，免 key；结果按坐标缓存） ----

final Map<String, double> _elevCache = {};

Future<double?> fetchElevation(double lat, double lon) async {
  final key = '${lat.toStringAsFixed(5)},${lon.toStringAsFixed(5)}';
  if (_elevCache.containsKey(key)) return _elevCache[key];
  try {
    final r = await http
        .get(Uri.parse(
            'https://api.open-meteo.com/v1/elevation?latitude=$lat&longitude=$lon'))
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return null;
    final arr = jsonDecode(r.body)['elevation'];
    if (arr is List && arr.isNotEmpty) {
      final v = (arr.first as num).toDouble();
      _elevCache[key] = v;
      return v;
    }
  } catch (_) {}
  return null;
}

void _copyToClipboard(String text) {
  Clipboard.setData(ClipboardData(text: text));
}

/// KML 导入（奥维式双向闭环）：粘贴 KML 全文或从剪贴板读取，
/// 解析预览确认后导入当前草稿；误导入可用「撤销」一键回退。
Future<void> showKmlImportDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController();
  await showDarkDialog(
    context,
    title: '导入 KML 到当前项目',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
            '支持 .kml 文本（Point 单点 / LineString 连线）；KMZ 为 zip 包，请先解压出 .kml 再导。坐标按 WGS-84 处理。',
            style: TextStyle(color: kTextSub, fontSize: 11)),
        const SizedBox(height: 8),
        TextField(
          controller: ctl,
          maxLines: 6,
          style: const TextStyle(
              color: kTextMain, fontSize: 11, fontFamily: 'monospace'),
          decoration: dec('粘贴 KML 全文，或点下方「读取剪贴板」'),
        ),
      ],
    ),
    actions: [
      darkTextBtn('读取剪贴板', () async {
        final data = await Clipboard.getData('text/plain');
        final t = data?.text ?? '';
        if (t.trim().isEmpty) {
          if (context.mounted) toast(context, '剪贴板为空');
          return;
        }
        ctl.text = t;
        if (context.mounted) toast(context, '已读入剪贴板内容，点「解析并导入」');
      }),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('解析并导入', () {
        if (ctl.text.trim().isEmpty) {
          toast(context, '请先粘贴 KML 文本');
          return;
        }
        final summary = st.importKmlText(ctl.text);
        Navigator.pop(context);
        toast(context,
            summary == null ? '解析失败：未找到有效的 KML 要素' : '已导入 $summary（可点「撤销」回退）');
      }),
    ],
  );
}

/// 导入本地开源矢量底图（GeoJSON）：**从文件选择**（系统选择器 SAF）或**粘贴/剪贴板**，
/// 解析后交给 DXF 导出离线复用。
///
/// **两种入口并存**：
/// - 「从文件选择…」用系统文件选择器（`file_picker`）直接选本地 `.geojson/.json`，
///   适合大文件（如整市十余 MB 底图）——粘贴方式对这类文件不现实；
///   SAF 走系统选择器**不需要任何存储权限**（Android 11+ 分区存储友好）。
/// - 「粘贴/剪贴板」沿用既有零依赖交互（同 [showKmlImportDialog]），小样本/快速调试更方便。
///
/// 两条入口最终都走**同一条落盘路径**（[GeoJsonImporter.parse] → [LocalBasemapStore.save]），
/// 口径完全一致。
///
/// 返回解析成功的 [BasemapData]（取消/失败返回 null）。
Future<BasemapData?> _showImportGeoJsonDialog(BuildContext context) async {
  final ctl = TextEditingController();
  BasemapData? result;

  // 现状：当前是否已导入 + 元信息（要素数/来源/导入时间），让用户决定是否覆盖。
  final curStore = await LocalBasemapStore.open();
  final curMeta = curStore.meta();
  final hasCur = curStore.exists() && curMeta.isNotEmpty;
  if (!context.mounted) return null;

  await showDarkDialog(
    context,
    title: '导入本地开源矢量底图（GeoJSON）',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
            '两种方式任选：点「从文件选择…」用系统选择器选本地 .geojson/.json；'
            '或把 GeoJSON 全文粘贴到下方。Polygon=建筑、LineString=道路、Point=地名，'
            '坐标按 WGS-84（[经度, 纬度]）。导入后写入项目目录，无网也能出带底图的图。',
            style: TextStyle(color: kTextSub, fontSize: 11)),
        if (hasCur) ...[
          const SizedBox(height: 6),
          Text(
              '当前已导入：道路 ${curMeta['roads'] ?? 0} · 建筑 ${curMeta['buildings'] ?? 0} · '
              '地名 ${curMeta['places'] ?? 0}'
              '${(curMeta['sourceName'] as String?)?.isNotEmpty == true ? '（${curMeta['sourceName']}）' : ''}'
              '${_fmtMetaTime(curMeta['savedAt'])}',
              style: const TextStyle(color: kGreen, fontSize: 11)),
        ],
        const SizedBox(height: 8),
        TextField(
          controller: ctl,
          maxLines: 8,
          style: const TextStyle(
              color: kTextMain, fontSize: 11, fontFamily: 'monospace'),
          decoration: dec('粘贴 GeoJSON 全文，或点下方「读取剪贴板」；也可点「从文件选择…」'),
        ),
      ],
    ),
    actions: [
      darkTextBtn('从文件选择…', () async {
        // —— 系统文件选择器（SAF）：过滤 .geojson/.json，且不申请任何存储权限 ——
        FilePickerResult? picked;
        try {
          picked = await FilePicker.platform.pickFiles(
            type: FileType.custom,
            allowedExtensions: const ['geojson', 'json'],
            // 大文件只取路径，避免 withData 把整份数据在内存里多拷贝一层。
            withData: false,
          );
        } catch (e) {
          if (context.mounted) toast(context, '打开文件选择器失败：$e');
          return;
        }
        // 用户取消：picked == null → 静默返回，**不报错**。
        if (picked == null || picked.files.isEmpty) return;
        final f = picked.files.first;
        try {
          final BasemapData bm;
          final path = f.path;
          if (path != null && path.isNotEmpty) {
            bm = await BasemapFileImporter.importFromPath(path,
                sourceName: f.name);
          } else if (f.bytes != null) {
            // 少数平台只给 content://（无本地路径）：回退读字节解码。
            bm = await BasemapFileImporter.importFromBytes(f.bytes!,
                sourceName: f.name);
          } else {
            if (context.mounted) toast(context, '读取失败：无法获取所选文件的内容');
            return;
          }
          result = bm;
          if (context.mounted) Navigator.pop(context);
          if (context.mounted) {
            toast(context,
                '已导入：道路 ${bm.roads.length} · 建筑 ${bm.buildings.length} · 地名 ${bm.places.length}（项目级离线复用）');
          }
        } on FormatException catch (e) {
          if (context.mounted) toast(context, '所选文件不是有效的 GeoJSON：${e.message}');
        } on BasemapImportException catch (e) {
          if (context.mounted) toast(context, e.message);
        } catch (e) {
          if (context.mounted) toast(context, '导入失败：$e');
        }
      }, color: kGreen),
      darkTextBtn('读取剪贴板', () async {
        final data = await Clipboard.getData('text/plain');
        final t = data?.text ?? '';
        if (t.trim().isEmpty) {
          if (context.mounted) toast(context, '剪贴板为空');
          return;
        }
        ctl.text = t;
        if (context.mounted) toast(context, '已读入剪贴板内容，点「解析并导入」');
      }),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('解析并导入', () async {
        final raw = ctl.text.trim();
        if (raw.isEmpty) {
          toast(context, '请先粘贴 GeoJSON 文本');
          return;
        }
        final BasemapData bm;
        try {
          bm = GeoJsonImporter.parse(raw);
        } catch (e) {
          toast(context, '解析失败：$e');
          return;
        }
        try {
          await BasemapFileImporter.importFromText(raw,
              sourceName: 'imported.geojson');
        } catch (e) {
          if (context.mounted) toast(context, '保存失败：$e');
          return;
        }
        result = bm;
        if (context.mounted) Navigator.pop(context);
        if (context.mounted) {
          toast(context,
              '已导入：道路 ${bm.roads.length} · 建筑 ${bm.buildings.length} · 地名 ${bm.places.length}（项目级离线复用）');
        }
      }),
    ],
  );
  return result;
}

/// 把本地底图元信息里的 `savedAt`（毫秒时间戳）格式化为「（YYYY-MM-DD HH:MM 导入）」；
/// 缺失/非法时返回空串（不显示）。
String _fmtMetaTime(dynamic savedAt) {
  if (savedAt is! int || savedAt <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(savedAt);
  String p(int v) => v.toString().padLeft(2, '0');
  return '（${d.year}-${p(d.month)}-${p(d.day)} ${p(d.hour)}:${p(d.minute)} 导入）';
}
