/// 同步协议共享常量（与主线 ovimap `lib/sync/sync_protocol.dart` 对齐）。
///
/// 本仓库只取 CadCraft 桥接端点路径；服务端与 Phase 2 实时同步常量
/// 在主线仓库，本仓库不复制（纯客户端）。
library;

/// CadCraft 桥接端点（`docs/cadcraft-link.md` §7.3）：
/// `PUT/GET /project/:id/cadcraft`，与现有端点同鉴权、同信封、同 `baseRev`。
String cadcraftPath(String cid) => '/project/$cid/cadcraft';
