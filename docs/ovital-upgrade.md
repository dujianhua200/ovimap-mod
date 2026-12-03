# 奥维式升级路线（ovimap-mod）

> 2026-12-03 用户拍板：按「借奥维的外业数据管理，不拼通用 GIS」的思路升级。
> ovimap 的立身之本是通信专业成图（打点→杆路→拓扑/配线→DXF→工程量→CadCraft），
> 奥维值得借的是收藏夹/图层/轨迹/附件这类外业效率件。

## 版本路线

| 版本 | 内容 | 状态 |
|---|---|---|
| v3.55.0 | Phase 1：业务图层显隐开关 + 回收站 + 移动端拖拽移动 | 进行中 |
| v3.56.0 | Phase 2：轨迹转杆路（recordPts 抽稀/吸附/转点链）+ 巡检偏离标红 | 待做 |
| v3.57.0 | Phase 3：标签表单（杆高/拉线/接头盒/芯数占用等通信字段）+ 附件进照片册/工程量 | 待做 |
| 后续 | 离线包管理器、自定义地图配准、框选批量编辑增强、纵断面 | 待排 |

## v3.55.0 设计

### 1. 业务图层显隐开关
- AppState 新增 4 个持久化开关（默认开）：`layerSegLines`（杆路连线）、
  `layerTopoLines`（拓扑连线）、`layerSegTexts`（段距离文字）、
  `layerLabelTexts`（标记名称文字）。
- 渲染门控点：`map_canvas.dart` 的 polylines 构建、SegTextPainter、
  addFor 的 skipName。只影响屏幕渲染，**不影响 DXF 导出**（出图有独立规范）。
- 入口：「图源 / 图层」面板（source_panel）新增「业务图层」段，4 个 Switch。
  移动端 home_page 的「图层/图源」按钮与桌面端共用同一面板。

### 2. 回收站
- store 层：`trashCollection` 把索引条目移入 `trash.json`、内容文件改名
  `trash_collection_<cid>.json`；`listTrash` / `restoreCollection` /
  `purgeCollection`（彻底删除）。
- 用户主动删除（AppState.deleteCollection）改走回收站；同步器应用远端删除
  （sync_controller 调 store.deleteCollection）保持硬删不变——服务端已软删。
- UI：移动端收藏抽屉 + 桌面左面板各加「回收站」入口，共用
  `trash_dialog.dart`（恢复 / 彻底删除，彻底删除二次确认）。

### 3. 移动端拖拽移动
- 收藏抽屉条目加 LongPressDraggable<CollectionMeta>（长按拖起，浮起名称牌）；
  文件夹 chips（含根目录）加 DragTarget，悬停高亮，松手调
  `store.moveCollection` + 刷新 + toast。
- 桌面端已有拖拽（left_panel），本次不改。

## 验收标准
- 全量测试通过（含新增 v355 用例：回收站往返、图层开关持久化）。
- analyze 0 error / 0 warning。
- 真机：图层开关即时生效；删工程进回收站可恢复；手机长按拖工程到文件夹成功。
