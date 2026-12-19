import 'dart:math' as math;

import '../models/map_label.dart';
import 'geo_util.dart';
import 'route_layout.dart';

/// 轨迹转杆路（v3.56，自动设计第一步）：把现场走出来的 GPS 轨迹
/// 一键变成可编辑、可出图的杆路工程。
///
/// 流水线：Douglas-Peucker 抽稀（去 GPS 抖动）→ 沿折线等距重采样
/// （按档距落杆，含首末杆）→ 生成杆点链（同 lineGroupId、序号连续、
/// 段距预填）。纯算法，无 Flutter 依赖，可单测。
///
/// 口径与 [RouteLayout] 一致：杆数 = ceil(总长/档距) + 1，末段不足
/// 一档时以终点收尾。距离用 [GeoUtil.haversine]（唯一实现）。
class TrackToRoute {
  TrackToRoute._();

  /// 折线总长（米）。
  static double polylineLength(List<MapLabel> pts) {
    var sum = 0.0;
    for (var i = 1; i < pts.length; i++) {
      sum += GeoUtil.haversine(
          pts[i - 1].lat, pts[i - 1].lon, pts[i].lat, pts[i].lon);
    }
    return sum;
  }

  /// Douglas-Peucker 抽稀：保留首末点，垂直偏离 ≤ [toleranceM] 的中间点去掉。
  /// 在以首点为原点的局部平面（米）上计算，短距离内精度足够。
  static List<MapLabel> simplify(List<MapLabel> pts, double toleranceM) {
    if (pts.length < 3 || toleranceM <= 0) return List.of(pts);
    final lat0 = pts.first.lat;
    final lon0 = pts.first.lon;
    final cosLat = math.cos(lat0 * math.pi / 180).abs().clamp(0.05, 1.0);
    const mPerDegLat = 111320.0;
    final mPerDegLon = 111320.0 * cosLat;
    List<double> xy(MapLabel p) =>
        [(p.lon - lon0) * mPerDegLon, (p.lat - lat0) * mPerDegLat];
    final coords = [for (final p in pts) xy(p)];

    final keep = List<bool>.filled(pts.length, false);
    keep[0] = keep[pts.length - 1] = true;
    final stack = <(int, int)>[(0, pts.length - 1)];
    while (stack.isNotEmpty) {
      final (a, b) = stack.removeLast();
      if (b - a < 2) continue;
      final pa = coords[a], pb = coords[b];
      final dx = pb[0] - pa[0], dy = pb[1] - pa[1];
      final len = math.sqrt(dx * dx + dy * dy);
      var maxD = 0.0;
      var maxI = -1;
      for (var i = a + 1; i < b; i++) {
        final p = coords[i];
        // 点到**线段**的距离（投影参数钳制到 [0,1]），不是到无限直线的垂距：
        // 投影落在段外时垂距会低估偏离（如折返点贴着延长线），把该保留的
        // 拐点抽掉。
        final double d;
        if (len < 1e-9) {
          d = math.sqrt(
              (p[0] - pa[0]) * (p[0] - pa[0]) + (p[1] - pa[1]) * (p[1] - pa[1]));
        } else {
          final t = (((p[0] - pa[0]) * dx + (p[1] - pa[1]) * dy) /
                  (len * len))
              .clamp(0.0, 1.0);
          final qx = pa[0] + dx * t, qy = pa[1] + dy * t;
          d = math.sqrt((p[0] - qx) * (p[0] - qx) + (p[1] - qy) * (p[1] - qy));
        }
        if (d > maxD) {
          maxD = d;
          maxI = i;
        }
      }
      if (maxI >= 0 && maxD > toleranceM) {
        keep[maxI] = true;
        stack.add((a, maxI));
        stack.add((maxI, b));
      }
    }
    return [for (var i = 0; i < pts.length; i++) if (keep[i]) pts[i]];
  }

