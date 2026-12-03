// v3.55 奥维式升级 Phase 1：业务图层开关 + 回收站。
// 覆盖：回收站往返（删除→恢复→彻底删除）、AppState 删除走回收站、
// 图层开关默认值与持久化。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/state/app_state.dart';

import '_fs_cleanup.dart';

final store = LabelStore.instance;

List<MapLabel> twoLabels() => [
      MapLabel(typeId: 'pole', seq: 1, lat: 32.0, lon: 114.0, name: '杆1'),
      MapLabel(typeId: 'pole', seq: 2, lat: 32.001, lon: 114.0, name: '杆2'),
    ];

void main() {
  late Directory dir;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('ovimap_v355');
    store.setBaseDirForTest(dir);
  });

  tearDownAll(() async {
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  group('回收站（store 层）', () {
    test('删除→回收站→恢复→再删→彻底删除 全往返', () async {
      final cid = await store.finishCollection(
          name: '回收站工程',
          kind: 'label',
          folderId: '',
          editMode: 'design',
          labels: twoLabels());

      // 删除进回收站
      expect(await store.trashCollection(cid), isTrue);
      expect((await store.loadIndex()).any((m) => m.id == cid), isFalse);
      expect(await store.loadCollection(cid), isEmpty,
          reason: '内容文件已改名，正常路径读不到');
      final trash = await store.listTrash();
      expect(trash.length, 1);
      expect(trash.single.id, cid);
      expect(trash.single.deletedAt, greaterThan(0));

      // 恢复
      expect(await store.restoreCollection(cid), isTrue);
      expect((await store.loadIndex()).any((m) => m.id == cid), isTrue);
      expect((await store.loadCollection(cid)).length, 2,
          reason: '恢复后点位数据完好');
      expect(await store.listTrash(), isEmpty);

      // 再删并彻底删除
      expect(await store.trashCollection(cid), isTrue);
      await store.purgeCollection(cid);
      expect(await store.listTrash(), isEmpty);
      expect(await store.restoreCollection(cid), isFalse,
          reason: '彻底删除后不可恢复');
    });

    test('不存在的 cid 进回收站返回 false，不抛错', () async {
      expect(await store.trashCollection('no-such-id'), isFalse);
      expect(await store.restoreCollection('no-such-id'), isFalse);
    });
  });

  group('AppState 接线', () {
    late AppState st;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      st = AppState();
      st.setPrefsForTest(await SharedPreferences.getInstance());
    });

    test('deleteCollection 走回收站而非硬删', () async {
      final cid = await store.finishCollection(
          name: '待删工程',
          kind: 'label',
          folderId: '',
          editMode: 'design',
          labels: twoLabels());
      await st.refreshCollections();
      expect(st.collections.any((m) => m.id == cid), isTrue);

      await st.deleteCollection(cid);
      expect(st.collections.any((m) => m.id == cid), isFalse);
      expect((await store.listTrash()).any((m) => m.id == cid), isTrue,
          reason: '删除后应在回收站里');

      await st.restoreTrashed(cid);
      expect(st.collections.any((m) => m.id == cid), isTrue,
          reason: '恢复后回到收藏列表');
    });

    test('图层开关默认全开，设置后持久化', () async {
      expect(st.layerSegLines, isTrue);
      expect(st.layerTopoLines, isTrue);
      expect(st.layerSegTexts, isTrue);
      expect(st.layerLabelTexts, isTrue);

      await st.setLayerToggle(AppState.prefLayerSegLines, false);
      expect(st.layerSegLines, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppState.prefLayerSegLines), isFalse);

      await st.setLayerToggle(AppState.prefLayerLabelTexts, false);
      expect(st.layerLabelTexts, isFalse);
      expect(prefs.getBool(AppState.prefLayerLabelTexts), isFalse);

      // 未知键不改状态、不抛错
      await st.setLayerToggle('bogus', false);
      expect(st.layerTopoLines, isTrue);
    });
  });
}
