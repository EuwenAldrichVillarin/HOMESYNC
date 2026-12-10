import 'package:flutter_test/flutter_test.dart';
import 'package:demo/insights.dart';

// Fixed clock: Thursday 19 Nov 2026, 13:00.
final now = DateTime(2026, 11, 19, 13);
final today = DateTime(2026, 11, 19);

/// An appliance using `perHour(day, hour)` kWh in each hour for `days`
/// days back from today (today only up to the current hour). Daily
/// totals are the sums of the hours, like the real plugs log.
ApplianceUsage appliance(
  String id, {
  String type = 'Other',
  int days = 60,
  required double Function(DateTime day, int hour) perHour,
}) {
  final daily = <DateTime, double>{};
  final hourly = <DateTime, double>{};
  for (int back = 0; back < days; back++) {
    final d = today.subtract(Duration(days: back));
    double total = 0;
    for (int h = 0; h < 24; h++) {
      if (back == 0 && h >= now.hour) break;
      final v = perHour(d, h);
      hourly[DateTime(d.year, d.month, d.day, h)] = v;
      total += v;
    }
    daily[d] = total;
  }
  return ApplianceUsage(id: id, name: id, room: '', type: type, daily: daily, hourly: hourly);
}

void main() {
  group('forecastBill', () {
    test('month to date plus the recent average for the rest of the month', () {
      // 0.1 kWh every hour = 2.4 kWh a day.
      final a = appliance('fan', perHour: (_, _) => 0.1);
      final f = forecastBill([a], now, 10)!;

      // Nov 1–18 full days + 13 hours today.
      expect(f.monthToDateKwh, closeTo(18 * 2.4 + 1.3, 1e-9));
      // Rest of today (11h) + Nov 20–30 (11 days) at 2.4 kWh/day.
      expect(f.projectedKwh, closeTo(18 * 2.4 + 1.3 + 2.4 * (11 + 11 / 24), 1e-9));
      expect(f.lastMonthKwh, closeTo(31 * 2.4, 1e-9)); // all of October
      expect(f.projectedCost, closeTo(f.projectedKwh * 10, 1e-9));
    });

    test('no history means no forecast', () {
      expect(forecastBill([], now, 10), isNull);
    });
  });

  group('detectAnomalies', () {
    test('flags an hour far above its usual level today', () {
      final a = appliance('tv', perHour: (d, h) => (d == today && h == 10) ? 1.0 : 0.1);
      final found = detectAnomalies([a], now);
      expect(found, hasLength(1));
      expect(found.single.headline, 'Unusually high at 10am');
    });

    test('flags yesterday when it was far above the daily norm', () {
      final yesterday = today.subtract(const Duration(days: 1));
      final a = appliance('heater', perHour: (d, h) => d == yesterday ? 0.5 : 0.1);
      final found = detectAnomalies([a], now);
      expect(found.single.headline, startsWith('Used 400% more than usual yesterday'));
    });

    test('stays quiet for steady usage and tiny devices', () {
      final steady = appliance('fridge', perHour: (_, _) => 0.06);
      final tiny = appliance('charger', perHour: (d, h) => (d == today && h == 9) ? 0.05 : 0.005);
      expect(detectAnomalies([steady, tiny], now), isEmpty);
    });
  });

  group('suggestSchedules', () {
    test('finds a clear evening routine', () {
      // On 6pm–11pm every day, off otherwise.
      final tv = appliance('tv', perHour: (_, h) => (h >= 18 && h < 23) ? 0.12 : 0.0);
      final s = suggestSchedules([tv], now).single;
      expect(s.startMinutes, 18 * 60);
      expect(s.endMinutes, 23 * 60);
      expect(s.daysMatched, 14);
      expect(s.daysChecked, 14);
    });

    test('skips always-on, overnight and already-scheduled appliances', () {
      final fridge = appliance('fridge', perHour: (_, _) => 0.06);
      final aircon = appliance('aircon', perHour: (_, h) => (h >= 21 || h < 6) ? 0.8 : 0.0);
      final tv = appliance('tv', perHour: (_, h) => (h >= 18 && h < 23) ? 0.12 : 0.0);
      expect(suggestSchedules([fridge, aircon], now), isEmpty);
      expect(suggestSchedules([tv], now, alreadyScheduled: {'tv'}), isEmpty);
    });

    test('ignores appliances used at random times', () {
      final lamp = appliance('lamp', perHour: (d, h) => (d.day + h) % 3 == 0 ? 0.05 : 0.0);
      expect(suggestSchedules([lamp], now), isEmpty);
    });
  });

  group('buildInsights', () {
    test('reports the biggest weekly rise, the main appliance and peak hours', () {
      final weekAgo = today.subtract(const Duration(days: 7));
      // Aircon doubled this week, mostly in the evening.
      final aircon = appliance(
        'aircon',
        type: 'Aircon',
        perHour: (d, h) => (h >= 19 && h < 22) ? (d.isBefore(weekAgo) ? 1.0 : 2.0) : 0.0,
      );
      final fridge = appliance('fridge', type: 'Fridge', perHour: (_, _) => 0.05);
      final insights = buildInsights([aircon, fridge], now, 11);

      expect(insights.map((i) => i.kind), containsAll([InsightKind.up, InsightKind.share, InsightKind.peak]));
      final up = insights.firstWhere((i) => i.kind == InsightKind.up);
      expect(up.title, 'aircon is using more');
      expect(up.body, contains('up 100%'));
      final peak = insights.firstWhere((i) => i.kind == InsightKind.peak);
      expect(peak.title, 'Busiest hours: 7pm–10pm');
    });
  });

  test('parses daily and hourly history in both database shapes', () {
    expect(ApplianceUsage.parseDaily({'2026-11-18': 2, 'bad': 1}), {DateTime(2026, 11, 18): 2.0});
    final asMap = ApplianceUsage.parseHourly({
      '2026-11-18': {'00': 0.1, '13': 0.2},
    });
    final asList = ApplianceUsage.parseHourly({
      '2026-11-18': [0.1, null, 0.3],
    });
    expect(asMap, {DateTime(2026, 11, 18, 0): 0.1, DateTime(2026, 11, 18, 13): 0.2});
    expect(asList, {DateTime(2026, 11, 18, 0): 0.1, DateTime(2026, 11, 18, 2): 0.3});
  });
}
