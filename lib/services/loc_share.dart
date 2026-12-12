import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// 手机定位共享（局域网直连，v3.58.0）。
///
/// 场景：手机在手里走查，Mac / iPad 看大图。手机开热点、Mac/iPad 连上
/// （或同一 Wi-Fi），发送端每 2 秒把 GPS 位置 + 方向 POST 给接收端，
/// 接收端地图实时显示手机位置与方向箭头。不依赖同步服务器/外网。
///
/// 协议：`POST http://<接收端IP>:8787/pos`，JSON：
/// `{lat, lon, acc, heading, speed, ts, name}`；`GET /ping` 探活。
class SharedPos {
  final double lat;
  final double lon;
  final double? acc;
  final double? heading;
  final double? speed;
  final int ts;
  final String name;
  const SharedPos({
    required this.lat,
    required this.lon,
    this.acc,
    this.heading,
    this.speed,
    required this.ts,
    this.name = '',
  });

  Map<String, Object?> toJson() => {
        'lat': lat,
        'lon': lon,
        if (acc != null) 'acc': acc,
        if (heading != null) 'heading': heading,
        if (speed != null) 'speed': speed,
        'ts': ts,
        'name': name,
      };

  static SharedPos? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final lat = (raw['lat'] as num?)?.toDouble();
    final lon = (raw['lon'] as num?)?.toDouble();
    if (lat == null || lon == null) return null;
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    return SharedPos(
      lat: lat,
      lon: lon,
      acc: (raw['acc'] as num?)?.toDouble(),
      heading: (raw['heading'] as num?)?.toDouble(),
      speed: (raw['speed'] as num?)?.toDouble(),
      ts: (raw['ts'] as num?)?.toInt() ?? 0,
      name: raw['name']?.toString() ?? '',
    );
  }
}

class LocShareService {
  LocShareService._();
  static final LocShareService instance = LocShareService._();

  static const int port = 8787;

  HttpServer? _server;
  Timer? _sendTimer;
  String? _sendHost;
  SharedPos? Function()? _posProvider;

  bool get receiving => _server != null;
  bool get sending => _sendTimer != null;
  String? get sendHost => _sendHost;
  String lastStatus = '';
  DateTime? lastOkAt;
  SharedPos? lastReceived;

  void Function(SharedPos pos)? onRemotePos;

  /// 本机局域网 IPv4 列表（接收端展示给发送端填）。
  static Future<List<String>> localIps() async {
    final out = <String>[];
    try {
      final ifs = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      for (final i in ifs) {
        for (final a in i.addresses) {
          if (!a.isLoopback) out.add(a.address);
        }
      }
    } catch (_) {}
    return out;
  }

  Future<bool> startReceiver() async {
    if (_server != null) return true;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    } catch (e) {
      lastStatus = '接收启动失败：$e';
      return false;
    }
    lastStatus = '等待手机发送定位…';
    _server!.listen((req) async {
      try {
        if (req.method == 'GET' && req.uri.path == '/ping') {
          req.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'app': 'ovimap', 'ok': true}));
          await req.response.close();
          return;
        }
        if (req.method == 'POST' && req.uri.path == '/pos') {
          final body = await utf8.decoder.bind(req).join();
          final pos = SharedPos.fromJson(jsonDecode(body));
          if (pos != null) {
            lastReceived = pos;
            lastOkAt = DateTime.now();
            lastStatus =
                '已收到${pos.name.isEmpty ? '手机' : pos.name}定位 ${lastOkAt!.hour.toString().padLeft(2, '0')}:${lastOkAt!.minute.toString().padLeft(2, '0')}:${lastOkAt!.second.toString().padLeft(2, '0')}';
            onRemotePos?.call(pos);
          }
          req.response.statusCode = pos == null ? 400 : 200;
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      } catch (_) {
        try {
          req.response.statusCode = 500;
          await req.response.close();
        } catch (_) {}
      }
    });
    return true;
  }

  Future<void> stopReceiver() async {
    await _server?.close(force: true);
    _server = null;
    lastStatus = '';
  }

  /// 开始发送：[provider] 每次调用返回当前定位（无定位返回 null 跳过）。
  void startSender(String host, SharedPos? Function() provider) {
    stopSender();
    _sendHost = host.trim();
    _posProvider = provider;
    lastStatus = '正在向 $_sendHost 发送定位…';
    _sendOnce();
    _sendTimer = Timer.periodic(const Duration(seconds: 2), (_) => _sendOnce());
  }

  void stopSender() {
    _sendTimer?.cancel();
    _sendTimer = null;
    if (!receiving) lastStatus = '';
  }

  Future<void> _sendOnce() async {
    final host = _sendHost;
    final pos = _posProvider?.call();
    if (host == null || host.isEmpty) return;
    if (pos == null) {
      lastStatus = '等待 GPS 定位…';
      return;
    }
    try {
      final r = await http
          .post(Uri.parse('http://$host:$port/pos'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(pos.toJson()))
          .timeout(const Duration(seconds: 3));
      if (r.statusCode == 200) {
        lastOkAt = DateTime.now();
        lastStatus = '发送中 → $host（每2秒）';
      } else {
        lastStatus = '对方返回 ${r.statusCode}，检查接收端是否已开启';
      }
    } catch (_) {
      lastStatus = '连不上 $host：确认同一 Wi-Fi/热点、接收端已开启、IP 填对';
    }
  }
}
