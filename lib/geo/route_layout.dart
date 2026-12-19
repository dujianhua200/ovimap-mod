import 'dart:math' as math;

import 'geo_util.dart';

/// 等距自动布杆纯算法（不依赖 Flutter，可单测）。
///
/// 口径：给定起止两点与平均档距，沿两点连线等距落杆；
/// **含起点**，按 [spacingM] 递推，并**含终点**（末段不足一档时以终点收尾），
/// 保证 `杆数 = ceil(总长/spacingM) + 1` 且首=起点、末=终点。
/// 本迭代仅支持直线两点，不支持折线。
class RouteLayout {
  RouteLayout._();

  /// 地球平均半径（米），与 `GeoUtil`/`CsvExporter` 口径一致。
  static const double earthR = 6371000.0;

  static double _rad(double deg) => deg * math.pi / 180.0;

  /// 起点到终点的初始方位角（度，0=正北，顺时针）。
  static double bearingDeg(double la1, double lo1, double la2, double lo2) {
    final phi1 = _rad(la1);
    final phi2 = _rad(la2);
    final dLon = _rad(lo2 - lo1);
    final y = math.sin(dLon) * math.cos(phi2);
    final x = math.cos(phi1) * math.sin(phi2) -
        math.sin(phi1) * math.cos(phi2) * math.cos(dLon);
    final theta = math.atan2(y, x);
    return (theta * 180.0 / math.pi + 360.0) % 360.0;
  }

  /// 从 (lat, lon) 沿方位角 [brgDeg] 前进 [distM] 米后的坐标 → [lat, lon]。
  static List<double> destination(
      double lat, double lon, double brgDeg, double distM) {
    final delta = distM / earthR;
    final theta = _rad(brgDeg);
    final phi1 = _rad(lat);
    final lambda1 = _rad(lon);
    final sinPhi2 = math.sin(phi1) * math.cos(delta) +
        math.cos(phi1) * math.sin(delta) * math.cos(theta);
    final phi2 = math.asin(sinPhi2.clamp(-1.0, 1.0));
    final lambda2 = lambda1 +
        math.atan2(
            math.sin(theta) * math.sin(delta) * math.cos(phi1),
            math.cos(delta) - math.sin(phi1) * sinPhi2);
    final lat2 = phi2 * 180.0 / math.pi;
    final lon2 = (lambda2 * 180.0 / math.pi + 540.0) % 360.0 - 180.0;
    return [lat2, lon2];
  }

  /// 等距布杆：返回 `[[lat, lon], ...]`，长度 = 杆数。
  ///
  /// · 含起点 `[startLat, startLon]`；
  /// · 按 [spacingM] 递推落点；
  /// · [includeEnd] 为 true 时以终点 `[endLat, endLon]` 收尾（末段不足一档也补齐），
  ///   杆数 = `ceil(总长/spacingM) + 1`；为 false 时仅含间距内的落点
  ///   （不含终点），杆数 = `ceil(总长/spacingM)`。
  /// · 起止重合（总长为 0）时返回起点单点。
  static List<List<double>> autoPoles({
    required double startLat,
    required double startLon,
    required double endLat,
    required double endLon,
    required double spacingM,
    bool includeEnd = true,
  }) {
    // 防御 NaN / Infinity / 非正档距：统一兜底为默认 50m（避免 NaN.ceil() 抛异常）。
    if (!spacingM.isFinite || spacingM <= 0) spacingM = 50.0;
    final total = haversineM(startLat, startLon, endLat, endLon);
    if (total < 1e-6) {
      return [
        [startLat, startLon]
      ];
    }
    final intervals = (total / spacingM).ceil();
    final count = includeEnd ? intervals + 1 : intervals;
    if (count <= 0) {
      return [
        [startLat, startLon]
      ];
    }
    final bearing = bearingDeg(startLat, startLon, endLat, endLon);
    final out = <List<double>>[];
    for (var i = 0; i < count; i++) {
      // 末点（或超出总长）直接落在终点，保证首=起点、末=终点。
      if (i == count - 1 && includeEnd) {
        out.add([endLat, endLon]);
        break;
      }
      final d = i * spacingM;
      if (d >= total) {
        out.add([endLat, endLon]);
      } else {
        out.add(destination(startLat, startLon, bearing, d));
      }
    }
    return out;
  }

  /// 随意布杆（直线两点）：档距在 [minM, maxM] 内随机、按 [decimals]
  /// 位小数取整。返回 (落点坐标, 每段档距)，落点含起止点，
  /// 档距长度 = 落点数-1，末段口径见 [PoleSpacing.plan]。
  static (List<List<double>>, List<double>) autoPolesRandom({
    required double startLat,
    required double startLon,
    required double endLat,
    required double endLon,
    required double minM,
    required double maxM,
    int decimals = 0,
    math.Random? random,
  }) {
    final total = haversineM(startLat, startLon, endLat, endLon);
    if (total < 1e-6) {
      return (
        [
          [startLat, startLon]
        ],
        const []
      );
    }
    final spacings = PoleSpacing.plan(total, minM, maxM, decimals, random);
    final bearing = bearingDeg(startLat, startLon, endLat, endLon);
    final pts = <List<double>>[
      [startLat, startLon]
    ];
    var acc = 0.0;
    for (var i = 0; i < spacings.length; i++) {
      acc += spacings[i];
      pts.add(i == spacings.length - 1
          ? [endLat, endLon]
          : destination(startLat, startLon, bearing, acc));
    }
    return (pts, spacings);
  }

