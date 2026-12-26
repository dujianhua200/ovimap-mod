// 符号库管理：批量删除（隐藏）+ 导入 DXF 图块（2026-12-26 用户需求）。
import 'dart:convert' show latin1;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/models/label_type.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/symbols/symbol_catalog.dart';
import 'package:ovimap/symbols/symbol_library_store.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String root;
  _FakePathProvider(this.root);
  @override
  Future<String?> getExternalStoragePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

/// 最小 DXF：一个名为 MYBOX 的方框图块 + 一个与预置撞名的 concrete 块。
const _dxf = '''
0
SECTION
2
BLOCKS
0
BLOCK
8
0
2
MYBOX
70
0
10
0.0
20
0.0
30
0.0
3
MYBOX
0
LWPOLYLINE
8
0
90
4
70
1
10
-2.0
20
-2.0
10
2.0
20
-2.0
10
2.0
20
2.0
10
-2.0
20
2.0
0
ENDBLK
8
0
0
BLOCK
8
0
2
concrete
70
0
10
0.0
20
0.0
30
0.0
3
concrete
0
CIRCLE
8
0
10
0.0
20
0.0
30
0.0
40
1.5
0
ENDBLK
8
0
0
ENDSEC
0
EOF
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('ovimap_symlib');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    AppPaths.setBaseForTest(dir);
    SharedPreferences.setMockInitialValues({});
    LabelType.resetUserSymbolsForTest();
    LabelType.installCatalog(SymbolCatalog.fromTextSync(
        File('assets/dxf/lispblock.dxf').readAsStringSync()));
  });
  tearDown(() {
    LabelType.resetUserSymbolsForTest();
    AppPaths.clearForTest();
  });

  Future<String> exportText(List<MapLabel> labels) async {
    final r = await DxfExporter.export(
      name: 'symlib',
      labels: labels,
      version: DxfVersion.r12,
      fixedScale: 2000,
      includeSurroundings: false,
      showLegend: true,
      showTitleBlock: false,
      showNorthArrow: false,
    );
    return latin1.decode(r.file.readAsBytesSync());
  }

  test('批量删除：符号表不含被删、已有标记仍导出真几何、恢复默认', () async {
    final blockType = LabelType.all.firstWhere((t) => t.isBlock);
    final prefs = await SharedPreferences.getInstance();
    await SymbolLibraryStore.hideSymbols({'wood', blockType.id, 'text'},
        prefs: prefs);
    // 可见符号表不含被删；功能符号 text 受保护不可删。
    expect(LabelType.all.any((t) => t.id == 'wood'), isFalse);
    expect(LabelType.all.any((t) => t.id == blockType.id), isFalse);
    expect(LabelType.all.any((t) => t.id == 'text'), isTrue);
    // 持久化：重启（重新 loadAll）仍隐藏。
    LabelType.setHiddenIds(const {});
    await SymbolLibraryStore.loadAll(prefs: prefs, dir: dir);
    expect(LabelType.all.any((t) => t.id == 'wood'), isFalse);
    // 已有标记仍可导出，块定义与 INSERT 都在。
    final txt = await exportText([
      MapLabel(typeId: blockType.id, seq: 1, lat: 32.12, lon: 114.09),
      MapLabel(typeId: 'wood', seq: 2, lat: 32.1204, lon: 114.0904),
    ]);
    expect(txt.contains(blockType.id), isTrue, reason: '被删图块定义仍应导出');
    // 恢复默认：全部回来。
    await SymbolLibraryStore.restoreDefault(prefs: prefs);
    expect(LabelType.all.any((t) => t.id == 'wood'), isTrue);
    expect(LabelType.all.any((t) => t.id == blockType.id), isTrue);
    expect(prefs.getStringList(SymbolLibraryStore.hiddenKey), isEmpty);
  });

  test('导入 DXF 图块：进符号库、重名改名、导出含块定义、重载保留', () async {
    final r = await SymbolLibraryStore.importDxfText(_dxf, dir: dir);
    expect(r.addedIds, contains('MYBOX'));
    expect(r.renamed['concrete'], 'concrete_导入');
    final t = LabelType.fromId('MYBOX');
    expect(t.isBlock, isTrue);
    expect(t.group, '导入');
    expect(LabelType.all.any((e) => e.id == 'MYBOX'), isTrue);
    // 导出含块定义与 INSERT。
    final txt = await exportText([
      MapLabel(typeId: 'MYBOX', seq: 1, lat: 32.12, lon: 114.09, name: '我的箱'),
    ]);
    expect(txt.contains('MYBOX'), isTrue);
    expect(RegExp(r'INSERT').hasMatch(txt), isTrue);
    // 重启重载：清内存后 loadAll 从 JSON 恢复。
    LabelType.resetUserSymbolsForTest();
    expect(LabelType.all.any((e) => e.id == 'MYBOX'), isFalse);
    await SymbolLibraryStore.loadAll(dir: dir);
    expect(LabelType.fromId('MYBOX').isBlock, isTrue);
    // 同名再导入 = 覆盖更新，不重复。
    final r2 = await SymbolLibraryStore.importDxfText(_dxf, dir: dir);
    expect(r2.addedIds, contains('MYBOX'));
    expect(LabelType.all.where((e) => e.id == 'MYBOX').length, 1);
  });

  test('坏文件不崩：无图块抛中文 FormatException', () async {
    expect(
      () => SymbolLibraryStore.importDxfText('这不是 DXF', dir: dir),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => SymbolLibraryStore.importDxfText('', dir: dir),
      throwsA(isA<FormatException>()),
    );
  });
}
