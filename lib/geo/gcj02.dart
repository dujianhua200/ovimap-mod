import 'geo_convert.dart';

/// GCJ-02（火星坐标，国测局加密）↔ WGS-84（GPS 原始坐标）转换。
///
/// 背景（第十九批实测结论）：天地图 v2/search 的 POI 检索数据实际是 GCJ-02
/// 火星坐标（信阳地区偏移约 300~600 米），与天地图 CGCS2000 ≈ WGS-84 的
/// 瓦片不同系——这就是"地名跑到矢量图外"的根因。
///
/// 本类是 [GeoConvert] 的门面（v3.54 收敛）：仓库原有两份 GCJ-02 标准算法
/// 实现（本文件与 `geo_convert.dart`，正向多项式逐字相同、逆变换迭代
/// 次数不同：本文件 2 次、GeoConvert 至多 10 次收敛到 1e-7°），现统一
/// 委托 GeoConvert，逆变换精度只升不降（厘米级）。API 保持不变，
/// 天地图/高德检索出口与既有测试无需改动。
class Gcj02Converter {
  Gcj02Converter._();

  /// 判断是否在中国境外（境外不做 GCJ 偏移，原样返回）。
  static bool outOfChina(double lat, double lon) =>
      lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271;

  /// WGS-84 → GCJ-02（正向加密）。返回 `[lat, lon]`；中国境外原样返回。
  static List<double> wgs84ToGcj02(double lat, double lon) =>
      GeoConvert.wgs84ToGcj02(lat, lon);

  /// GCJ-02 → WGS-84（迭代逆变换，厘米级）。返回 `[lat, lon]`；境外原样返回。
  static List<double> gcj02ToWgs84(double lat, double lon) =>
      GeoConvert.gcj02ToWgs84(lat, lon);
}
