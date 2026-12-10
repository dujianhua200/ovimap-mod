import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/label_type.dart';
import 'dialogs.dart';
import 'design_tokens.dart';

/// 布杆设置（等距 / 随意随机档距 + 标签类型 + 小数位），
/// 自动布杆与轨迹转杆路两个对话框共用。
class PolePlaceOptions {
  bool random = true; // true=随意布杆（随机档距），false=等距
  final spacingCtl = TextEditingController(text: '50');
  final minCtl = TextEditingController(text: '40');
  final maxCtl = TextEditingController(text: '70');
  int decimals = 0; // 0=不保留小数，1/2=保留位数
  String typeId;

  PolePlaceOptions({this.typeId = 'concrete'});

  /// 校验并解析；不合法返回错误文案，合法返回 null。
  String? validate() {
    if (random) {
      final lo = double.tryParse(minCtl.text.trim());
      final hi = double.tryParse(maxCtl.text.trim());
      if (lo == null || hi == null || !lo.isFinite || !hi.isFinite) {
        return '档距范围填数字（如 40 到 70）';
      }
      if (lo <= 0) return '最小档距需为正数';
      if (hi < lo) return '最大档距不能小于最小档距';
    } else {
      final sp = double.tryParse(spacingCtl.text.trim());
      if (sp == null || !sp.isFinite || sp <= 0) return '档距需为正数';
    }
    return null;
  }

  double get spacing => double.tryParse(spacingCtl.text.trim()) ?? 50;
  double? get randomMin =>
      random ? double.tryParse(minCtl.text.trim()) : null;
  double? get randomMax =>
      random ? double.tryParse(maxCtl.text.trim()) : null;
}

class PolePlaceSettings extends StatelessWidget {
  final PolePlaceOptions opts;
  final void Function(void Function()) setSt;

  /// 限定可选标签类型（id, 显示名）；null=全部。自动杆路只给
  /// gl00311111111 与原有人井两个（用户 2026-12-10 定）。
  final List<(String, String)>? typeChoices;

  /// 隐藏「布杆方式」行（自动杆路固定随机间距）。
  final bool hideMode;

  const PolePlaceSettings(
      {super.key,
      required this.opts,
      required this.setSt,
      this.typeChoices,
      this.hideMode = false});

  Widget _chip(String text, bool selected, VoidCallback onTap) {
    return ChoiceChip(
      label: Text(text,
          style: TextStyle(
              fontSize: 12, color: selected ? Colors.black : kTextMain)),
      selected: selected,
      selectedColor: kAccent,
      backgroundColor: TokC.field,
      side: BorderSide.none,
      onSelected: (_) => onTap(),
    );
  }

  Widget _numField(TextEditingController ctl, String label) {
    return TextField(
      controller: ctl,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
      style: const TextStyle(color: kTextMain, fontSize: 14),
      decoration: dec(label),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!hideMode) ...[
          const Text('布杆方式', style: TextStyle(color: kTextSub, fontSize: 11)),
          const SizedBox(height: 4),
          Wrap(spacing: 6, runSpacing: 6, children: [
            _chip('随意布杆（随机档距）', opts.random,
                () => setSt(() => opts.random = true)),
            _chip('等距布杆', !opts.random,
                () => setSt(() => opts.random = false)),
          ]),
          const SizedBox(height: 8),
        ],
        if (opts.random) ...[
          Row(children: [
            Expanded(child: _numField(opts.minCtl, '最小档距(米)')),
            const SizedBox(width: 8),
            Expanded(child: _numField(opts.maxCtl, '最大档距(米)')),
          ]),
          const SizedBox(height: 8),
          const Text('档距小数位', style: TextStyle(color: kTextSub, fontSize: 11)),
          const SizedBox(height: 4),
          Wrap(spacing: 6, runSpacing: 6, children: [
            _chip('不保留小数', opts.decimals == 0,
                () => setSt(() => opts.decimals = 0)),
            _chip('保留1位', opts.decimals == 1,
                () => setSt(() => opts.decimals = 1)),
            _chip('保留2位', opts.decimals == 2,
                () => setSt(() => opts.decimals = 2)),
          ]),
        ] else
          _numField(opts.spacingCtl, '平均档距(米)'),
        const SizedBox(height: 10),
        const Text('标签类型', style: TextStyle(color: kTextSub, fontSize: 11)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: typeChoices != null
              ? [
                  for (final (id, label) in typeChoices!)
                    _chip(label, opts.typeId == id,
                        () => setSt(() => opts.typeId = id)),
                ]
              : [
                  for (final t in LabelType.all.where((t) =>
                      !const ['text', 'track', 'none', 'area'].contains(t.id)))
                    _chip(t.name, opts.typeId == t.id,
                        () => setSt(() => opts.typeId = t.id)),
                ],
        ),
      ],
    );
  }
}
