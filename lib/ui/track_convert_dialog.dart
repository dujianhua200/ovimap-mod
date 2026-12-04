import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/store.dart';
import '../state/app_state.dart';
import 'dialogs.dart';

/// 轨迹转杆路对话框（v3.56）：输入平均档距 → 按轨迹折线等距落杆，
/// 生成一个新的杆路工程（原轨迹保留）。落杆后可在地图上逐杆微调。
Future<void> showTrackConvertDialog(
    BuildContext context, AppState st, CollectionMeta m) async {
  final ctl = TextEditingController(text: '50');
  double? spacing;
  await showDarkDialog(
    context,
    title: '轨迹转杆路',
    width: 420,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '沿「${m.name}」轨迹按平均档距自动落杆，生成新的杆路工程（原轨迹保留）。\n'
          '轨迹会先抽稀去抖动；落杆后逐杆位置可再手工调整。',
          style: const TextStyle(color: kTextSub, fontSize: 13, height: 1.5),
        ),
        const SizedBox(height: 14),
        TextField(
          controller: ctl,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
          ],
          style: const TextStyle(color: kTextMain),
          decoration: const InputDecoration(
            labelText: '平均档距（米）',
            labelStyle: TextStyle(color: kTextSub),
            hintText: '如 50',
            hintStyle: TextStyle(color: kTextHint),
          ),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消', style: TextStyle(color: kTextSub)),
      ),
      FilledButton(
        onPressed: () {
          final v = double.tryParse(ctl.text.trim());
          if (v == null || v <= 0) return;
          spacing = v;
          Navigator.pop(context);
        },
        child: const Text('开始转换'),
      ),
    ],
  );
  if (spacing == null || !context.mounted) return;
  final cid = await st.convertTrackToRoute(m.id, spacingM: spacing!);
  if (!context.mounted) return;
  toast(context, cid == null ? '轨迹点太少，转换失败' : '已生成杆路工程，可在收藏夹打开调整');
}
