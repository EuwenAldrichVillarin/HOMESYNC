// ===================================================================
// SMART INSIGHTS — the free, on-device analysis behind the Insights
// page. Everything here is plain arithmetic over the history the plugs
// already log (devices/{id}/history and hourly), so it costs nothing,
// works offline and never makes anything up. The optional Gemini tips
// (ai_tips.dart) are built from the same numbers.
//
// Every function takes `now` instead of reading the clock, so results
// are reproducible and testable.
// ===================================================================

/// One appliance's logged usage.
class ApplianceUsage {
  final String id;
  final String name;
  final String room;
  final String type;
  final Map<DateTime, double> daily; // local midnight -> kWh that day
  final Map<DateTime, double> hourly; // local start of hour -> kWh in that hour

  const ApplianceUsage({
    required this.id,
    required this.name,
    required this.room,
    required this.type,
    required this.daily,
    required this.hourly,
  });

  String get label => room.isEmpty ? name : "$name ($room)";

  /// devices/{id}/history: {"YYYY-MM-DD": kWh}
  static Map<DateTime, double> parseDaily(Object? raw) {
    final result = <DateTime, double>{};
    if (raw is! Map) return result;
    raw.forEach((key, value) {
      final date = DateTime.tryParse(key.toString());
      if (date != null && value is num) result[DateTime(date.year, date.month, date.day)] = value.toDouble();
    });
    return result;
  }

  /// devices/{id}/hourly: {"YYYY-MM-DD": {"HH": kWh}}. Hour keys "00".."23"
  /// can come back from the database as a list, so both shapes are read.
  static Map<DateTime, double> parseHourly(Object? raw) {
    final result = <DateTime, double>{};
    if (raw is! Map) return result;
    raw.forEach((dateKey, hours) {
      final date = DateTime.tryParse(dateKey.toString());
      if (date == null) return;
      void add(int? hour, Object? value) {
        if (hour == null || hour < 0 || hour > 23 || value is! num) return;
        result[DateTime(date.year, date.month, date.day, hour)] = value.toDouble();
      }

      if (hours is Map) {
        hours.forEach((h, v) => add(int.tryParse(h.toString()), v));
      } else if (hours is List) {
        for (int h = 0; h < hours.length; h++) {
          add(h, hours[h]);
        }
      }
    });
    return result;
  }
}

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

double _sumDays(Iterable<ApplianceUsage> appliances, DateTime from, DateTime toExclusive) {
  double total = 0;
  for (final a in appliances) {
    a.daily.forEach((day, kwh) {
      if (!day.isBefore(from) && day.isBefore(toExclusive)) total += kwh;
    });
  }
  return total;
}

double _mean(List<double> values) => values.isEmpty ? 0 : values.reduce((a, b) => a + b) / values.length;

double _stdDev(List<double> values) {
  if (values.length < 2) return 0;
  final m = _mean(values);
  double sum = 0;
  for (final v in values) {
    sum += (v - m) * (v - m);
  }
  return _sqrt(sum / (values.length - 1));
}

// dart:math would do, but keeping this file import-free keeps it
// trivially portable to the server side later.
double _sqrt(double x) {
  if (x <= 0) return 0;
  double r = x;
  for (int i = 0; i < 30; i++) {
    r = 0.5 * (r + x / r);
  }
  return r;
}

String hourLabel(int hour) {
  final h = hour % 12 == 0 ? 12 : hour % 12;
  return "$h${hour % 24 < 12 ? 'am' : 'pm'}";
}

// ===================================================================
// 1. BILL FORECAST
// ===================================================================
class BillForecast {
  final double monthToDateKwh;
  final double projectedKwh;
  final double? lastMonthKwh; // null when there's no history for last month
  final double pesoPerKwh;

  const BillForecast({
    required this.monthToDateKwh,
    required this.projectedKwh,
    required this.lastMonthKwh,
    required this.pesoPerKwh,
  });

  double get monthToDateCost => monthToDateKwh * pesoPerKwh;
  double get projectedCost => projectedKwh * pesoPerKwh;
  double? get lastMonthCost => lastMonthKwh == null ? null : lastMonthKwh! * pesoPerKwh;
}

