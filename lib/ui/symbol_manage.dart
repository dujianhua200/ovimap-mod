/// 符号库管理（桌面+移动共用）：批量删除不需要的符号、导入自己的符号。
///
/// 删除是隐藏：符号库不再显示、不可新选；已有工程里已用该符号的标记
/// 不受影响，照常渲染、导出。误删点「恢复默认」全部回来。
/// 导入：选 DXF 文件，里面的图块进符号库「导入」组，可放置、导出带真几何。
library;

import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../export/gbk_util.dart';
import '../models/label_type.dart';
import '../state/app_state.dart';
import '../symbols/symbol_library_store.dart';
import 'design_tokens.dart';
import 'dialogs.dart';

Future<void> showSymbolManage(BuildContext context, AppState st) async {
  final selected = <String>{};
  await showDarkDialog(
    context,
    title: '符号库管理（批量删除 / 导入）',
    width: 720,
    content: StatefulBuilder(
      builder: (ctx, setState) {
        final all = LabelType.allIncludingHidden;
        return SizedBox(
          width: 700,
          height: MediaQuery.of(ctx).size.height * 0.55,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '勾选不需要的符号后点「批量删除」：符号库不再显示、不可新选；'
                '已有工程里已用的标记不受影响，导出照常。已删除 ${LabelType.hiddenIds.length} 个。',
                style: const TextStyle(color: kTextSub, fontSize: 12, height: 1.4),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: ListView.builder(
                  itemCount: all.length,
                  itemBuilder: (_, i) {
                    final t = all[i];
                    final hidden = LabelType.isHidden(t.id);
                    final locked = LabelType.protectedIds.contains(t.id);
                    return CheckboxListTile(
                      dense: true,
                      value: selected.contains(t.id),
                      onChanged: (hidden || locked)
                          ? null
                          : (v) => setState(() => v == true
                              ? selected.add(t.id)
                              : selected.remove(t.id)),
                      title: Text(
                        '${t.name}${t.isBlock ? '（${t.id}）' : ''}'
                        '${t.group.isNotEmpty ? ' · ${t.group}' : ''}'
                        '${hidden ? ' · 已删除' : ''}${locked ? ' · 功能符号不可删' : ''}',
                        style: TextStyle(
                          color: hidden ? kTextSub : kTextMain,
                          fontSize: 13,
                          decoration:
                              hidden ? TextDecoration.lineThrough : null,
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                darkTextBtn('批量删除（${selected.length}）', () async {
                  if (selected.isEmpty) {
                    toast(ctx, '先勾选要删除的符号');
                    return;
                  }
                  await SymbolLibraryStore.hideSymbols(selected);
                  // 当前符号被删：切到第一个可见符号，避免继续落被删符号。
                  if (LabelType.isHidden(st.curType.id)) {
                    st.setType(LabelType.all.first);
                  } else {
                    st.setType(st.curType); // 触发刷新
                  }
                  setState(selected.clear);
                  if (ctx.mounted) toast(ctx, '已删除，符号库不再显示（可恢复默认）');
                }, color: TokC.danger),
                darkTextBtn('恢复默认', () async {
                  await SymbolLibraryStore.restoreDefault();
                  st.setType(st.curType);
                  setState(() {});
                  if (ctx.mounted) toast(ctx, '已恢复全部符号');
                }),
                darkTextBtn('导入符号（DXF）…', () async {
                  final msg = await _importSymbols(ctx);
                  if (msg != null && ctx.mounted) toast(ctx, msg);
                  st.setType(st.curType);
                  setState(() {});
                }, color: kGreen),
              ]),
            ],
          ),
        );
      },
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

/// 选 DXF 文件导入图块。返回提示文案；用户取消返回 null。
Future<String?> _importSymbols(BuildContext context) async {
  FilePickerResult? picked;
  try {
    picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['dxf'],
      withData: true,
    );
  } catch (e) {
    return '打开文件选择器失败：$e';
  }
  if (picked == null || picked.files.isEmpty) return null;
  final f = picked.files.first;
  try {
    List<int>? bytes = f.bytes;
    if (bytes == null && f.path != null) {
      bytes = await File(f.path!).readAsBytes();
    }
    if (bytes == null || bytes.isEmpty) return '读取失败：文件为空或无法读取';
    // DXF 常见 GBK 编码：UTF-8 解不出就按 GBK 解。
    String text;
    try {
      text = utf8.decode(bytes);
    } catch (_) {
      text = gbkDecodeBytes(bytes);
    }
    final r = await SymbolLibraryStore.importDxfText(text);
    final renamed = r.renamed.isEmpty
        ? ''
        : '；重名已改名：${r.renamed.entries.map((e) => '${e.key}→${e.value}').join('、')}';
    final skipped =
        r.skipped.isEmpty ? '' : '；跳过 ${r.skipped.length} 个（${r.skipped.join('、')}）';
    return '已导入 ${r.addedIds.length} 个符号到「导入」组$renamed$skipped';
  } on FormatException catch (e) {
    return '导入失败：${e.message}';
  } catch (e) {
    return '导入失败：$e';
  }
}
