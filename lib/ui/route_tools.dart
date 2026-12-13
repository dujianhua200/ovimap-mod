import 'package:flutter/material.dart';

import '../geo/geo_util.dart';
import '../models/label_type.dart';
import '../models/map_label.dart';
import '../models/project_template.dart';
import '../state/app_state.dart';
import 'design_tokens.dart';
import 'dialogs.dart';
import 'pole_place_settings.dart';

/// 常用档距自动布杆对话框：起止点默认取草稿末链首尾（可手输经纬度），
/// 档距默认 50m，前缀默认当前编号前缀，杆型默认取当前符号/模板。
/// 布杆结果可一次撤销，落点可再拖动微调。
Future<void> showAutoPoleDialog(BuildContext context, AppState st) async {
  final chains = buildLabelChains(st.labels);
  var defStart = '';
  var defEnd = '';
  if (chains.isNotEmpty) {
    final c = chains.last;
    defStart =
        '${c.first.lat.toStringAsFixed(6)},${c.first.lon.toStringAsFixed(6)}';
    defEnd = '${c.last.lat.toStringAsFixed(6)},${c.last.lon.toStringAsFixed(6)}';
  }
  final startCtl = TextEditingController(text: defStart);
  final endCtl = TextEditingController(text: defEnd);
  final prefixCtl = TextEditingController(text: st.numPrefix);
  final opts = PolePlaceOptions(typeId: st.curType.id);
  // 路径来源：有手画链时默认沿折线分割（画一条 500 米轨迹→自动分杆），
  // 也可以切回两点直线。
  final hasChain = chains.isNotEmpty && chains.last.length >= 2;
  var alongChain = hasChain;
  var numbering = st.autoNumber;

  await showDarkDialog(
    context,
    title: '布杆（随意 / 等距）',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                '随意布杆每段档距在范围内随机取。先在地图上画一条线（打点连线），再选「沿我画的线」自动分割成杆路；结果可「撤销」，落点可再拖动微调。',
                style: TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 8),
            const Text('路径', style: TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 4),
            Wrap(spacing: 6, runSpacing: 6, children: [
              ChoiceChip(
                label: Text(
                    hasChain
                        ? '沿我画的线（${chains.last.length}个点）'
                        : '沿我画的线（先画一条线）',
                    style: TextStyle(
                        fontSize: 12,
                        color: alongChain ? Colors.black : kTextMain)),
                selected: alongChain,
                selectedColor: kAccent,
                backgroundColor: TokC.field,
                side: BorderSide.none,
                onSelected: hasChain
                    ? (_) => setSt(() => alongChain = true)
                    : null,
              ),
              ChoiceChip(
                label: Text('两点直线',
                    style: TextStyle(
                        fontSize: 12,
                        color: !alongChain ? Colors.black : kTextMain)),
                selected: !alongChain,
                selectedColor: kAccent,
                backgroundColor: TokC.field,
                side: BorderSide.none,
                onSelected: (_) => setSt(() => alongChain = false),
              ),
            ]),
            if (!alongChain) ...[
              const SizedBox(height: 8),
              TextField(
                  controller: startCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('起点 纬度,经度（如 32.10,114.08）')),
              const SizedBox(height: 8),
              TextField(
                  controller: endCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 13),
                  decoration: dec('终点 纬度,经度')),
            ],
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('杆子编号（默认关，关=不加 GK 编号）',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              value: numbering,
              activeThumbColor: kAccent,
              onChanged: (v) => setSt(() => numbering = v),
            ),
            if (numbering)
              TextField(
                  controller: prefixCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('编号前缀（默认 GK）')),
            const SizedBox(height: 10),
            PolePlaceSettings(opts: opts, setSt: setSt),
          ],
        ),
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('布杆', () {
        final err = opts.validate();
        if (err != null) {
          toast(context, err);
          return;
        }
        final pfx = prefixCtl.text.trim();
        st.setAutoNumber(numbering, pfx);
        if (alongChain) {
          Navigator.pop(context);
          final cnt = st.placePolesAlongDraftChain(
            spacingM: opts.spacing,
            typeId: opts.typeId,
            prefix: pfx.isEmpty ? st.numPrefix : pfx,
            randomMinM: opts.randomMin,
            randomMaxM: opts.randomMax,
            decimals: opts.decimals,
          );
          toast(context,
              cnt == 0 ? '没有可分割的线，先在地图上画一条线' : '已沿线布 $cnt 基杆（可点「撤销」回退）');
          return;
        }
        final s = GeoUtil.parseCoordInput(startCtl.text);
        final e = GeoUtil.parseCoordInput(endCtl.text);
        if (s == null || e == null) {
          toast(context, '起止坐标格式不对（纬度,经度）');
          return;
        }
        Navigator.pop(context);
        final cnt = st.autoPlacePoles(
          sLat: s[0],
          sLon: s[1],
          eLat: e[0],
          eLon: e[1],
          spacingM: opts.spacing,
          typeId: opts.typeId,
          prefix: pfx.isEmpty ? st.numPrefix : pfx,
          randomMinM: opts.randomMin,
          randomMaxM: opts.randomMax,
          decimals: opts.decimals,
        );
        toast(context, '已布 $cnt 基杆（可点「撤销」回退）');
      }),
    ],
  );
}