/// Month-to-date plus the recent daily average for the days left. The
/// average comes from the last 14 complete days, which reacts to a change
/// in habits faster than the whole month's average would.
BillForecast? forecastBill(List<ApplianceUsage> appliances, DateTime now, double pesoPerKwh) {
  final today = _day(now);
  final monthStart = DateTime(now.year, now.month, 1);
  final nextMonth = DateTime(now.year, now.month + 1, 1);
  final lastMonthStart = DateTime(now.year, now.month - 1, 1);

  final mtd = _sumDays(appliances, monthStart, today.add(const Duration(days: 1)));

  final recentDays = <double>[];
  for (int back = 1; back <= 14; back++) {
    final day = today.subtract(Duration(days: back));
    final hasData = appliances.any((a) => a.daily.containsKey(day));
    if (hasData) recentDays.add(_sumDays(appliances, day, day.add(const Duration(days: 1))));
  }
  if (recentDays.isEmpty && mtd <= 0) return null;
  final dailyAverage = recentDays.isNotEmpty ? _mean(recentDays) : mtd / now.day;

  // What's left of the month: the unused part of today plus the days after.
  final daysInMonth = nextMonth.difference(monthStart).inDays;
  final todayRemaining = 1 - (now.hour + now.minute / 60) / 24;
  final remainingDays = (daysInMonth - now.day) + todayRemaining;

  final lastMonth = _sumDays(appliances, lastMonthStart, monthStart);
  final hasLastMonth = appliances.any((a) => a.daily.keys.any((d) => !d.isBefore(lastMonthStart) && d.isBefore(monthStart)));

  return BillForecast(
    monthToDateKwh: mtd,
    projectedKwh: mtd + dailyAverage * remainingDays,
    lastMonthKwh: hasLastMonth ? lastMonth : null,
    pesoPerKwh: pesoPerKwh,
  );
}

// ===================================================================
// 2. UNUSUAL USAGE
// ===================================================================
class UsageAnomaly {
  final ApplianceUsage appliance;
  final String headline; // "Unusually high at 3pm"
  final String detail; // "1.2 kWh this hour — usually about 0.3 kWh."
  final double excessKwh; // how far above normal, for sorting

  const UsageAnomaly({required this.appliance, required this.headline, required this.detail, required this.excessKwh});
}

/// Flags today's hours and yesterday's total that sit well above the
/// appliance's own recent norm. "Well above" needs both a statistical
/// margin and a real-world floor, so tiny devices going from 0.01 to 0.03
/// kWh never cry wolf.
List<UsageAnomaly> detectAnomalies(List<ApplianceUsage> appliances, DateTime now) {
  final today = _day(now);
  final yesterday = today.subtract(const Duration(days: 1));
  final anomalies = <UsageAnomaly>[];

  for (final a in appliances) {
    UsageAnomaly? worst;

    // Hours of today that have finished, against the same hour on the
    // previous 14 days.
    for (int h = 0; h < now.hour; h++) {
      final value = a.hourly[DateTime(today.year, today.month, today.day, h)];
      if (value == null) continue;
      final history = <double>[];
      for (int back = 1; back <= 14; back++) {
        final d = today.subtract(Duration(days: back));
        final v = a.hourly[DateTime(d.year, d.month, d.day, h)];
        if (v != null) history.add(v);
      }
      if (history.length < 5) continue;
      final m = _mean(history);
      final threshold = m + _max(3 * _stdDev(history), 0.5 * m);
      if (value >= 0.1 && value > threshold) {
        final excess = value - m;
        if (worst == null || excess > worst.excessKwh) {
          worst = UsageAnomaly(
            appliance: a,
            headline: "Unusually high at ${hourLabel(h)}",
            detail: "${value.toStringAsFixed(2)} kWh between ${hourLabel(h)} and ${hourLabel(h + 1)} today. "
                "Usually about ${m.toStringAsFixed(2)} kWh at that time.",
            excessKwh: excess,
          );
        }
      }
    }

    // Yesterday as a whole, against the 14 days before it.
    final y = a.daily[yesterday];
    if (y != null) {
      final history = <double>[];
      for (int back = 2; back <= 15; back++) {
        final v = a.daily[today.subtract(Duration(days: back))];
        if (v != null) history.add(v);
      }
      if (history.length >= 5) {
        final m = _mean(history);
        final threshold = m + _max(2 * _stdDev(history), 0.3 * m);
        if (y >= 0.3 && y > threshold && (worst == null || y - m > worst.excessKwh)) {
          final pct = m > 0 ? ((y - m) / m * 100).round() : 0;
          worst = UsageAnomaly(
            appliance: a,
            headline: "Used $pct% more than usual yesterday",
            detail: "${y.toStringAsFixed(1)} kWh yesterday. Its daily average is ${m.toStringAsFixed(1)} kWh.",
            excessKwh: y - m,
          );
        }
      }
    }

    if (worst != null) anomalies.add(worst);
  }

  anomalies.sort((a, b) => b.excessKwh.compareTo(a.excessKwh));
  return anomalies;
}