  /// 沿折线等距重采样：返回 `[[lat, lon], ...]`，含起点与终点，
  /// 相邻间距 ≈ [spacingM]（末段可短）。插值走大圆（方位角+距离），
  /// 与 [RouteLayout] 同口径。
  static List<List<double>> resample(List<MapLabel> pts, double spacingM) {
    if (pts.isEmpty) return const [];
    if (pts.length == 1) {
      return [
        [pts.first.lat, pts.first.lon]
      ];
    }
    final spacing = spacingM <= 0 ? 50.0 : spacingM;
    final out = <List<double>>[
      [pts.first.lat, pts.first.lon]
    ];
    var carry = 0.0; // 上一段末尾已走过的余量
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1], b = pts[i];
      final segLen = GeoUtil.haversine(a.lat, a.lon, b.lat, b.lon);
      if (segLen < 1e-9) continue;
      final brg = RouteLayout.bearingDeg(a.lat, a.lon, b.lat, b.lon);
      var d = spacing - carry;
      while (d < segLen) {
        out.add(RouteLayout.destination(a.lat, a.lon, brg, d));
        d += spacing;
      }
      carry = segLen - (d - spacing);
    }
    final last = pts.last;
    final tail = out.last;
    if (GeoUtil.haversine(tail[0], tail[1], last.lat, last.lon) > 1e-6) {
      out.add([last.lat, last.lon]);
    }
    return out;
  }

  /// 沿折线按给定档距序列重采样：返回 `[[lat, lon], ...]` 含首末点，
  /// 档距序列和应 ≈ 折线总长（[PoleSpacing.plan] 保证和 ≥ 总长）。
  ///
  /// 尾段防线：若档距和比折线总长短超过 0.5m（规划与实际长度对不上），
  /// 旧实现直接把终点追加为一杆，尾段 = 全部差额，可能远超 max。
  /// 现在把差额按「不超过最大档距」拆成若干等分段再落杆，
  /// 任何实际段距都不超过档距序列的最大值。
  static List<List<double>> resampleBySpacings(
      List<MapLabel> pts, List<double> spacings) {
    if (pts.isEmpty) return const [];
    final out = <List<double>>[
      [pts.first.lat, pts.first.lon]
    ];
    final valid = [
      for (final s in spacings)
        if (s.isFinite && s > 0) s
    ];
    if (pts.length == 1 || valid.isEmpty) return out;
    final cap = valid.reduce(math.max);
    final planned = valid.fold(0.0, (a, b) => a + b);
    final deficit = polylineLength(pts) - planned;
    final effective = [...valid];
    if (deficit > 0.5) {
      final extra = (deficit / cap).ceil();
      effective.addAll(List.filled(extra, deficit / extra));
    }
    var segIdx = 0; // 当前档距下标
    var need = effective[0]; // 距下一杆还差多少米
    for (var i = 1; i < pts.length && segIdx < effective.length; i++) {
      final a = pts[i - 1], b = pts[i];
      var segLen = GeoUtil.haversine(a.lat, a.lon, b.lat, b.lon);
      if (segLen < 1e-9) continue;
      final brg = RouteLayout.bearingDeg(a.lat, a.lon, b.lat, b.lon);
      var walked = 0.0; // 本小段内已走
      while (need <= segLen - walked && segIdx < effective.length) {
        walked += need;
        out.add(RouteLayout.destination(a.lat, a.lon, brg, walked));
        segIdx++;
        if (segIdx < effective.length) need = effective[segIdx];
      }
      need -= segLen - walked;
    }
    final last = pts.last;
    final tail = out.last;
    final tailDist = GeoUtil.haversine(tail[0], tail[1], last.lat, last.lon);
    if (tailDist > 0.5) {
      out.add([last.lat, last.lon]);
    } else if (tailDist > 1e-6) {
      // 档距取整造成的厘米级差：末杆直接吸附到轨迹终点，不多落一杆。
      out[out.length - 1] = [last.lat, last.lon];
    }
    return out;
  }

  /// 轨迹 → 杆路点链。
  ///
  /// [trackPts] 为轨迹点（typeId='track' 亦可，只取坐标与顺序）；
  /// [spacingM] 平均档距；[simplifyTolM] 抽稀容差（米，0=不抽稀）；
  /// [typeId] 落杆标签类型（默认水泥杆）；生成点同属一个新线组，
  /// seq 从 1 连续编号，distanceM 预填本段距离（可人工改）。
  ///
  /// 随意布杆：[randomMinM]/[randomMaxM] 非空时每段档距在范围内随机
  /// 取、按 [decimals] 位小数取整，distanceM 写抽中的档距值本身
  /// （显示数值严格落在范围内）；末段口径见 [PoleSpacing.plan]。
  static List<MapLabel> toPoles(
    List<MapLabel> trackPts, {
    double spacingM = 50,
    double simplifyTolM = 5,
    String typeId = 'concrete',
    double? randomMinM,
    double? randomMaxM,
    int decimals = 0,
    math.Random? random,
  }) {
    if (trackPts.length < 2) return const [];
    final cleaned = simplify(trackPts, simplifyTolM);
    List<List<double>> pts;
    List<double>? spacings;
    if (randomMinM != null && randomMaxM != null) {
      spacings = PoleSpacing.plan(polylineLength(cleaned), randomMinM,
          randomMaxM, decimals, random);
      pts = resampleBySpacings(cleaned, spacings);
    } else {
      pts = resample(cleaned, spacingM);
    }
    if (pts.length < 2) return const [];
    final gid = MapLabel().id;
    final poles = <MapLabel>[];
    for (var i = 0; i < pts.length; i++) {
      final p = MapLabel(
        typeId: typeId,
        seq: i + 1,
        lat: pts[i][0],
        lon: pts[i][1],
      )..lineGroupId = gid;
      if (i > 0) {
        p.distanceM = (spacings != null && i - 1 < spacings.length)
            ? spacings[i - 1]
            : GeoUtil.haversine(
                pts[i - 1][0], pts[i - 1][1], pts[i][0], pts[i][1]);
      }
      poles.add(p);
    }
    return poles;
  }
}
