# 滑洲云图 ovimap

[![CI](https://github.com/dujianhua200/ovimap-mod/actions/workflows/ci.yml/badge.svg)](https://github.com/dujianhua200/ovimap-mod/actions/workflows/ci.yml)
[![Android](https://github.com/dujianhua200/ovimap-mod/actions/workflows/build-android.yml/badge.svg)](https://github.com/dujianhua200/ovimap-mod/actions/workflows/build-android.yml)
[![Desktop](https://github.com/dujianhua200/ovimap-mod/actions/workflows/build-desktop.yml/badge.svg)](https://github.com/dujianhua200/ovimap-mod/actions/workflows/build-desktop.yml)
[![Release](https://img.shields.io/github/v/release/dujianhua200/ovimap-mod)](https://github.com/dujianhua200/ovimap-mod/releases)

通信线路工程勘察设计与竣工测量工具：现场打点 → 自动连杆路算距离 → 一键导出 DXF 出图。
当前版本 **v3.62.0**，四平台同一套代码（Flutter）：安卓手机、iPad/iPhone、Mac、Windows。

## 下载

正式版在仓库 **Releases** 页：<https://github.com/dujianhua200/ovimap-mod/releases> → 选最新版本 → Assets 下载对应平台包：

| 平台 | 文件 | 安装说明 |
|---|---|---|
| 安卓 | `ovimap-android-<版本>.apk` | 直接覆盖安装，数据保留（同签名） |
| iPad/iPhone | `ovimap-ios-<版本>.ipa` | 未签名包，用 Sideloadly/AltStore 以免费 Apple ID 侧载；部署目标 iOS 15，2018 款 iPad 可装；免费签名 7 天续签，过期**不要卸载**，重签即可恢复数据 |
| Mac | `ovimap-macos-universal-<版本>.zip` | 解压替换旧 .app；自签证书签名，本机钥匙串信任一次后下载免敲 `xattr` |
| Windows | `ovimap-windows-x64-<版本>.zip` | 解压覆盖或换目录均可，数据在应用数据目录不受影响 |

测试包（未发版的构建）在仓库 → Actions → 对应工作流（安卓选「Android 打包」，其余选「桌面端构建」）→ 最新运行记录 → 页面底部 Artifacts。

## 功能一览

- **自动杆路**：点方向终点，中间杆按自定义距离范围（如 40~70 米）随机补齐，每段绝不超过设定最大值；标签限定 `gl00311111111`（原有水泥杆）与原有人井，转角杆自动带拉线。杆子编号（GK 前缀）全平台总开关、默认关。
- **随意布杆**：沿手画折线或两点直线，按距离范围随机分割成杆路；GPS 轨迹也可一键转为杆路（原轨迹保留）。
- **竣工逐点弹窗**：竣工模式每落一点自动弹窗改实测距离（地图点击不准），保存后再点下一点；支持敷设前缀（埋/管/吊/架…）。
- **手机定位共享**：局域网直连，手机每 2 秒把 GPS 位置+方向发给 Mac/iPad（手机开热点、电脑连上即可，不依赖服务器）；iPad 既可接收也可发送。入口：手机/iPad 右侧「共享」按钮、桌面工具栏。
- **云同步（可选）**：自建 Cloudflare Worker + D1 + R2 后端，手机改完自动同步到电脑；冲突三选一、版本历史可恢复。部署见 [docs/DEPLOY-sync.md](docs/DEPLOY-sync.md)，用法与分享见 [docs/sync-and-sharing.md](docs/sync-and-sharing.md)。
- **工程管理**：收藏夹/文件夹、业务图层显隐（杆路连线/拓扑连线/段距离/标记名称，仅屏幕不影响出图）、回收站软删除可恢复、打开收藏覆盖草稿前三选确认。
- **标签表单+附件**：杆高、拉线、接头盒、箱体端口、照片与附件元数据；工程量清单（BoQ）按杆高自动分列。
- **数据防丢五层**：实时草稿、原子写（先写临时文件再改名）、草稿与索引双份备份自动恢复、每日自动备份保留 7 天、回收站。撤销只撤销上一步操作（自动杆路每点一次方向算一步）。
- **发送到 CadCraft**：GeoJSON + DXF 双文件一次分享/发送。
- **底图与导出**：联网底图（OSM/Esri/天地图官方 Key）+ 内置底图双源去重；导出 DXF（路由图+配线图）、GeoJSON、KML、CSV 工程量/材料统计、照片册、.ovimap 工程文件；导出成功直接弹系统分享面板选共享对象/应用，绝不静默无反应。

## 五分钟上手

1. **新建工程**：打开 App 直接在地图上打点即开始草稿；或从收藏夹新建工程。
2. **布杆**：点「自动杆路」→ 设距离范围（如 40~70）→ 在地图上逐次点方向终点，中间杆自动补齐 → 点「完成」。已有手画线可用「随意布杆」沿线分割。
3. **改距离**：竣工模式下每落一点自动弹窗，填实测距离保存；设计模式点标签可改属性（颜色、杆高、拉线等）。
4. **保存**：草稿实时自动保存；存入收藏夹后成为正式工程，可建文件夹分类，删错进回收站可恢复。
5. **导出**：导出菜单选 DXF（可选比例/道路/图框/字高），生成后弹分享面板，选微信/文件/隔空投送等发出去；电脑端走另存为。

## 同步与分享（简版）

- **自己的手机 ↔ 电脑**：两端填同一个同步服务器地址 + 同一个令牌（手机：⚙设置 →「同步设置（令牌 / 服务器 / 设备名）」；桌面：菜单「同步 → 云同步面板（立即同步 / 设置）」），之后保存后约 30 秒自动上传，另一端自动拉取。
- **别人把数据给我**：对方在收藏菜单「导出工程文件 .ovimap」发文件，我在桌面端用「打开工程文件」（Ctrl+O）或左侧导入区拖入即可；也可共用同一同步服务器（等于共享全部工程，慎用）。详见 [docs/sync-and-sharing.md](docs/sync-and-sharing.md)。

## 本地构建

需要 Flutter（CI 使用 3.47.2）。

```bash
flutter pub get
flutter analyze --no-fatal-infos   # warning 也算问题
flutter test                       # 全量单测
flutter run                        # 当前平台调试运行
flutter build apk --release        # 安卓
flutter build macos --release      # Mac
flutter build windows --release    # Windows
flutter build ios --release --no-codesign   # iOS 未签名 IPA 的 .app
```

## CI 出包

- `ci.yml`：所有分支 push 触发门禁（analyze + 逐文件隔离跑测试）。
- `build-android.yml`（Android 打包）/ `build-desktop.yml`（桌面端构建，含 Windows/macOS，手动触发时可带 iOS 开关）/ `build-ios.yml`（iOS 打包）：打 `v*` tag 或手动 dispatch 时出包；tag 时自动把四平台包挂到对应 Release。
- 签名材料只经 GitHub Secrets 注入（安卓 keystore、macOS 自签证书），不进仓库。
- 铁律：ci.yml 不打 tag、build 工作流不用 paths-ignore、macOS runner 不在 push/PR 触发（10 倍费用）。

## 文档

- [docs/DEPLOY-sync.md](docs/DEPLOY-sync.md)：同步服务器（Cloudflare Worker+D1+R2）部署全步骤
- [docs/sync-and-sharing.md](docs/sync-and-sharing.md)：手机↔电脑远程同步、别人分享数据给我的三种方式
- [docs/global-roadmap.md](docs/global-roadmap.md)：功能路线图
