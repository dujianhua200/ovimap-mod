import 'sync_api.dart';
import 'sync_models.dart';

/// “发送到 CadCraft”桥接发送结果（`PUT /project/:id/cadcraft`，§7.3）。
sealed class CadcraftBridgeResult {
  const CadcraftBridgeResult();
}

/// 成功：服务端接受，返回桥接 rev。
class CadcraftBridgeOk extends CadcraftBridgeResult {
  final int rev;
  const CadcraftBridgeOk(this.rev);
}

/// 409 冲突：服务端已有更新。调用方须让用户二选一
/// （“滑洲云图优先覆盖”→ 以 `force: true` 再调一次；“取消”→ 保留服务端版本）。
class CadcraftBridgeConflict extends CadcraftBridgeResult {
  final int serverRev;
  final String serverDeviceName;
  final String serverDeviceId;
  const CadcraftBridgeConflict({
    required this.serverRev,
    this.serverDeviceName = '',
    this.serverDeviceId = '',
  });
}

/// 失败（网络 / 401 / 400 / 5xx 等）：中文原因，供 UI 直接展示。
class CadcraftBridgeError extends CadcraftBridgeResult {
  final String message;
  const CadcraftBridgeError(this.message);
}

/// 桥接发送（纯流程，无 UI）：先 `GET` 取当前桥接 rev 作 `baseRev`，
/// 再 `PUT` 写出 GeoJSON 文本。
///
/// - `force: true` 时：遇 409 自动按最新 rev 再试**一次**（至多一次重试）；
///   第二次仍 409 → 返回 [CadcraftBridgeConflict]，由用户裁决。
/// - 401（令牌无效）等异常 → [CadcraftBridgeError]，不抛到 UI。
class CadcraftBridge {
  CadcraftBridge._();

  static Future<CadcraftBridgeResult> send({
    required SyncApi api,
    required String cid,
    required String geojson,
    String? dxfBase64,
    bool force = false,
  }) async {
    try {
      final snap = await api.fetchCadcraft(cid);
      final first = await api.putCadcraft(
        cid,
        baseRev: snap?.rev ?? 0,
        geojson: geojson,
        dxfBase64: dxfBase64,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (first is PutOk) return CadcraftBridgeOk(first.rev);
      if (first is PutConflict) {
        if (!force) {
          return CadcraftBridgeConflict(
            serverRev: first.serverRev,
            serverDeviceName: first.serverDeviceName,
            serverDeviceId: first.serverDeviceId,
          );
        }
        // 覆盖重试：按最新 rev 再 PUT 一次。
        final snap2 = await api.fetchCadcraft(cid);
        final second = await api.putCadcraft(
          cid,
          baseRev: snap2?.rev ?? 0,
          geojson: geojson,
          dxfBase64: dxfBase64,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
        if (second is PutOk) return CadcraftBridgeOk(second.rev);
        if (second is PutConflict) {
          return CadcraftBridgeConflict(
            serverRev: second.serverRev,
            serverDeviceName: second.serverDeviceName,
            serverDeviceId: second.serverDeviceId,
          );
        }
        return const CadcraftBridgeError('发送失败：未知响应');
      }
      return const CadcraftBridgeError('发送失败：未知响应');
    } on SyncApiException catch (e) {
      return CadcraftBridgeError('发送失败：${e.message}');
    } catch (e) {
      return CadcraftBridgeError('发送失败：$e');
    }
  }
}
