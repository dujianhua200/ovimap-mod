// PlatformCaps 单测（零网络）：验证「平台能力探测」单点收口契约。
//
// 关键：flutter_compass 无 Windows 实现，hasCompass=false 必须成立，
// 否则会抛 MissingPluginException。这里用「与 Platform.isAndroid/isIOS 等值」
// 的表达方式断言契约，保证在任何宿主平台上都有意义。
import 'dart:io' show Platform;

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/services/platform_caps.dart';

void main() {
  test('isDesktop = Windows/Linux/macOS 之一', () {
    final expected =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    expect(PlatformCaps.isDesktop, expected);
  });

  test('hasCompass 仅 Android/iOS（Windows 必须为 false，避免 compass 插件崩溃）', () {
    final expected = Platform.isAndroid || Platform.isIOS;
    expect(PlatformCaps.hasCompass, expected);
    if (Platform.isWindows) {
      expect(PlatformCaps.hasCompass, isFalse);
    }
  });

  test('hasCamera 仅 Android/iOS（桌面降级为选文件）', () {
    final expected = Platform.isAndroid || Platform.isIOS;
    expect(PlatformCaps.hasCamera, expected);
  });

  test('hasGps = Android/iOS/macOS（CoreLocation）；Windows/Linux 不开', () {
    // 2026-12-12 用户指出 Mac 版定位不能用而 Apple 地图可以：macOS 有
    // CoreLocation Wi-Fi 定位，此前桌面端整段关死是 bug 不是能力缺失。
    final expected =
        Platform.isAndroid || Platform.isIOS || Platform.isMacOS;
    expect(PlatformCaps.hasGps, expected);
    if (Platform.isWindows || Platform.isLinux) {
      expect(PlatformCaps.hasGps, isFalse);
    }
    if (Platform.isMacOS) {
      expect(PlatformCaps.hasGps, isTrue);
    }
  });

  test('supportsFileSaveDialog = Windows/macOS（Linux 依赖 zenity 等外部程序，不开）', () {
    final expected = Platform.isWindows || Platform.isMacOS;
    expect(PlatformCaps.supportsFileSaveDialog, expected);
    if (Platform.isMacOS) {
      expect(PlatformCaps.supportsFileSaveDialog, isTrue,
          reason: 'macOS 走原生 NSSavePanel，导出必须能弹「另存为」');
    }
    if (Platform.isLinux) {
      expect(PlatformCaps.supportsFileSaveDialog, isFalse);
    }
  });

  test('桌面宿主无罗盘、无相机；macOS 有定位、Linux 无', () {
    if (Platform.isMacOS || Platform.isLinux) {
      expect(PlatformCaps.hasCompass, isFalse);
      expect(PlatformCaps.hasCamera, isFalse);
      expect(PlatformCaps.hasGps, Platform.isMacOS);
      expect(PlatformCaps.isDesktop, isTrue);
    }
  });
}
