// v3.57.1 随意布杆：随机档距范围/小数位、直线与轨迹两种落杆、标签尺寸。
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:ovimap/geo/route_layout.dart';
import 'package:ovimap/geo/track_to_route.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/ui/label_marker.dart';

void main() {
  group('PoleSpacing', () {
    test('draw 落在范围内且小数位合规', () {
      final r = math.Random(42);
      for (var i = 0; i < 500; i++) {
        final v0 = PoleSpacing.draw(40, 70, 0, r);
        expect(v0, inInclusiveRange(40, 70));
        expect(v0, v0.roundToDouble());
        final v1 = PoleSpacing.draw(40, 70, 1, r);
        expect(v1, inInclusiveRange(40, 70));
        expect((v1 * 10).roundToDouble(), closeTo(v1 * 10, 1e-9));
        final v2 = PoleSpacing.draw(40, 70, 2, r);
        expect((v2 * 100).roundToDouble(), closeTo(v2 * 100, 1e-9));
      }
    });

    test('plan 和=总长，各段在范围内（末段合并口径除外）', () {
      final r = math.Random(7);
      for (final total in [500.0, 1000.0, 1234.5, 200.0, 141.0]) {
        final plan = PoleSpacing.plan(total, 40, 70, 0, r);
        expect(plan.fold(0.0, (a, b) => a + b), closeTo(total, 0.5),
            reason: 'total=$total plan=$plan');
        for (final s in plan) {
          expect(s, greaterThanOrEqualTo(40), reason: 'total=$total $plan');
          // 末段合并时可略超 70，但不超过 70+40
          expect(s, lessThanOrEqualTo(110), reason: 'total=$total $plan');
        }
      }
    });

    test('总长小于最小档距时只有一段', () {
      expect(PoleSpacing.plan(30, 40, 70, 0, math.Random(1)), [30.0]);
      expect(PoleSpacing.plan(0, 40, 70, 0), isEmpty);
    });
  });

  group('直线随意布杆', () {
    test('含起止点，段距在 40~70，整数米', () {
      // 约 1000m 直线（纬度差 0.009°）
      final (pts, spacings) = RouteLayout.autoPolesRandom(
        startLat: 32.0,
        startLon: 114.0,
        endLat: 32.009,
        endLon: 114.0,
        minM: 40,
        maxM: 70,
        decimals: 0,
        random: math.Random(3),
      );
      expect(pts.first, [32.0, 114.0]);
      expect(pts.last, [32.009, 114.0]);
      expect(spacings.length, pts.length - 1);
      for (final s in spacings) {
        expect(s, inInclusiveRange(40, 110));
        expect(s, s.roundToDouble());
      }
      // 不是等距：至少出现两种不同档距
      expect(spacings.toSet().length, greaterThan(1));
    });
  });

  group('轨迹随意布杆', () {
    test('标签类型自选，段距写抽中值且在范围内', () {
      final track = [
        for (var i = 0; i <= 20; i++)
          MapLabel(typeId: 'track', seq: i + 1, lat: 32.0 + i * 0.0005, lon: 114.0)
      ];
      final poles = TrackToRoute.toPoles(track,
          typeId: 'wood',
          randomMinM: 40,
          randomMaxM: 70,
          decimals: 1,
          random: math.Random(9));
      expect(poles.length, greaterThan(10));
      expect(poles.every((p) => p.typeId == 'wood'), isTrue);
      for (var i = 1; i < poles.length; i++) {
        final d = poles[i].distanceM!;
        expect(d, inInclusiveRange(40, 110));
        expect((d * 10).roundToDouble(), closeTo(d * 10, 1e-9));
      }
    });
  });

  test('手画约500米折线分割为40~70杆路（v3.57.2 沿线布杆口径）', () {
    // L 形折线：北行约300m + 东行约200m，拐点保留（不抽稀）
    final path = <MapLabel>[
      MapLabel(typeId: 'concrete', seq: 1, lat: 32.0, lon: 114.0)
        ..lineGroupId = 'g1',
      MapLabel(typeId: 'concrete', seq: 2, lat: 32.0027, lon: 114.0)
        ..lineGroupId = 'g1',
      MapLabel(typeId: 'concrete', seq: 3, lat: 32.0027, lon: 114.0021)
        ..lineGroupId = 'g1',
    ];
    final total = TrackToRoute.polylineLength(path);
    expect(total, inInclusiveRange(450, 550));
    final poles = TrackToRoute.toPoles(path,
        simplifyTolM: 0,
        typeId: 'concrete',
        randomMinM: 40,
        randomMaxM: 70,
        decimals: 0,
        random: math.Random(5));
    // 500m / 40~70 → 8~13 段 → 9~14 基
    expect(poles.length, inInclusiveRange(9, 14));
    for (var i = 1; i < poles.length; i++) {
      expect(poles[i].distanceM, inInclusiveRange(40, 110));
    }
    expect(poles.first.lat, 32.0);
    expect(poles.last.lon, closeTo(114.0021, 1e-9));
  });

  test('地图标签符号尺寸已缩小一半（18→9）', () {
    expect(LabelSymbol.symbolSize, 9);
  });
}
