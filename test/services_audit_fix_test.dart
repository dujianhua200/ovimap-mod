// services 审查修复回归：store 结构校验/备份恢复/损坏区分/id 净化、
// photos purgeOrphans 全量扫描、tile_cache 魔数+原子写、search 总时限+序号守卫。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/amap.dart';
import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/services/photos.dart';
import 'package:ovimap/services/search.dart';
import 'package:ovimap/services/store.dart';
import 'package:ovimap/services/tianditu.dart';
import 'package:ovimap/services/tile_cache.dart';

import '_fs_cleanup.dart';

void main() {
  late Directory dir;
  final store = LabelStore.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('ovimap_svc_audit');
    store.setBaseDirForTest(dir);
    PhotoService.resetDirForTest();
  });
  tearDown(() async {
    AmapClient.httpGetOverride = null;
    TiandituClient.httpGetOverride = null;
    CacheTileProvider.httpGetOverride = null;
    PhotoService.resetDirForTest();
    AppPaths.clearForTest();
    await deleteTempDirResilient(dir);
  });

  Future<Directory> labels() => store.labelsDir();
  MapLabel pole(String id) =>
      MapLabel(id: id, typeId: 'concrete', lat: 32.13, lon: 114.08);

  group('store 结构校验与备份恢复', () {
    test('draft 主文件结构错（{}）走备份恢复并修复主文件', () async {
      await store.saveDraft([pole('a')..name = '杆A'], '工程A');
      final d = await labels();
      await File('${d.path}/draft.json').writeAsString('{}');
      final back = await store.loadDraft();
      expect(back.length, 1);
      expect(back.first.name, '杆A');
      final main =
          jsonDecode(await File('${d.path}/draft.json').readAsString()) as Map;
      expect(main['labels'], isList, reason: '主文件应被备份恢复');
    });

    test('index 主文件结构错（无 items）走备份恢复', () async {
      final cid = await store.finishCollection(
        name: '工程1',
        kind: 'label',
        folderId: '',
        editMode: 'design',
        labels: [pole('a')],
        clearDraftNow: false,
      );
      final d = await labels();
      await File('${d.path}/index.json').writeAsString('{"foo":1}');
      final idx = await store.loadIndex();
      expect(idx.map((e) => e.id), contains(cid));
    });

    test('index 旧版纯数组格式仍可读（不误判结构错）', () async {
      final d = await labels();
      await File('${d.path}/index.json').writeAsString(
        jsonEncode([
          {'id': 'old1', 'name': '旧工程', 'kind': 'label', 'count': 2},
        ]),
      );
      final idx = await store.loadIndex();
      expect(idx.single.id, 'old1');
      expect(idx.single.count, 2);
    });

    test('CollectionMeta 一字段类型错不整表消失', () async {
      final m = CollectionMeta.fromJson({
        'id': 123,
        'name': 456,
        'kind': true,
        'count': '7',
        'folder': 9,
        'createdAt': '1700000000000',
        'color': '255',
        'width': '2.5',
        'desc': ['坏'],
      });
      expect(m.id, '123');
      expect(m.name, '456');
      expect(m.count, 7);
      expect(m.folder, '9');
      expect(m.createdAt, 1700000000000);
      expect(m.color, 255);
      expect(m.width, 2.5);
      expect(m.desc, '');

      final d = await labels();
      await File('${d.path}/index.json').writeAsString(
        jsonEncode({
          'items': [
            {'id': 'ok', 'name': '好', 'count': '3'},
            '坏条目',
            {'id': 'ok2', 'name': 42},
          ],
        }),
      );
      final idx = await store.loadIndex();
      expect(idx.length, 2, reason: '坏条目只跳过自身');
    });

    test('folders 双份备份 + 主文件损坏恢复', () async {
      final f = await store.addFolder('信阳片区');
      final d = await labels();
      expect(File('${d.path}/folders_backup.json').existsSync(), isTrue);
      await File('${d.path}/folders.json').writeAsString('{"坏":1}');
      final back = await store.loadFolders();
      expect(back.any((e) => e.id == f.id && e.name == '信阳片区'), isTrue);
    });

    test('trash 双份备份 + 主文件损坏恢复', () async {
      final cid = await store.finishCollection(
        name: '待删工程',
        kind: 'label',
        folderId: '',
        editMode: 'design',
        labels: [pole('a')],
        clearDraftNow: false,
      );
      expect(await store.trashCollection(cid), isTrue);
      final d = await labels();
      expect(File('${d.path}/trash_backup.json').existsSync(), isTrue);
      await File('${d.path}/trash.json').writeAsString('[1,2');
      final trash = await store.listTrash();
      expect(trash.map((e) => e.id), contains(cid));
      expect(await store.restoreCollection(cid), isTrue);
      expect((await store.loadCollection(cid)).length, 1);
    });
  });

  group('store applyRemoteCollection / loadCollection', () {
    test('远端 payload 解析失败/无 labels 中止不落盘', () async {
      final cid = await store.finishCollection(
        name: '本地工程',
        kind: 'label',
        folderId: '',
        editMode: 'design',
        labels: [pole('a')],
        clearDraftNow: false,
      );
      final d = await labels();
      final before = await File('${d.path}/collection_$cid.json')
          .readAsString();
      final indexBefore = await File('${d.path}/index.json').readAsString();
      for (final bad in ['不是json', '{"name":"x"}', '{"labels":"坏"}', '[]']) {
        await expectLater(
          store.applyRemoteCollection(
            cid,
            bad,
            meta: CollectionMeta(id: cid, name: '远端'),
          ),
          throwsA(isA<FormatException>()),
          reason: 'bad payload: $bad',
        );
      }
      expect(
        await File('${d.path}/collection_$cid.json').readAsString(),
        before,
        reason: '本地工程文件不得被坏 payload 覆写',
      );
      expect(
        await File('${d.path}/index.json').readAsString(),
        indexBefore,
        reason: '索引不得被动',
      );
      expect((await store.loadCollection(cid)).length, 1);
    });

    test('loadCollection 缺失/真空返 []，损坏抛错，try 版返 null', () async {
      expect(await store.loadCollection('no-such'), isEmpty);
      final d = await labels();
      await File('${d.path}/collection_empty1.json')
          .writeAsString('{"labels":[]}');
      expect(await store.loadCollection('empty1'), isEmpty);
      expect(await store.tryLoadCollection('empty1'), isEmpty);

      await File('${d.path}/collection_bad1.json').writeAsString('{坏了');
      await expectLater(
        store.loadCollection('bad1'),
        throwsA(isA<CollectionCorruptException>()),
      );
      expect(await store.tryLoadCollection('bad1'), isNull);

      await File('${d.path}/collection_bad2.json').writeAsString('{}');
      await expectLater(
        store.loadCollection('bad2'),
        throwsA(isA<CollectionCorruptException>()),
        reason: '无 labels 结构错与真空区分',
      );
    });

    test('id 路径净化防 ../ 穿越', () async {
      const evil = '/../../evil';
      await store.finishCollection(
        existingId: evil,
        name: '穿越测试',
        kind: 'label',
        folderId: '',
        editMode: 'design',
        labels: [pole('a')],
        clearDraftNow: false,
      );
      expect(
        File('${dir.path}/evil.json').existsSync(),
        isFalse,
        reason: '不得写出 labels 目录',
      );
      final d = await labels();
      final inside = d
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('evil'))
          .toList();
      expect(inside, isNotEmpty, reason: '文件应落在 labels 内（净化名）');
      expect(
        (await store.loadCollection(evil)).length,
        1,
        reason: '同一 id 读回走同一净化路径',
      );
    });
  });

  group('store 每日备份', () {
    test('临时目录清理 + 完整备份改名落地 + 只保留 7 份日期目录', () async {
      await store.saveDraft([pole('a')], '工程B');
      final d = await labels();
      final root = Directory('${d.path}/auto_backup');
      await root.create(recursive: true);
      // 上次中断的半成品临时目录 + 8 份旧日期备份
      final stale = Directory('${root.path}/.tmp-2000-01-01-0');
      await stale.create();
      await File('${stale.path}/draft.json').writeAsString('半成品');
      for (var i = 1; i <= 8; i++) {
        await Directory('${root.path}/2020-01-0$i').create();
      }
      await store.ensureDailyBackup();
      expect(stale.existsSync(), isFalse, reason: '半成品临时目录应被清掉');
      final names = root
          .listSync()
          .whereType<Directory>()
          .map((e) => e.uri.pathSegments.where((x) => x.isNotEmpty).last)
          .toList();
      expect(
        names.where((n) => n.startsWith('.tmp-')),
        isEmpty,
        reason: '成功后不留临时目录',
      );
      final dateDirs = names.where(
        (n) => RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(n),
      );
      expect(dateDirs.length, 7, reason: '含今天共保留最近 7 份');
      final today = dateDirs.reduce((a, b) => a.compareTo(b) > 0 ? a : b);
      expect(File('${root.path}/$today/draft.json').existsSync(), isTrue);
    });

    test('备份根不可用时静默失败、不留不完整日期目录', () async {
      await store.saveDraft([pole('a')], '工程C');
      final d = await labels();
      // auto_backup 被一个普通文件占住 → 创建临时目录必失败
      await File('${d.path}/auto_backup').writeAsString('占位');
      await store.ensureDailyBackup(); // 不应抛
      expect(Directory('${d.path}/auto_backup').existsSync(), isFalse);
    });
  });

  group('photos purgeOrphans 全量扫描', () {
    Future<void> seedPhoto(String name) async {
      final pd = await PhotoService.dir();
      await File('${pd.path}/$name').writeAsString('img');
    }

    test('附件/回收站/草稿/每日备份引用都不误删，调用方传空也安全', () async {
      final d = await labels();
      await File('${d.path}/collection_c1.json').writeAsString(
        jsonEncode({
          'labels': [
            {
              'photoPaths': ['keep_photo.jpg'],
              'attachments': [
                {'file': 'keep_attach.pdf', 'kind': 'doc'},
              ],
            },
          ],
        }),
      );
      await File('${d.path}/trash_collection_c2.json').writeAsString(
        jsonEncode({
          'labels': [
            {
              'photoPaths': ['keep_trash.jpg'],
            },
          ],
        }),
      );
      await File('${d.path}/draft.json').writeAsString(
        jsonEncode({
          'labels': [
            {
              'photoPaths': ['keep_draft.jpg'],
            },
          ],
        }),
      );
      final ab = Directory('${d.path}/auto_backup/2020-01-01');
      await ab.create(recursive: true);
      await File('${ab.path}/collection_c3.json').writeAsString(
        jsonEncode({
          'labels': [
            {
              'photoPaths': ['keep_backup.jpg'],
            },
          ],
        }),
      );
      for (final n in [
        'keep_photo.jpg',
        'keep_attach.pdf',
        'keep_trash.jpg',
        'keep_draft.jpg',
        'keep_backup.jpg',
        'orphan.jpg',
      ]) {
        await seedPhoto(n);
      }
      // 模拟现有 UI 调用方只传 photoPaths 甚至传空：服务层扫描兜底。
      final purged = await PhotoService.purgeOrphans([<String>[]]);
      expect(purged, 1, reason: '只删真孤儿');
      final pd = await PhotoService.dir();
      final left = pd
          .listSync()
          .whereType<File>()
          .map((f) => f.uri.pathSegments.last)
          .toSet();
      expect(
        left,
        containsAll([
          'keep_photo.jpg',
          'keep_attach.pdf',
          'keep_trash.jpg',
          'keep_draft.jpg',
          'keep_backup.jpg',
        ]),
      );
      expect(left, isNot(contains('orphan.jpg')));
    });

    test('任一工程文件损坏时中止清理返 -1，一个都不删', () async {
      final d = await labels();
      await File('${d.path}/collection_bad.json').writeAsString('{坏了');
      await seedPhoto('maybe_referenced.jpg');
      final purged = await PhotoService.purgeOrphans([<String>[]]);
      expect(purged, -1);
      final pd = await PhotoService.dir();
      expect(File('${pd.path}/maybe_referenced.jpg').existsSync(), isTrue);
    });
  });

  group('tile_cache 魔数校验与原子写', () {
    final png = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2];
    final jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 1, 2];
    final webp = <int>[
      0x52,
      0x49,
      0x46,
      0x46,
      0,
      0,
      0,
      0,
      0x57,
      0x45,
      0x42,
      0x50,
    ];

    test('isValidTileImage 认 PNG/JPEG/WebP，拒 HTML/空/截断', () {
      expect(CacheTileProvider.isValidTileImage(png), isTrue);
      expect(CacheTileProvider.isValidTileImage(jpeg), isTrue);
      expect(CacheTileProvider.isValidTileImage(webp), isTrue);
      expect(
        CacheTileProvider.isValidTileImage('<html>portal</html>'.codeUnits),
        isFalse,
      );
      expect(CacheTileProvider.isValidTileImage(const []), isFalse);
      expect(CacheTileProvider.isValidTileImage(png.sublist(0, 4)), isFalse);
    });

    test('坏缓存删除重抓；坏响应不缓存；好缓存不走网络', () async {
      final provider = CacheTileProvider(
        sourceId: 'testsrc',
        urlTemplate: 'https://example.invalid/{z}/{x}/{y}',
      );
      const coord = TileCoordinates(3, 4, 5);
      final tiles = await store.tilesDir();
      final cacheFile = File('${tiles.path}/testsrc/5/3_4.tile');
      await cacheFile.parent.create(recursive: true);
      await cacheFile.writeAsString('<html>坏瓦片</html>');

      var calls = 0;
      CacheTileProvider.httpGetOverride = (url, {headers}) async {
        calls++;
        return http.Response.bytes(png, 200);
      };
      final bytes = await provider.fetchBytes(coord);
      expect(bytes, png);
      expect(calls, 1, reason: '坏缓存应触发重抓');
      expect(await cacheFile.readAsBytes(), png, reason: '重抓结果原子落盘替换坏缓存');
      // 无临时文件残留
      expect(
        cacheFile.parent.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // 好缓存命中：不再请求网络
      final again = await provider.fetchBytes(coord);
      expect(again, png);
      expect(calls, 1);

      // 网络返回 HTML（captive portal）：抛错且不毒化缓存
      const coord2 = TileCoordinates(9, 9, 5);
      CacheTileProvider.httpGetOverride = (url, {headers}) async =>
          http.Response('<html>portal</html>', 200);
      await expectLater(
        provider.fetchBytes(coord2),
        throwsA(isA<HttpException>()),
      );
      expect(File('${tiles.path}/testsrc/5/9_9.tile').existsSync(), isFalse);
    });
  });

  group('search 总时限与序号守卫', () {
    http.Response amapOk(String name) => http.Response(
      jsonEncode({
        'status': '1',
        'info': 'OK',
        'infocode': '10000',
        'pois': [
          {'name': name, 'address': 'a', 'location': '114.0801,32.1001'},
        ],
      }),
      200,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

    test('总时限到点中止，不再降级下一源', () async {
      var tdtCalls = 0;
      AmapClient.httpGetOverride = (uri) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return amapOk('慢结果');
      };
      TiandituClient.httpGetOverride = (uri) async {
        tdtCalls++;
        return http.Response('{}', 200);
      };
      await expectLater(
        SearchService.search(
          '李庄',
          amapKey: 'A',
          tdtKey: 'T',
          overallTimeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(tdtCalls, 0, reason: '总时限到点后不得继续降级');
    });

    test('旧请求被新请求取代：旧结果不覆盖，抛 SearchSupersededException', () async {
      var calls = 0;
      AmapClient.httpGetOverride = (uri) async {
        calls++;
        if (calls == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return amapOk('旧结果');
        }
        return amapOk('新结果');
      };
      final f1 = SearchService.search('旧词', amapKey: 'A');
      final f1Assertion = expectLater(
        f1,
        throwsA(isA<SearchSupersededException>()),
      );
      final r2 = await SearchService.search('新词', amapKey: 'A');
      expect(r2.single.name, '新结果');
      await f1Assertion;
    });
  });
}
