import 'package:gbk_codec/gbk_codec.dart';

/// GBK 编解码（带一次幂等重试）。
///
/// `gbk_codec` 的全局 codec `gbk_bytes` 是**惰性初始化**的顶层变量，其构造会
/// 构建约两万余项的码表字面量；在极端并行负载（如 `flutter test` 全量并发）
/// 下首次初始化偶发瞬时失败（报
/// `type 'List<dynamic>' is not a subtype of type 'String'`；Dart 惰性初始化
/// 抛出后，下次访问会重新执行初始化）。此处重试一次：**输出字节完全不变**，
/// 不改 DXF/GBK 任何语义；第二次仍抛则原样抛出。
///
/// 全部 GBK 编解码统一走这里，不要直调 `gbk_bytes`（直调点即暴露面：
/// Windows CI run 46908740083 曾因测试直调 encode 首次初始化抛错挂门禁）。
List<int> gbkEncodeBytes(String text) {
  try {
    return gbk_bytes.encode(text);
  } catch (_) {
    return gbk_bytes.encode(text); // 二次访问重新执行惰性初始化
  }
}

/// GBK 解码（带一次幂等重试，理由同 [gbkEncodeBytes]）。
String gbkDecodeBytes(List<int> bytes) {
  try {
    return gbk_bytes.decode(bytes);
  } catch (_) {
    return gbk_bytes.decode(bytes); // 二次访问重新执行惰性初始化
  }
}
