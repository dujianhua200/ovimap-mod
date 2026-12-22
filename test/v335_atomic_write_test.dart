import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/services/store.dart';

void main() {
  test('robustWrite 覆盖已有 JSON：内容完整且不残留临时文件', () async {
    final dir = Directory.systemTemp.createTempSync('ov_atomic_write');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final f = File('${dir.path}/draft.json');
    await robustWriteAsString(f, '{"v":1}');
    await robustWriteAsString(f, '{"v":2}');

    expect(await f.readAsString(), '{"v":2}');
    final leftovers = dir
        .listSync()
        .whereType<File>()
        .where((e) => e.path.contains('.tmp-') || e.path.endsWith('.bak'));
    expect(leftovers, isEmpty);
  });

  test('robustWriteBytes 可连续覆盖二进制导出文件', () async {
    final dir = Directory.systemTemp.createTempSync('ov_atomic_bytes');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final f = File('${dir.path}/export.dxf');
    await robustWriteBytes(f, const [1, 2, 3]);
    await robustWriteBytes(f, const [4, 5]);

    expect(await f.readAsBytes(), [4, 5]);
    expect(
      dir.listSync().whereType<File>().any((e) => e.path.contains('.tmp-')),
      isFalse,
    );
  });
}
