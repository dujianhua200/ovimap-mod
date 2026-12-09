import 'package:flutter/material.dart';

import '../services/store.dart';
import '../state/app_state.dart';
import 'dialogs.dart';
import 'pole_place_settings.dart';

/// 轨迹转杆路对话框（v3.56，v3.57.1 加随意布杆）：沿轨迹折线落杆，
/// 生成一个新的杆路工程（原轨迹保留）。档距可等距或在范围内随机，
/// 标签类型自选；落杆后可在地图上逐杆微调。
Future<void> showTrackConvertDialog(
    BuildContext context, AppState st, CollectionMeta m) async {
  final opts = PolePlaceOptions();
  var confirmed = false;
  await showDarkDialog(
    context,
    title: '轨迹转杆路（布杆）',
    width: 420,
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '沿「${m.name}」轨迹自动落杆，生成新的杆路工程（原轨迹保留）。\n'
              '轨迹会先抽稀去抖动；随意布杆每段档距在范围内随机取；落杆后逐杆位置可再手工调整。',
              style: const TextStyle(color: kTextSub, fontSize: 13, height: 1.5),
            ),
            const SizedBox(height: 14),
            PolePlaceSettings(opts: opts, setSt: setSt),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消', style: TextStyle(color: kTextSub)),
      ),
      FilledButton(
        onPressed: () {
          final err = opts.validate();
          if (err != null) {
            toast(context, err);
            return;
          }
          confirmed = true;
          Navigator.pop(context);
        },
        child: const Text('开始转换'),
      ),
    ],
  );
  if (!confirmed || !context.mounted) return;
  final cid = await st.convertTrackToRoute(m.id,
      spacingM: opts.spacing,
      typeId: opts.typeId,
      randomMinM: opts.randomMin,
      randomMaxM: opts.randomMax,
      decimals: opts.decimals);
  if (!context.mounted) return;
  toast(context, cid == null ? '轨迹点太少，转换失败' : '已生成杆路工程，可在收藏夹打开调整');
}