double _max(double a, double b) => a > b ? a : b;

// ===================================================================
// 3. TIPS (rule-based)
// ===================================================================
class Insight {
  final String title;
  final String body;
  final InsightKind kind;

  const Insight({required this.title, required this.body, required this.kind});
}

enum InsightKind { up, down, share, peak, tip }

class WeekComparison {
  final ApplianceUsage appliance;
  final double lastWeek;
  final double weekBefore;

  const WeekComparison(this.appliance, this.lastWeek, this.weekBefore);

  double get change => lastWeek - weekBefore;
  double? get changePct => weekBefore > 0 ? change / weekBefore * 100 : null;
}

/// Last 7 complete days against the 7 before, per appliance.
List<WeekComparison> compareWeeks(List<ApplianceUsage> appliances, DateTime now) {
  final today = _day(now);
  return [
    for (final a in appliances)
      WeekComparison(
        a,
        _sumDays([a], today.subtract(const Duration(days: 7)), today),
        _sumDays([a], today.subtract(const Duration(days: 14)), today.subtract(const Duration(days: 7))),
      ),
  ];
}

/// The 3-hour stretch of the day that uses the most, over the last 7
/// complete days. Null without enough hourly data.
({int startHour, double share})? peakHours(List<ApplianceUsage> appliances, DateTime now) {
  final today = _day(now);
  final weekAgo = today.subtract(const Duration(days: 7));
  final byHour = List<double>.filled(24, 0);
  for (final a in appliances) {
    a.hourly.forEach((hourStart, kwh) {
      if (!hourStart.isBefore(weekAgo) && hourStart.isBefore(today)) byHour[hourStart.hour] += kwh;
    });
  }
  final total = byHour.fold<double>(0, (a, b) => a + b);
  if (total < 1) return null;

  int bestStart = 0;
  double best = -1;
  for (int start = 0; start < 24; start++) {
    final block = byHour[start] + byHour[(start + 1) % 24] + byHour[(start + 2) % 24];
    if (block > best) {
      best = block;
      bestStart = start;
    }
  }
  return (startHour: bestStart, share: best / total);
}

List<Insight> buildInsights(List<ApplianceUsage> appliances, DateTime now, double pesoPerKwh) {
  final insights = <Insight>[];
  String peso(double kwh) => "₱${(kwh * pesoPerKwh).toStringAsFixed(0)}";

  // Biggest rise and biggest drop week over week.
  final weeks = compareWeeks(appliances, now).where((w) => w.weekBefore > 0).toList();
  weeks.sort((a, b) => b.change.compareTo(a.change));
  if (weeks.isNotEmpty) {
    final up = weeks.first;
    if (up.change >= 1 && (up.changePct ?? 0) >= 15) {
      insights.add(Insight(
        kind: InsightKind.up,
        title: "${up.appliance.name} is using more",
        body: "${up.lastWeek.toStringAsFixed(1)} kWh in the last 7 days, up ${up.changePct!.toStringAsFixed(0)}% "
            "(${peso(up.change)} more) from the week before.",
      ));
    }
    final down = weeks.last;
    if (down.change <= -1 && (down.changePct ?? 0) <= -15) {
      insights.add(Insight(
        kind: InsightKind.down,
        title: "${down.appliance.name} is using less",
        body: "Down ${down.changePct!.abs().toStringAsFixed(0)}% from the week before, "
            "about ${peso(-down.change)} saved.",
      ));
    }
  }

  // The appliance driving the bill this month.
  final monthStart = DateTime(now.year, now.month, 1);
  final tomorrow = _day(now).add(const Duration(days: 1));
  final monthTotal = _sumDays(appliances, monthStart, tomorrow);
  if (monthTotal >= 1 && appliances.length > 1) {
    final top = appliances
        .map((a) => (a, _sumDays([a], monthStart, tomorrow)))
        .reduce((x, y) => x.$2 >= y.$2 ? x : y);
    final share = top.$2 / monthTotal * 100;
    if (share >= 40) {
      insights.add(Insight(
        kind: InsightKind.share,
        title: "${top.$1.name} drives your bill",
        body: "${share.toStringAsFixed(0)}% of this month's usage so far (${peso(top.$2)}). "
            "${_typeTip(top.$1.type)}",
      ));
    }
  }

  // When the household uses the most.
  final peak = peakHours(appliances, now);
  if (peak != null && peak.share >= 0.25) {
    insights.add(Insight(
      kind: InsightKind.peak,
      title: "Busiest hours: ${hourLabel(peak.startHour)}–${hourLabel(peak.startHour + 3)}",
      body: "${(peak.share * 100).toStringAsFixed(0)}% of the last week's electricity was used in these 3 hours.",
    ));
  }

  return insights;
}

