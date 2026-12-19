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

  static double _round(double v, int decimals) {
    final f = math.pow(10, decimals.clamp(0, 3)).toDouble();
    return (v * f).roundToDouble() / f;
  }

  /// 抽一段随机档距：结果 ∈ [minM, maxM] 且小数位 ≤ [decimals]。
  static double draw(double minM, double maxM, int decimals,
      [math.Random? random]) {
    var lo = minM, hi = maxM;
    if (!lo.isFinite || lo <= 0) lo = 40;
    if (!hi.isFinite || hi < lo) hi = lo;
    final r = random ?? math.Random();
    var v = lo + r.nextDouble() * (hi - lo);
    v = _round(v, decimals);
    // 取整后可能越界（如 69.96→70.0 不越界，39.96→40.0 不越界；保险夹回）
    if (v < lo) v = _round(lo, decimals);
    if (v > hi) v = _round(hi, decimals);
    // min 小于取整单位时 draw 不能返回 0（plan 会死循环）
    final unit = 1 / math.pow(10, decimals.clamp(0, 3)).toDouble();
    if (v < unit) v = unit;
    return v;
  }

  /// 把总长 [totalM] 切成随机档距序列：各段 ∈ [minM, maxM]（末段除外，
  /// 见下），和 = totalM。
  ///
  /// 末段口径：剩余 ≤ maxM 时整段收尾；若剩余 < minM 且已有前段，
  /// 并入前一段（前段可略超 maxM），避免出现几米的碎段。
  /// 总长本身 < minM 时只有一段（=总长）。
  static List<double> plan(double totalM, double minM, double maxM,
      int decimals,
      [math.Random? random]) {
    if (!totalM.isFinite || totalM <= 0) return const [];
    var lo = minM, hi = maxM;
    if (!lo.isFinite || lo <= 0) lo = 40;
    if (!hi.isFinite || hi < lo) hi = lo;
    final out = <double>[];
    var remaining = totalM;
    while (remaining > hi) {
      var s = draw(lo, hi, decimals, random);
      // 抽完后剩余若落进 (0, min) 碎段区：把本段缩到 remaining-min，
      // 让末段正好 = min（仍须 ≥ min，否则对半分两段）。
      if (remaining - s < lo && remaining - s > 0) {
        // 向下取整保证末段 ≥ lo；四舍五入会把末段压到 lo 以下再被
        // 合并成超上限的单段（plan(100.6,40,70,0) 曾出 101m 段）。
        final f = math.pow(10, decimals.clamp(0, 3)).toDouble();
        s = remaining - lo >= lo
            ? ((remaining - lo) * f).floorToDouble() / f
            : _round(remaining / 2, decimals);
        if (s < lo) s = lo;
      }
      out.add(s);
      remaining -= s;
    }
    if (remaining > 0) {
      // 末段也按 decimals 取整（与总长的差 < 半个最小单位，落点仍以
      // 终点收尾，显示数值的小数位严格合规）。
      final tail = _round(remaining, decimals);
      if (remaining < lo && out.isNotEmpty) {
        out[out.length - 1] = _round(out.last + remaining, decimals);
      } else if (tail > 0) {
        out.add(tail);
      }
    }
    return out;
  }
}