  /// 两点大圆距离（米）：委托 [GeoUtil.haversine]（唯一实现，口径一致）。
  static double haversineM(double la1, double lo1, double la2, double lo2) =>
      GeoUtil.haversine(la1, lo1, la2, lo2);
}

/// 随意布杆档距规划（v3.57.1）：每段档距在 [minM, maxM] 内随机取，
/// 按 [decimals] 位小数取整（0=整数米）。纯算法，可单测（注入 Random）。
class PoleSpacing {
  PoleSpacing._();

  /// 抽一段随机档距：结果 ∈ [minM, maxM] 且小数位 ≤ [decimals]。
  ///
  /// 在取整单位的整数格上抽：下限向上取整、上限向下取整，
  /// 保证取整后不越界（旧实现 `_round(hi)` 在 hi=69.6、decimals=0
  /// 时会返回 70 > max）。区间窄于一个取整单位时优先不超 max。
  static double draw(double minM, double maxM, int decimals,
      [math.Random? random]) {
    var lo = minM, hi = maxM;
    if (!lo.isFinite || lo <= 0) lo = 40;
    if (!hi.isFinite || hi < lo) hi = lo;
    final f = math.pow(10, decimals.clamp(0, 3)).toDouble();
    final loU = (lo * f - 1e-9).ceil();
    final hiU = (hi * f + 1e-9).floor();
    if (hiU < 1) return 1 / f; // max 小于取整单位：不能返回 0
    final r = random ?? math.Random();
    if (loU > hiU) return hiU / f;
    final span = hiU - loU + 1;
    final pick = span > 1 << 30
        ? (r.nextDouble() * span).floor()
        : r.nextInt(span);
    return (loU + pick) / f;
  }

  /// 把总长 [totalM] 切成随机档距序列：**任何一段都不超 [maxM]**，
  /// 和 ≈ totalM（差 < 一个取整单位，且和 ≥ totalM，见下）。
  ///
  /// 算法（整数取整单位上规划，避免浮点取整越界）：
  /// · 段数 n = ceil(total / max)，这是不超 max 的最少段数；
  /// · 若 n 段能同时满足 ≥min（n*min ≤ total），逐段在可行区间
  ///   `[max(min, 剩余-(k-1)*max), min(max, 剩余-(k-1)*min)]` 内随机，
  ///   保证剩余段数既装得下（不超 max）又不跌破 min；
  /// · 若不可行（如总长 ∈ (max, 2min)，或 min/max 太接近），
  ///   n 段均分：每段可小于 min，但绝不超 max。
  ///   旧实现把 <min 的末段并入前段，40~70 设置下会出现 75~85m 段。
  /// · 总长 < min 时只有一段（=总长向上取整到取整单位）。
  ///
  /// 总长向上取整（和 ≥ totalM）：落点时末段实际几何长度只会
  /// ≤ 规划值，不会因取整差把末段顶过 max。
  static List<double> plan(double totalM, double minM, double maxM,
      int decimals,
      [math.Random? random]) {
    if (!totalM.isFinite || totalM <= 0) return const [];
    var lo = minM, hi = maxM;
    if (!lo.isFinite || lo <= 0) lo = 40;
    if (!hi.isFinite || hi < lo) hi = lo;
    final f = math.pow(10, decimals.clamp(0, 3)).toDouble();
    final loU = (lo * f - 1e-9).ceil();
    final hiU = (hi * f + 1e-9).floor();
    if (hiU < 1) {
      // max 小于取整单位：无法同时满足小数位与不超 max，
      // 优先不超 max，均分且不取整。
      final n = math.max(1, (totalM / hi).ceil());
      return List.filled(n, totalM / n);
    }
    final totalU = math.max(1, (totalM * f - 1e-9).ceil());
    final n = (totalU + hiU - 1) ~/ hiU;
    final feasibleMin = n * loU <= totalU;
    final r = random ?? math.Random();
    final out = <double>[];
    var remaining = totalU;
    for (var i = 0; i < n - 1; i++) {
      final k = n - i; // 含本段的剩余段数
      final int s;
      if (feasibleMin) {
        final low = math.max(loU, remaining - (k - 1) * hiU);
        final high = math.min(hiU, remaining - (k - 1) * loU);
        // low ≤ high 由可行性不变量保证（remaining ∈ [k*loU, k*hiU]）
        final span = high - low + 1;
        s = span > 1 << 30
            ? low + (r.nextDouble() * span).floor()
            : low + r.nextInt(span);
      } else {
        // 均分：取剩余均值（向下取整防超 max，且保证剩余装得下）
        s = math.min(hiU, math.max(1, remaining ~/ k));
      }
      out.add(s / f);
      remaining -= s;
    }
    out.add(remaining / f);
    return out;
  }
}