String _typeTip(String type) => switch (type) {
      "Aircon" => "Setting it 1–2°C warmer and cleaning its filters are the easiest ways to cut its use.",
      "Fridge" => "Keep the door closed, the coils dusted and leave a gap behind it for air.",
      "Heater" => "Shorter heating times and a lower temperature setting make the biggest difference.",
      "TV" => "Switching it off at the plug instead of standby saves a little every day.",
      "Washer" => "Full loads and cold-water washes use noticeably less.",
      _ => "Switching it off when it isn't needed is the simplest saving.",
    };

// ===================================================================
// 4. SCHEDULE SUGGESTIONS
// ===================================================================
class ScheduleSuggestion {
  final ApplianceUsage appliance;
  final int startMinutes;
  final int endMinutes;
  final int daysMatched;
  final int daysChecked;

  const ScheduleSuggestion({
    required this.appliance,
    required this.startMinutes,
    required this.endMinutes,
    required this.daysMatched,
    required this.daysChecked,
  });
}

/// Finds appliances with a clear daily routine — on for the same stretch
/// of hours most days, off otherwise — that a Timer Control schedule
/// could run automatically. Always-on appliances (fridges) and routines
/// that cross midnight (schedules are same-day windows) are skipped, as
/// are appliances already on a schedule.
List<ScheduleSuggestion> suggestSchedules(
  List<ApplianceUsage> appliances,
  DateTime now, {
  Set<String> alreadyScheduled = const {},
}) {
  final today = _day(now);
  final suggestions = <ScheduleSuggestion>[];

  for (final a in appliances) {
    if (alreadyScheduled.contains(a.id)) continue;

    final days = <DateTime>[];
    for (int back = 1; back <= 14; back++) {
      final d = today.subtract(Duration(days: back));
      if (a.hourly.keys.any((k) => k.year == d.year && k.month == d.month && k.day == d.day)) days.add(d);
    }
    if (days.length < 7) continue;

    // "On" in an hour = clearly above this appliance's idle draw.
    final values = [for (final d in days) for (int h = 0; h < 24; h++) a.hourly[DateTime(d.year, d.month, d.day, h)] ?? 0.0]
      ..sort();
    final p90 = values[(values.length * 0.9).floor().clamp(0, values.length - 1)];
    final onThreshold = _max(0.02, 0.25 * p90);

    final onFraction = List<double>.filled(24, 0);
    final onCount = List<int>.filled(24, 0);
    for (final d in days) {
      for (int h = 0; h < 24; h++) {
        if ((a.hourly[DateTime(d.year, d.month, d.day, h)] ?? 0) >= onThreshold) onCount[h]++;
      }
    }
    for (int h = 0; h < 24; h++) {
      onFraction[h] = onCount[h] / days.length;
    }
    if (_mean(onFraction) >= 0.8) continue; // always on, nothing to schedule

    // Longest same-day run of hours that are on most days.
    int bestStart = -1, bestLength = 0;
    for (int h = 0; h < 24;) {
      if (onFraction[h] >= 0.6) {
        final start = h;
        while (h < 24 && onFraction[h] >= 0.6) {
          h++;
        }
        if (h - start > bestLength) {
          bestLength = h - start;
          bestStart = start;
        }
      } else {
        h++;
      }
    }
    if (bestLength < 2 || bestLength > 16) continue;
    final bestEnd = bestStart + bestLength; // exclusive hour
    // A run touching midnight on either side really crosses it.
    if (bestStart == 0 && onFraction[23] >= 0.6) continue;
    if (bestEnd == 24 && onFraction[0] >= 0.6) continue;

    final outside = [for (int h = 0; h < 24; h++) if (h < bestStart || h >= bestEnd) onFraction[h]];
    if (_mean(outside) > 0.15) continue; // used at random times too

    final matched = days.where((d) {
      int on = 0;
      for (int h = bestStart; h < bestEnd; h++) {
        if ((a.hourly[DateTime(d.year, d.month, d.day, h)] ?? 0) >= onThreshold) on++;
      }
      return on >= (bestLength * 0.6).ceil();
    }).length;

    suggestions.add(ScheduleSuggestion(
      appliance: a,
      startMinutes: bestStart * 60,
      endMinutes: bestEnd >= 24 ? 23 * 60 + 59 : bestEnd * 60,
      daysMatched: matched,
      daysChecked: days.length,
    ));
  }
  return suggestions;
}
