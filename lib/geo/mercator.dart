import 'dart:math' as math;

/// 球面横轴墨卡托投影（OVIMAP_SPHERICAL_TM），见 `docs/cadcraft-link.md` §3。
///
/// 参数（固定，不可协商）：R = 6378137，k0 = 1，false easting/northing = 0，
/// 中央子午线 λ₀ = 工程中心经度，原点 φ₀ = 工程中心纬度，原点 = 工程中心。
/// 输入/输出经纬度均为 **WGS-84**（ovimap 存储一律 WGS-84）。
///
/// 正/逆算使用**同一组**公式（文档 §3.2/§3.3），往返误差仅为浮点舍入。
///
/// 使用边界（文档 §3.5，必须告知实现方与用户）：
/// - 这是**球面模型** vs WGS84 椭球真值的模型偏差：50 km 处最大约 195.85 m
///   （正南），典型杆路工程（半径 ≤2 km）最大约 7.8 m；
/// - CAD 平面坐标是**局部工程坐标**，不是大地测量坐标。不得把 CAD 的 x/y
///   当作 UTM / 高斯-克吕格坐标使用，不得与第三方测量成果直接拼图；
/// - CAD 里的距离只能作示意，竣工量测以 ovimap 原始 WGS84 + 大地线距离为准，
///   CAD 不作为结算依据。
class SphericalMercator {
  SphericalMercator._();

  /// 球半径（米，WGS84 长半轴数值，但按球面使用）。
  static const double radius = 6378137.0;

  /// 正算（WGS-84 → CAD 米，文档 §3.2）：
  /// B = cos(φ)·sin(Δλ)；x = R·atanh(B)；y = R·(atan2(sin φ, cos φ·cos Δλ) − φ₀)。
  /// 返回 `[x, y]`（米，x 向东，y 向北，工程中心为 (0, 0)）。
  static List<double> forward(
    double lat,
    double lon, {
    required double originLat,
    required double originLon,
    double k0 = 1.0,
    double radius = radius,
  }) {
    final phi = lat * math.pi / 180;
    final dLambda = (lon - originLon) * math.pi / 180;
    final phi0 = originLat * math.pi / 180;
    final b = math.cos(phi) * math.sin(dLambda);
    final x = radius * k0 * _atanh(b);
    final y = radius *
        k0 *
        (math.atan2(math.sin(phi), math.cos(phi) * math.cos(dLambda)) - phi0);
    return [x, y];
  }

  /// 逆算（CAD 米 → WGS-84，文档 §3.3）：
  /// φ' = y/R + φ₀；B = tanh(x/R)；D = √(1−B²)；
  /// φ = asin(sin φ'·D)；Δλ = atan2(B, cos φ'·D)；λ = λ₀ + Δλ。
  /// 返回 `[lat, lon]`（度）。
  static List<double> inverse(
    double x,
    double y, {
    required double originLat,
    required double originLon,
    double k0 = 1.0,
    double radius = radius,
  }) {
    final phiPrime = y / (radius * k0) + originLat * math.pi / 180;
    final b = _tanh(x / (radius * k0));
    final d = math.sqrt(1 - b * b);
    final lat =
        math.asin(math.sin(phiPrime) * d) * 180 / math.pi;
    final dLambda =
        math.atan2(b, math.cos(phiPrime) * d) * 180 / math.pi;
    return [lat, originLon + dLambda];
  }

  static double _atanh(double v) => 0.5 * math.log((1 + v) / (1 - v));
  static double _tanh(double v) {
    final e = math.exp(2 * v);
    return (e - 1) / (e + 1);
  }
}