/// 自动杆路设置对话框（v3.57.3）：设间距范围/小数位/标签类型后进入
/// 随意画模式——点起点，再逐次点方向终点，段间自动补杆，
/// 转角 >30° 的杆自动加拉线；点「完成」结束。
Future<void> showAutoRouteDialog(BuildContext context, AppState st) async {
  // 自动杆路标签只给两个（用户定）：gl00311111111 与原有人井 gx005_y。
  final opts = PolePlaceOptions(typeId: 'gl00311111111')..random = true;
  // 编号前缀可选，默认 GK（GK-1、GK-2…），也可改自定义。
  final prefixCtl = TextEditingController(text: st.numPrefix);
  var numbering = st.autoNumber;
  await showDarkDialog(
    context,
    title: '自动杆路',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                '随意画：点起点，再逐次点方向终点，每段之间按下面范围随机间距自动补杆；转角大的杆自动加拉线。画完点「完成」。',
                style: TextStyle(color: kTextSub, fontSize: 11, height: 1.5)),
            const SizedBox(height: 8),
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('杆子编号（默认关，关=不加 GK 编号）',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              value: numbering,
              activeThumbColor: kAccent,
              onChanged: (v) => setSt(() => numbering = v),
            ),
            if (numbering) ...[
            const Text('编号前缀', style: TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 4),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final p in const ['GK', 'GL', '杆'])
                ChoiceChip(
                  label: Text('$p-1、$p-2…',
                      style: TextStyle(
                          fontSize: 12,
                          color: prefixCtl.text == p
                              ? Colors.black
                              : kTextMain)),
                  selected: prefixCtl.text == p,
                  selectedColor: kAccent,
                  backgroundColor: TokC.field,
                  side: BorderSide.none,
                  onSelected: (_) => setSt(() => prefixCtl.text = p),
                ),
            ]),
            const SizedBox(height: 6),
            TextField(
                controller: prefixCtl,
                onChanged: (_) => setSt(() {}),
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('编号前缀（可自定义）')),
            ],
            const SizedBox(height: 10),
            PolePlaceSettings(
              opts: opts,
              setSt: setSt,
              hideMode: true,
              typeChoices: const [
                ('gl00311111111', 'gl00311111111'),
                ('gx005_y', '原有人井'),
              ],
            ),
          ],
        ),
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('开始画', () {
        // 自动杆路固定随机间距（范围即自动间距），忽略等距选项
        opts.random = true;
        final err = opts.validate();
        if (err != null) {
          toast(context, err);
          return;
        }
        st.setAutoNumber(numbering, prefixCtl.text.trim());
        Navigator.pop(context);
        st.startAutoRoute(
          minM: opts.randomMin!,
          maxM: opts.randomMax!,
          decimals: opts.decimals,
          typeId: opts.typeId,
          prefix: prefixCtl.text.trim(),
        );
        toast(context, '自动杆路：先点起点，再逐次点方向终点');
      }),
    ],
  );
}

/// 工程模板对话框：预置"架空光缆 / 管道光缆 / 箱体配线"，点选即套用。
/// 模板只设置"默认值"（新增点沿用），不回溯已有点。
Future<void> showTemplateDialog(BuildContext context, AppState st) async {
  await showDarkDialog(
    context,
    title: '工程模板',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('套用后，此后新增点沿用模板的默认符号 / 敷设方式 / 型号 / 盘留（不回溯已有点）。',
              style: TextStyle(color: kTextSub, fontSize: 11)),
          const SizedBox(height: 8),
          for (final t in ProjectTemplate.presets)
            ListTile(
              dense: true,
              leading: Icon(
                st.templateId == t.id
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                color: st.templateId == t.id ? kGreen : kTextSub,
                size: 20,
              ),
              title: Text(t.name,
                  style: const TextStyle(color: kTextMain, fontSize: 13.5)),
              subtitle: Text(
                '符号 ${LabelType.fromId(t.defTypeId).name} · '
                '敷设 ${_kindName(t.defSegKind)}'
                '${t.defSegCable.isNotEmpty ? ' · ${t.defSegCable}' : ''}'
                '${t.defSlackM > 0 ? ' · 盘留${_slack(t.defSlackM)}m' : ''}',
                style: const TextStyle(color: kTextSub, fontSize: 11),
              ),
              onTap: () {
                st.applyTemplate(t);
                setSt(() {});
                toast(context, '已套用模板「${t.name}」');
              },
            ),
        ],
      ),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

String _kindName(int k) =>
    const {0: '默认', 1: '架空', 2: '埋地', 3: '管道'}[k] ?? '默认';

String _slack(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
