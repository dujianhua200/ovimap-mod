// v3.58.0 手机定位共享：协议解析 + 本机收发回环。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/services/loc_share.dart';

void main() {
  test('SharedPos 解析：合法/非法坐标', () {
    final p = SharedPos.fromJson(
        {'lat': 32.1, 'lon': 114.08, 'acc': 5, 'heading': 90, 'ts': 1, 'name': '安卓手机'});
    expect(p, isNotNull);
    expect(p!.heading, 90);
    expect(SharedPos.fromJson({'lat': 999, 'lon': 0}), isNull);
    expect(SharedPos.fromJson({'lon': 114}), isNull);
    expect(SharedPos.fromJson('x'), isNull);
  });

  test('接收端回环：POST /pos 触发回调，GET /ping 探活', () async {
    final svc = LocShareService.instance;
    SharedPos? got;
    svc.onRemotePos = (p) => got = p;
    expect(await svc.startReceiver(), isTrue);
    try {
      final client = HttpClient();
      final ping = await (await client
              .getUrl(Uri.parse('http://127.0.0.1:${LocShareService.port}/ping')))
          .close();
      expect(ping.statusCode, 200);
      final req = await client
          .postUrl(Uri.parse('http://127.0.0.1:${LocShareService.port}/pos'));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(const SharedPos(
              lat: 32.13, lon: 114.08, heading: 45, ts: 2, name: '安卓手机')
          .toJson()));
      final resp = await req.close();
      expect(resp.statusCode, 200);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(got?.lat, 32.13);
      expect(got?.heading, 45);
      client.close();
    } finally {
      await svc.stopReceiver();
    }
  });
}
