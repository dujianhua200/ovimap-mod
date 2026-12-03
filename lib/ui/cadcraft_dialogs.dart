// CadCraft 联动对话框（ovimap-mod）：桥接发送。
//
// 与主线 ovimap `lib/ui/cadcraft_dialogs.dart` 的
// `showCadcraftBridgeSendDialog` 同口径；本仓库只做发送方向
// （导入/实时同步在主线，未移植）。
import 'dart:convert';

import 'package:flutter/material.dart';

import '../export/geojson.dart';
import '../models/map_label.dart';
import '../sync/cadcraft_bridge.dart';
import '../state/app_state.dart';
import 'dialogs.dart';

/// “发送到 CadCraft”经同步桥接 `PUT /project/:id/cadcraft`（§7.3，复用
/// [CadcraftBridge] + `putCadcraft`，GeoJSON 文本进 JSON 信封）。
///
/// - 前置：当前工程须已保存到收藏（须有工程 id）；同步须已配对；
/// - 成功 → 显示服务端 rev；409 → 弹出“滑洲云图优先覆盖 / 取消”二选一，
///   覆盖时按最新 rev 再 PUT 一次（至多一次重试），取消则保留服务端版本；
/// - 失败中文提示（401 令牌无效 / 网络异常等）。
/// - 本入口只发 GeoJSON（标签+轨迹，完整 ID 与属性）；
///   CadCraft 侧用 `ovimap.pull` 拉取导入。DXF 文件对走导出里的文件分享。
/// [labels]/[cid]/[name] 是**本次导出上下文**的工程（导出中心=当前草稿、
/// 收藏列表=所选工程），不读 `st.labels`，避免发错工程。
Future<void> showCadcraftBridgeSendDialog(
  BuildContext context,
  AppState st, {
  required List<MapLabel> labels,
  required String cid,
  required String name,
}) async {
  if (labels.isEmpty) {
    toast(context, '没有可发送的数据');
    return;
  }
  final sc = st.syncController;
  if (sc == null || !sc.configured) {
    toast(context, '同步未配置：请先在同步设置中配对服务器，再发送到 CadCraft');
    return;
  }
  final api = sc.syncApi;
  if (api == null) {
    toast(context, '同步未配置：请先在同步设置中配对服务器，再发送到 CadCraft');
    return;
  }
  if (cid.isEmpty) {
    toast(context, '请先把当前工程保存到收藏（保存后才有工程 id），再发送到 CadCraft');
    return;
  }
  final geojson = jsonEncode(GeojsonExporter.buildDocument(
    name: name.isEmpty ? '当前草稿' : name,
    labels: labels,
    sourceCollectionId: cid,
  ));

  var sending = false;

  Future<void> doSend({required bool force}) async {
    if (sending) return;
    sending = true;
    final r = await CadcraftBridge.send(
        api: api, cid: cid, geojson: geojson, force: force);
    if (!context.mounted) return;
    if (r is CadcraftBridgeOk) {
      sending = false;
      toast(context, '已发送到 CadCraft，服务端 rev=${r.rev}');
      return;
    }
    if (r is CadcraftBridgeConflict) {
      sending = false;
      // 409 二选一：关状态框 → 开冲突确认框（showDarkDialog 无返回值）。
      Navigator.pop(context);
      await showDarkDialog(
        context,
        title: '版本冲突',
        content: Text(
          '服务端已有更新（rev=${r.serverRev}，设备 ${r.serverDeviceName.isEmpty ? '未知' : r.serverDeviceName}）'
          '。选「滑洲云图优先覆盖」用当前工程覆盖服务端；选「取消」保留服务端版本。',
          style: const TextStyle(color: kTextSub, fontSize: 12),
        ),
        actions: [
          darkTextBtn('取消', () {
            Navigator.pop(context);
            toast(context, '已取消，服务端版本保留');
          }, color: kTextSub),
          darkTextBtn('滑洲云图优先覆盖', () async {
            Navigator.pop(context);
            final r2 = await CadcraftBridge.send(
                api: api, cid: cid, geojson: geojson, force: true);
            if (!context.mounted) return;
            if (r2 is CadcraftBridgeOk) {
              toast(context, '已覆盖发送到 CadCraft，服务端 rev=${r2.rev}');
            } else if (r2 is CadcraftBridgeConflict) {
              toast(context,
                  '覆盖失败：服务端又有更新（rev=${r2.serverRev}），请稍后重试');
            } else if (r2 is CadcraftBridgeError) {
              toast(context, r2.message);
            }
          }, color: kGreen),
        ],
      );
      return;
    }
    if (r is CadcraftBridgeError) {
      sending = false;
      toast(context, r.message);
    }
  }

  await showDarkDialog(
    context,
    title: '发送到 CadCraft（同步桥接）',
    content: Text(
      '待发送：${labels.length} 个点，将经同步桥接 PUT 到服务端'
      '（CadCraft 侧 `ovimap.pull` 拉取）。点「发送」开始。',
      style: const TextStyle(color: kTextSub, fontSize: 12),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('发送', () async {
        // 状态行由 toast 汇报结果；发送中防重复点。
        await doSend(force: false);
      }, color: kGreen),
    ],
  );
}
