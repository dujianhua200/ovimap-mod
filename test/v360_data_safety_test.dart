// v3.60.0 数据防丢：草稿双份备份损坏恢复 + 每日自动备份。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';

import '_fs_cleanup.dart';

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('ovimap_v360');
    LabelStore.instance.setBaseDirForTest(dir);
  });
  tearDown(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  test('草稿主文件损坏时从备份恢复', () async {
    final st = LabelStore.instance;
    final l = MapLabel(id: 'a', typeId: 'concrete', lat: 32.13, lon: 114.08)
      ..seq = 1
      ..name = '测试杆';
    await st.saveDraft([l], '工程A');
    final labelsDir = await st.labelsDir();
    // 模拟意外退出写坏主文件
    await File('${labelsDir.path}/draft.json').writeAsString('{坏了');
    final back = await st.loadDraft();
    expect(back.length, 1);
    expect(back.first.name, '测试杆');
    final meta = await st.loadDraftMeta();
    expect(meta.projectName, '工程A');
  });

  test('每日自动备份复制工程文件', () async {
    final st = LabelStore.instance;
    await st.saveDraft(
        [MapLabel(id: 'a', typeId: 'concrete', lat: 32.13, lon: 114.08)],
        '工程B');
    await st.ensureDailyBackup();
    final labelsDir = await st.labelsDir();
    final root = Directory('${labelsDir.path}/auto_backup');
    expect(root.existsSync(), isTrue);
    final days = root.listSync().whereType<Directory>().toList();
    expect(days.length, 1);
    expect(File('${days.first.path}/draft.json').existsSync(), isTrue);
  });
}
