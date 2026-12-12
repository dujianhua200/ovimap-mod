import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../services/loc.dart';
import '../services/loc_share.dart';
import '../state/app_state.dart';
import 'design_tokens.dart';
import 'dialogs.dart';

/// 手机定位共享对话框（v3.58.0）：发送端（手机/iPad）与接收端（Mac/iPad）。
///
/// 用法：手机开热点、Mac/iPad 连上（或同一 Wi-Fi）→ 接收端开启接收，
/// 把显示的 IP 填到发送端 → 开始共享，接收端地图实时跟随手机位置+方向。
Future<void> showLocShareDialog(BuildContext context, AppState st) async {
  final svc = LocShareService.instance;
  final hostCtl =
      TextEditingController(text: st.prefs.getString('locShareHost') ?? '');
  var ips = <String>[];
  await showDarkDialog(
    context,
    title: '手机定位共享',
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        if (ips.isEmpty) {
          LocShareService.localIps().then((v) {
            ips = v;
            if (ctx.mounted) setSt(() {});
          });
        }
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                  '手机开热点、Mac/iPad 连上（或同一 Wi-Fi）。接收端先开启接收，'
                  '把本机 IP 填到手机发送端，地图即实时跟随手机位置和方向。',
                  style:
                      TextStyle(color: kTextSub, fontSize: 11, height: 1.5)),
              const SizedBox(height: 12),
              const Text('接收手机定位（Mac / iPad 看大图）',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(height: 4),
              Text(
                  ips.isEmpty
                      ? '本机 IP：获取中…'
                      : '本机 IP：${ips.join(' / ')}（填到手机上）',
                  style: const TextStyle(color: kAccent, fontSize: 12)),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(
                  child: _btn(svc.receiving ? '停止接收' : '开启接收',
                      svc.receiving, () async {
                    if (svc.receiving) {
                      await svc.stopReceiver();
                    } else {
                      final ok = await svc.startReceiver();
                      if (!ok && ctx.mounted) toast(ctx, svc.lastStatus);
                    }
                    if (ctx.mounted) setSt(() {});
                  }),
                ),
              ]),
              const SizedBox(height: 14),
              const Text('共享我的定位（手机 / iPad 发送）',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              const SizedBox(height: 6),
              TextField(
                controller: hostCtl,
                keyboardType: TextInputType.number,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('接收端 IP（如 172.20.10.2）'),
              ),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(
                  child: _btn(svc.sending ? '停止共享' : '开始共享', svc.sending,
                      () async {
                    if (svc.sending) {
                      svc.stopSender();
                    } else {
                      final host = hostCtl.text.trim();
                      if (host.isEmpty) {
                        toast(ctx, '先填接收端 IP');
                        return;
                      }
                      await st.prefs.setString('locShareHost', host);
                      final granted =
                          await LocService.instance.ensureGranted();
                      if (!granted) {
                        if (ctx.mounted) toast(ctx, '定位权限未开启');
                        return;
                      }
                      LocService.instance.start();
                      svc.startSender(host, () {
                        final p = LocService.instance.lastPos;
                        if (p == null) return null;
                        return SharedPos(
                          lat: p.latitude,
                          lon: p.longitude,
                          acc: p.accuracy,
                          heading: LocService.instance.hasBearing
                              ? LocService.instance.bearing
                              : (p.heading >= 0 ? p.heading : null),
                          speed: p.speed >= 0 ? p.speed : null,
                          ts: DateTime.now().millisecondsSinceEpoch,
                          name: Platform.isIOS
                              ? 'iPad/iPhone'
                              : Platform.isAndroid
                                  ? '安卓手机'
                                  : 'Mac',
                        );
                      });
                    }
                    if (ctx.mounted) setSt(() {});
                  }),
                ),
              ]),
              if (svc.lastStatus.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(svc.lastStatus,
                    style: const TextStyle(color: kTextSub, fontSize: 11)),
              ],
            ],
          ),
        );
      },
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

Widget _btn(String text, bool active, VoidCallback onTap) {
  return OutlinedButton(
    onPressed: onTap,
    style: OutlinedButton.styleFrom(
      foregroundColor: active ? Colors.black : kTextMain,
      backgroundColor: active ? kAccent : TokC.field,
      side: BorderSide.none,
    ),
    child: Text(text, style: const TextStyle(fontSize: 13)),
  );
}
