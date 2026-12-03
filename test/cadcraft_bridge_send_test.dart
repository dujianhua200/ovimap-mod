// “发送到 CadCraft”桥接发送（`CadcraftBridge.send`）：
// GET 取 rev → PUT；409 → Conflict（二选一）；force → 至多一次覆盖重试；
// 5xx → Error 中文。零网络：SyncApi 覆盖点。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:ovimap/sync/cadcraft_bridge.dart';
import 'package:ovimap/sync/sync_api.dart';

const _base = 'https://sync.example.com';
const _geojson = '{"type":"FeatureCollection","features":[]}';

SyncApi _api() => SyncApi(
      base: _base,
      token: 'tok-test',
      deviceId: 'dev-A',
      deviceName: '测试手机',
    );

http.Response _env(int code, Object? data, String message,
    {int status = 200}) {
  // http.Response(String) 只接受 Latin-1；中文 message 必须走 bytes（UTF-8），
  // 否则构造时即抛“Contains invalid characters”。
  return http.Response.bytes(
    utf8.encode(
        jsonEncode({'code': code, 'data': data, 'message': message})),
    status,
  );
}

void main() {
  tearDown(() {
    SyncApi.httpGetOverride = null;
    SyncApi.httpSendOverride = null;
  });

  test('首次发送成功 → Ok(rev)', () async {
    SyncApi.httpGetOverride = (url, {headers}) async =>
        _env(0, {'rev': 0, 'geojson': ''}, 'ok');
    SyncApi.httpSendOverride = (method, url, {headers, body}) async =>
        _env(0, {'rev': 1}, 'ok');
    final r = await CadcraftBridge.send(api: _api(), cid: 'c1', geojson: _geojson);
    expect(r, isA<CadcraftBridgeOk>());
    expect((r as CadcraftBridgeOk).rev, 1);
  });

  test('409 → Conflict（不自动覆盖，等用户二选一）', () async {
    SyncApi.httpGetOverride = (url, {headers}) async =>
        _env(0, {'rev': 2, 'geojson': ''}, 'ok');
    SyncApi.httpSendOverride = (method, url, {headers, body}) async =>
        _env(409, {'serverRev': 5, 'serverDeviceName': '桌面端'}, '冲突',
            status: 409);
    final r = await CadcraftBridge.send(api: _api(), cid: 'c1', geojson: _geojson);
    expect(r, isA<CadcraftBridgeConflict>());
    expect((r as CadcraftBridgeConflict).serverRev, 5);
    expect(r.serverDeviceName, '桌面端');
  });

  test('force 覆盖：按最新 rev 再 PUT 一次 → Ok', () async {
    var gets = 0;
    SyncApi.httpGetOverride = (url, {headers}) async {
      gets++;
      // 第一次 GET rev=2；覆盖重试前 GET rev=5。
      return _env(0, {'rev': gets == 1 ? 2 : 5, 'geojson': ''}, 'ok');
    };
    var puts = 0;
    SyncApi.httpSendOverride = (method, url, {headers, body}) async {
      puts++;
      // 覆盖点收到的 body 是 Map（_realSend 才会 jsonEncode）；兼容两种形态。
      final b = body is String
          ? jsonDecode(body) as Map
          : Map<String, dynamic>.from(body as Map);
      if (puts == 1) {
        expect(b['baseRev'], 2);
        return _env(409, {'serverRev': 5}, '冲突', status: 409);
      }
      expect(b['baseRev'], 5);
      return _env(0, {'rev': 6}, 'ok');
    };
    final r = await CadcraftBridge.send(
        api: _api(), cid: 'c1', geojson: _geojson, force: true);
    expect(r, isA<CadcraftBridgeOk>());
    expect((r as CadcraftBridgeOk).rev, 6);
  });

  test('服务端无桥接快照（GET 404）→ baseRev=0 发送', () async {
    var seenBaseRev = -1;
    SyncApi.httpGetOverride = (url, {headers}) async =>
        http.Response('not found', 404);
    SyncApi.httpSendOverride = (method, url, {headers, body}) async {
      final b = body is String
          ? jsonDecode(body) as Map
          : Map<String, dynamic>.from(body as Map);
      seenBaseRev = b['baseRev'] as int;
      return _env(0, {'rev': 1}, 'ok');
    };
    final r = await CadcraftBridge.send(api: _api(), cid: 'c1', geojson: _geojson);
    expect(r, isA<CadcraftBridgeOk>());
    expect(seenBaseRev, 0);
  });

  test('PUT 5xx → Error 中文，不抛', () async {
    SyncApi.httpGetOverride = (url, {headers}) async =>
        _env(0, {'rev': 0, 'geojson': ''}, 'ok');
    SyncApi.httpSendOverride = (method, url, {headers, body}) async =>
        _env(500, {}, '服务器内部错误', status: 500);
    final r = await CadcraftBridge.send(api: _api(), cid: 'c1', geojson: _geojson);
    expect(r, isA<CadcraftBridgeError>());
    expect((r as CadcraftBridgeError).message, contains('发送失败'));
  });
}
