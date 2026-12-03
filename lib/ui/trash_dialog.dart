import 'package:flutter/material.dart';

import '../services/store.dart';
import '../state/app_state.dart';
import 'design_tokens.dart';
import 'dialogs.dart'
    show darkTextBtn, kAccent, kTextMain, kTextSub, showDarkDialog, toast;

/// 回收站对话框（v3.55）：列出已删除收藏，可恢复 / 彻底删除。
/// 移动端收藏抽屉与桌面左面板共用。
Future<void> showTrashDialog(BuildContext context, AppState st) async {
  var items = await st.store.listTrash();
  if (!context.mounted) return;
  await showDarkDialog(
    context,
    title: '回收站',
    width: 480,
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        if (items.isEmpty) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text('回收站是空的。删除的工程会先到这里，可恢复。',
                style: TextStyle(color: kTextSub, fontSize: 13)),
          );
        }
        return SizedBox(
          width: 440,
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: items.length,
            separatorBuilder: (_, __) =>
                const Divider(height: 1, color: TokC.divider),
            itemBuilder: (c, i) {
              final m = items[i];
              final when = m.deletedAt > 0
                  ? DateTime.fromMillisecondsSinceEpoch(m.deletedAt)
                  : null;
              final whenTxt = when == null
                  ? ''
                  : ' · ${when.month}/${when.day} ${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')} 删除';
              return ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(m.name.isEmpty ? '未命名' : m.name,
                    style: const TextStyle(color: kTextMain, fontSize: 13)),
                subtitle: Text('${m.count} 点$whenTxt',
                    style: const TextStyle(color: kTextSub, fontSize: 11)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '恢复',
                      icon: const Icon(Icons.restore_from_trash,
                          color: kAccent, size: 20),
                      onPressed: () async {
                        await st.restoreTrashed(m.id);
                        items = await st.store.listTrash();
                        setSt(() {});
                        if (context.mounted) {
                          toast(context, '已恢复「${m.name}」');
                        }
                      },
                    ),
                    IconButton(
                      tooltip: '彻底删除',
                      icon: const Icon(Icons.delete_forever_outlined,
                          color: TokC.danger, size: 20),
                      onPressed: () async {
                        final ok = await _confirmPurge(context, m);
                        if (ok != true) return;
                        await st.purgeTrashed(m.id);
                        items = await st.store.listTrash();
                        setSt(() {});
                        if (context.mounted) {
                          toast(context, '已彻底删除「${m.name}」');
                        }
                      },
                    ),
                  ],
                ),
              );
            },
          ),
        );
      },
    ),
    actions: [darkTextBtn('关闭', () => Navigator.pop(context))],
  );
}

Future<bool?> _confirmPurge(BuildContext context, CollectionMeta m) async {
  bool? result;
  await showDarkDialog(
    context,
    title: '彻底删除？',
    content: Text('「${m.name}」将被永久删除，无法恢复。',
        style: const TextStyle(color: kTextMain, fontSize: 13)),
    actions: [
      darkTextBtn('取消', () {
        result = false;
        Navigator.pop(context);
      }, color: kTextSub),
      darkTextBtn('彻底删除', () {
        result = true;
        Navigator.pop(context);
      }, color: TokC.danger),
    ],
  );
  return result;
}
