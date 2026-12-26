import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'models/label_type.dart';
import 'export/bundled_basemap.dart';
import 'export/overpass.dart';
import 'services/platform_caps.dart';
import 'state/app_state.dart';
import 'symbols/symbol_catalog.dart';
import 'symbols/symbol_library_store.dart';
import 'sync/sync_controller.dart';
import 'ui/desktop/workspace_page.dart';
import 'ui/home_page.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();

  // **后台预热 Overpass 可达性**（v3.30 导出提速）。
  //
  // 导出时要判断"能不能联网取底图"，这个探测在断网时会等 1~2 秒
  // （DNS/连接超时）。放在这里异步跑，用户第一次导出时结果已就绪，
  // 不再白等。不 await，不阻塞启动。
  unawaited(OverpassClient.warmUpProbe(OverpassEndpoints.builtin()));
  // 移动端保持竖屏；桌面端（Windows / macOS / Linux）**不加方向约束**，
  // 允许 1024×680 起的任意窗口尺寸 —— 桌面三栏壳在竖屏锁下会被压成一团。
  //
  // 判据用 [PlatformCaps.isDesktop] 而非 `Platform.isWindows`：
  // 后者会把 macOS 判成"移动端"，正是此前 macOS 包跑移动竖屏壳、
  // 界面变形且滚轮缩放失效的根因。
  if (!PlatformCaps.isDesktop) {
    // 平板（iPad/安卓平板，短边≥600dp）四向旋转，横屏专业适配；
    // 手机保持竖屏（现场单手操作）。此前全移动端锁竖屏，iPad 横不过来。
    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    final shortest =
        view.physicalSize.shortestSide / view.devicePixelRatio;
    SystemChrome.setPreferredOrientations(shortest >= 600
        ? DeviceOrientation.values
        : const [
            DeviceOrientation.portraitUp,
            DeviceOrientation.portraitDown,
          ]);
  }
  // 图例库（assets/dxf/lispblock.dxf）灌进符号表：启动即装，不等 UI。
  unawaited(_bootstrapSymbolCatalog());
  // 启用内置兜底底图（信阳矢量，随包 21MB）：现场没信号时 Overpass/高德
  // 抓不到数据，出图就是空白背景。这里只打开开关，真正的 21MB 解压
  // 是**惰性**的（首次需要兜底时才加载），不拖慢启动。
  BundledBasemap.enabled = true;
  runApp(OviMapApp(startupProjectPath: startupProjectFromArgs(args)));
}

/// 装载随包图例库（`assets/dxf/lispblock.dxf`）到 [LabelType]。
///
/// **启动即装**、不 await：解析约 40ms，装完 notify 即可，不阻塞首帧；
/// 失败（资源缺失 / 解析异常）只静默回退到预置 16 种符号——绝不因为
/// "图例库文件坏了"就起不来。
Future<void> _bootstrapSymbolCatalog() async {
  try {
    final cat = await SymbolCatalog.ensureLoaded();
    LabelType.installCatalog(cat);
    // 用户层：批量删除的隐藏集 + 导入符号（重启保留）。
    await SymbolLibraryStore.loadAll();
  } catch (_) {
    // 静默回退：预置符号始终可用。
  }
}

/// 从启动参数里解析 `.ovimap` 工程文件路径（T22 文件关联：`ovimap.exe "xxx.ovimap"`）。
///
/// Windows 的 runner 已把命令行参数经 `set_dart_entrypoint_arguments` 传入 Dart；
/// 这里只挑出第一个以 `.ovimap` 结尾的参数（去掉可能的包裹引号）。无则返回空串。
String startupProjectFromArgs(List<String> args) {
  for (final raw in args) {
    var a = raw.trim();
    if (a.length >= 2 && a.startsWith('"') && a.endsWith('"')) {
      a = a.substring(1, a.length - 1).trim();
    }
    if (a.toLowerCase().endsWith('.ovimap')) return a;
  }
  return '';
}

class OviMapApp extends StatelessWidget {
  const OviMapApp({super.key, this.startupProjectPath = ''});

  /// 启动时自动导入并打开的 `.ovimap` 工程文件路径（空串表示无）。
  final String startupProjectPath;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>(
          create: (_) => AppState(startupProjectPath: startupProjectPath)..init(),
        ),
        // 云同步编排器（T15/T16）：单个 `SYNC_TOKEN` 单用户多设备，不做账号体系。
        // 与 AppState 通过回调接线（`AppState.attachSyncController`），避免循环依赖。
        //
        // ⚠️ `lazy: false` 必须！移动端 `HomePage` 启动时不读 `SyncController`
        // （同步 UI 仅在抽屉/设置里），若用默认惰性，`create` 不触发 → `start()`
        // 与 `attachSyncController` 都不会跑，导致「已配置设备冷启动不自动同步」。
        // 桌面端 `WorkspacePage` 于 build 中 watch 会触发，但显式 `lazy: false`
        // 让两端一致地在启动即起同步。
        ChangeNotifierProvider<SyncController>(
          lazy: false,
          create: (ctx) {
            final st = ctx.read<AppState>();
            final sc = SyncController(store: st.store);
            st.attachSyncController(sc);
            // 启动同步（异步，不阻塞首帧；未配置令牌时静默保持本地模式）。
            scheduleMicrotask(sc.start);
            return sc;
          },
        ),
      ],
      child: MaterialApp(
        title: '滑洲云图',
        debugShowCheckedModeBanner: false,
        // 浅色主题（用户指定白底，与 TokC 令牌同源同值）。
        // brightness 决定 Material 组件（chips / 弹出菜单 / 对话框）的默认墨色，
        // 必须与 TokC 的浅色面板一致，否则会出现"面板白、控件黑"的混搭。
        theme: ThemeData(
          useMaterial3: false,
          brightness: Brightness.light,
          scaffoldBackgroundColor: const Color(0xFFF2F4F6),
          colorScheme: const ColorScheme.light(
            primary: Color(0xFF0288D1),
            secondary: Color(0xFF2E7D32),
          ),
        ),
        // 平台分支（架构文档 §3.1）：桌面（Windows / macOS / Linux）→ 桌面三栏壳；
        // 移动（Android / iOS）→ 移动竖屏壳。
        // 唯一顶层平台判断点；业务代码内平台能力一律走 PlatformCaps。
        home: PlatformCaps.isDesktop
            ? const WorkspacePage()
            : const HomePage(),
      ),
    );
  }
}
