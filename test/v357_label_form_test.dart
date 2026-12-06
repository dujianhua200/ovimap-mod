// v3.57 标签表单+附件：新字段 JSON 往返、旧 JSON 默认值、BoQ 杆高分列、
// 端口口径、附件增删引用、类型判定。
import 'package:flutter_test/flutter_test.dart';

import 'package:ovimap/export/csv.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/services/photos.dart';

MapLabel pole({double h = 0, int guy = 0, String kind = ''}) => MapLabel(
    typeId: 'concrete', seq: 1, lat: 32.0, lon: 114.0)
  ..poleHeightM = h
  ..guyCount = guy
  ..guyKind = kind;

void main() {
  group('模型与 JSON', () {
    test('新字段往返一致；0/空不落盘', () {
      final l = pole(h: 10, guy: 2, kind: '普通')
        ..jointModel = '24芯卧式'
        ..jointCores = 24
        ..portTotal = 16
        ..portUsed = 5
        ..attachments = [
          Attachment(file: 'a.pdf', kind: 'doc', caption: '竣工单', ts: 123)
        ];
      final j = l.toJson();
      expect(j['poleHeightM'], 10.0);
      expect(j['guyCount'], 2);
      expect(j['attachments'], isNotEmpty);
      final back = MapLabel.fromJson(j);
      expect(back.poleHeightM, 10.0);
      expect(back.guyCount, 2);
      expect(back.guyKind, '普通');
      expect(back.jointModel, '24芯卧式');
      expect(back.jointCores, 24);
      expect(back.portTotal, 16);
      expect(back.portUsed, 5);
      expect(back.attachments.single.file, 'a.pdf');
      expect(back.attachments.single.caption, '竣工单');

      final empty = MapLabel(typeId: 'concrete', seq: 1).toJson();
      expect(empty.containsKey('poleHeightM'), isFalse);
      expect(empty.containsKey('attachments'), isFalse);
    });

    test('旧 JSON 缺新字段 → 默认值，不抛错', () {
      final old = {
        'id': 'x1',
        'typeId': 'concrete',
        'seq': 3,
        'lat': 32.0,
        'lon': 114.0,
        'name': '老杆',
      };
      final l = MapLabel.fromJson(old);
      expect(l.poleHeightM, 0);
      expect(l.guyCount, 0);
      expect(l.portTotal, 0);
      expect(l.attachments, isEmpty);
      expect(l.name, '老杆');
    });

    test('clone 深拷贝附件', () {
      final l = pole()..attachments = [Attachment(file: 'a.pdf')];
      final c = l.clone();
      c.attachments.single.caption = '改';
      expect(l.attachments.single.caption, '');
    });

    test('附件增删只动引用列表', () {
      final l = pole();
      l.attachments.add(Attachment(file: 'a.pdf', kind: 'doc'));
      l.attachments.add(Attachment(file: 'b.mp3', kind: 'audio'));
      expect(l.attachments.length, 2);
      l.attachments.removeAt(0);
      expect(l.attachments.single.file, 'b.mp3');
    });

    test('附件类型按扩展名推断', () {
      expect(PhotoService.attachmentKind('x.JPG'), 'photo');
      expect(PhotoService.attachmentKind('x.pdf'), 'doc');
      expect(PhotoService.attachmentKind('x.m4a'), 'audio');
      expect(PhotoService.attachmentKind('x.bin'), 'other');
    });
  });

  group('类型判定', () {
    test('杆/箱判定', () {
      expect(isPoleLabel(pole()), isTrue);
      expect(isPoleLabel(MapLabel(typeId: 'fiberbox')), isFalse);
      expect(isBoxLabel(MapLabel(typeId: 'fiberbox')), isTrue);
      expect(isBoxLabel(MapLabel(typeId: 'concrete')), isFalse);
    });
  });

  group('BoQ 杆高分列', () {
    test('按实际杆高分组，未填单列，拉线合计', () {
      final labels = [
        pole(h: 8, guy: 1),
        pole(h: 8),
        pole(h: 10, guy: 2),
        pole(), // 未填
        MapLabel(typeId: 'wood', seq: 1, lat: 32.0, lon: 114.0),
      ];
      final body = CsvExporter.buildBoqBody(labels);
      expect(body, contains('水泥杆 8m,根,2'));
      expect(body, contains('水泥杆 10m,根,1'));
      expect(body, contains('水泥杆 杆高未填,根,1'));
      expect(body, contains('拉线,条,3'));
      expect(body, isNot(contains('人工拆分')));
    });

    test('无水泥杆时输出 0 行不崩', () {
      final body = CsvExporter.buildBoqBody(
          [MapLabel(typeId: 'fiberbox', seq: 1, lat: 32.0, lon: 114.0)]);
      expect(body, contains('水泥杆,根,0'));
    });
  });
}
