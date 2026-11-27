import 'dart:async';

import 'package:flutter/material.dart';
import 'package:firebase_database/firebase_database.dart';

import 'ai_tips.dart';
import 'household.dart';
import 'insights.dart';
import 'members.dart';
import 'schedule.dart';

// Fallback until users/{uid}/settings/pesoPerKwh loads (same as Report).
const double _kDefaultPesoPerKwh = 11.0;

const _teal = Color(0xFF0F766E);
const _ink = Color(0xFF1F2937);
const _muted = Color(0xFF64748B);
const _faint = Color(0xFF94A3B8);
const _line = Color(0xFFE5E7EB);
const _mint = Color(0xFFE8F8F5);

/// Smart Insights: bill forecast, unusual usage, tips and schedule
/// suggestions worked out on the phone for free, plus optional AI tips
/// from Gemini. Reachable from Home and Report for anyone allowed to see
/// usage reports.
class InsightsPage extends StatefulWidget {
  const InsightsPage({super.key});

  @override
  State<InsightsPage> createState() => _InsightsPageState();
}

class _InsightsPageState extends State<InsightsPage> {
  HouseholdSession? _session;
  StreamSubscription<DatabaseEvent>? _appliancesSub;
  StreamSubscription<DatabaseEvent>? _rateSub;
  StreamSubscription<DatabaseEvent>? _schedulesSub;
  final Map<String, StreamSubscription<DatabaseEvent>> _deviceSubs = {};
  final Map<String, ApplianceUsage> _usage = {};
  Set<String> _scheduledIds = {};
  double _pesoPerKwh = _kDefaultPesoPerKwh;
  bool _appliancesLoaded = false;

  // AI tips. The last request time is shared across visits so leaving and
  // reopening the page can't be used to skip the cooldown.
  static DateTime? _lastAiRequest;
  static const _aiCooldown = Duration(seconds: 60);
  List<String>? _aiTips;
  String? _aiTipsDate; // "YYYY-MM-DD" the tips were written for
  String? _aiError;
  bool _aiLoading = false;

  @override
  void initState() {
    super.initState();
    HouseholdSession.ensureLoaded().then((session) {
      if (!mounted) return;
      setState(() => _session = session);
      if (session.isRevoked || !session.canViewReports) return;
      final householdUid = session.householdUid;
      final db = FirebaseDatabase.instance;

      _listenToAppliances(householdUid);
      _rateSub = db.ref('users/$householdUid/settings/pesoPerKwh').onValue.listen((event) {
        final value = event.snapshot.value;
        if (value is num && mounted) setState(() => _pesoPerKwh = value.toDouble());
      });
      _schedulesSub = db.ref('users/$householdUid/schedules').onValue.listen((event) {
        final ids = <String>{};
        final raw = event.snapshot.value;
        if (raw is Map) {
          for (final schedule in raw.values) {
            final devices = schedule is Map ? schedule['devices'] : null;
            if (devices is Map) {
              devices.forEach((id, on) {
                if (on == true) ids.add(id.toString());
              });
            }
          }
        }
        if (mounted) setState(() => _scheduledIds = ids);
      });
      _loadCachedAiTips(householdUid);
    }).catchError((Object _) {});
  }

  void _listenToAppliances(String householdUid) {
    _appliancesSub = FirebaseDatabase.instance.ref('users/$householdUid/appliances').onValue.listen((event) {
      final raw = event.snapshot.value;
      final ids = <String>{};
      if (raw is Map) ids.addAll(raw.keys.map((k) => k.toString()));

      for (final id in _deviceSubs.keys.toList()) {
        if (!ids.contains(id)) {
          _deviceSubs.remove(id)?.cancel();
          _usage.remove(id);
        }
      }
      for (final id in ids) {
        if (_deviceSubs.containsKey(id)) continue;
        _deviceSubs[id] = FirebaseDatabase.instance.ref('devices/$id').onValue.listen((deviceEvent) {
          final data = deviceEvent.snapshot.value;
          final map = data is Map ? data : const {};
          final info = map['info'] is Map ? map['info'] as Map : const {};
          if (!mounted) return;
          setState(() {
            _usage[id] = ApplianceUsage(
              id: id,
              name: (info['name'] as String?) ?? 'Unnamed',
              room: (info['room'] as String?) ?? '',
              type: (info['type'] as String?) ?? 'Other',
              daily: ApplianceUsage.parseDaily(map['history']),
              hourly: ApplianceUsage.parseHourly(map['hourly']),
            );
          });
        });
      }
      if (mounted) setState(() => _appliancesLoaded = true);
    });
  }

  @override
  void dispose() {
    _appliancesSub?.cancel();
    _rateSub?.cancel();
    _schedulesSub?.cancel();
    for (final sub in _deviceSubs.values) {
      sub.cancel();
    }
    super.dispose();
  }

  // ---------------------------------------------------------------
  // AI TIPS
  // ---------------------------------------------------------------
  static String _dateKey(DateTime d) =>
      "${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}";

  /// Today's tips are kept in the household settings so the whole
  /// household shares one request per day instead of each spending the
  /// free quota. Only the admin can write there; members just read it.
  DatabaseReference _aiCacheRef(String householdUid) =>
      FirebaseDatabase.instance.ref('users/$householdUid/settings/aiTips');

  Future<void> _loadCachedAiTips(String householdUid) async {
    try {
      final snapshot = await _aiCacheRef(householdUid).get();
      final raw = snapshot.value;
      if (raw is! Map || raw['date'] != _dateKey(DateTime.now()) || raw['tips'] is! List) return;
      if (!mounted) return;
      setState(() {
        _aiTips = (raw['tips'] as List).whereType<String>().toList();
        _aiTipsDate = raw['date'] as String;
      });
    } catch (_) {}
  }

  Future<void> _requestAiTips() async {
    final session = _session;
    if (session == null || _aiLoading) return;

    final last = _lastAiRequest;
    if (last != null && DateTime.now().difference(last) < _aiCooldown) {
      final wait = _aiCooldown - DateTime.now().difference(last);
      setState(() => _aiError = "Please wait ${wait.inSeconds + 1}s before asking again (free-tier limit).");
      return;
    }
    _lastAiRequest = DateTime.now();

    setState(() {
      _aiLoading = true;
      _aiError = null;
    });
    try {
      final now = DateTime.now();
      final tips = await fetchAiTips(buildAiSummary(_appliances, now, _pesoPerKwh));
      if (!mounted) return;
      setState(() {
        _aiTips = tips;
        _aiTipsDate = _dateKey(now);
      });
      if (session.isAdmin) {
        await _aiCacheRef(session.householdUid).set({
          'date': _dateKey(now),
          'tips': tips,
          'at': ServerValue.timestamp,
        });
      }
    } catch (e) {
      if (mounted) setState(() => _aiError = e.toString());
    } finally {
      if (mounted) setState(() => _aiLoading = false);
    }
  }

  // ---------------------------------------------------------------
  // SCHEDULE SUGGESTIONS
  // ---------------------------------------------------------------
  void _openSuggestedSchedule(ScheduleSuggestion s) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SchedulePage(
          suggestion: HomeSchedule(
            id: '',
            name: "${s.appliance.name} routine",
            enabled: true,
            startMinutes: s.startMinutes,
            endMinutes: s.endMinutes,
            days: const {'mon': true, 'tue': true, 'wed': true, 'thu': true, 'fri': true, 'sat': true, 'sun': true},
            deviceIds: {s.appliance.id},
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------
  List<ApplianceUsage> get _appliances =>
      _usage.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  static String _peso(double v) {
    final whole = v.round().abs().toString();
    final buffer = StringBuffer();
    for (int i = 0; i < whole.length; i++) {
      if (i > 0 && (whole.length - i) % 3 == 0) buffer.write(',');
      buffer.write(whole[i]);
    }
    return "${v < 0 ? '-' : ''}₱$buffer";
  }

  /// 1290 -> "9:30pm", 1260 -> "9pm".
  static String _clock(int minutes) {
    final h = minutes ~/ 60, m = minutes % 60;
    final h12 = h % 12 == 0 ? 12 : h % 12;
    final suffix = h < 12 ? 'am' : 'pm';
    return m == 0 ? "$h12$suffix" : "$h12:${m.toString().padLeft(2, '0')}$suffix";
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    Widget body;
    if (session == null) {
      body = const Center(child: CircularProgressIndicator(color: _teal));
    } else if (session.isRevoked) {
      return const RevokedAccessScreen();
    } else if (!session.canViewReports) {
      body = const AccessNotice(
        icon: Icons.lock_outline,
        title: "Insights are off for you",
        message: "Your household admin hasn't given this account access to usage reports.",
      );
    } else if (!_appliancesLoaded) {
      body = const Center(child: CircularProgressIndicator(color: _teal));
    } else {
      body = _content(session);
    }

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF8FAFC),
        surfaceTintColor: const Color(0xFFF8FAFC),
        elevation: 0,
        foregroundColor: _ink,
        title: const Text("Smart Insights", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
      ),
      body: SafeArea(top: false, child: body),
    );
  }

  Widget _content(HouseholdSession session) {
    final now = DateTime.now();
    final appliances = _appliances;
    if (appliances.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(
          child: Text(
            "Add an appliance to start getting insights about your usage.",
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: _muted),
          ),
        ),
      );
    }

    final forecast = forecastBill(appliances, now, _pesoPerKwh);
    final anomalies = detectAnomalies(appliances, now);
    final insights = buildInsights(appliances, now, _pesoPerKwh);
    final suggestions = suggestSchedules(appliances, now, alreadyScheduled: _scheduledIds);

    return ListView(
      padding: EdgeInsets.fromLTRB(16, 4, 16, 24 + MediaQuery.paddingOf(context).bottom),
      children: [
        const Text(
          "Worked out from your appliances' usage history, on your phone.",
          style: TextStyle(fontSize: 12, color: _muted),
        ),
        const SizedBox(height: 14),

        if (forecast != null) _forecastCard(forecast) else _emptyCard("Not enough usage history yet for a bill forecast."),

        _sectionTitle("Unusual usage", Icons.warning_amber_rounded),
        if (anomalies.isEmpty)
          _emptyCard("Nothing unusual today. Every appliance is within its normal range.")
        else
          for (final a in anomalies)
            _itemCard(
              icon: Icons.trending_up,
              iconColor: const Color(0xFFDC2626),
              iconBg: const Color(0xFFFEE2E2),
              title: "${a.appliance.label}: ${a.headline.toLowerCase()}",
              body: a.detail,
            ),

        _sectionTitle("Tips", Icons.lightbulb_outline),
        if (insights.isEmpty)
          _emptyCard("No tips yet. They appear once there's a couple of weeks of usage to compare.")
        else
          for (final i in insights)
            _itemCard(
              icon: switch (i.kind) {
                InsightKind.up => Icons.arrow_upward,
                InsightKind.down => Icons.arrow_downward,
                InsightKind.share => Icons.pie_chart_outline,
                InsightKind.peak => Icons.schedule,
                InsightKind.tip => Icons.lightbulb_outline,
              },
              iconColor: i.kind == InsightKind.up ? const Color(0xFFDC2626) : _teal,
              iconBg: i.kind == InsightKind.up ? const Color(0xFFFEE2E2) : _mint,
              title: i.title,
              body: i.body,
            ),

        _sectionTitle("Suggested schedules", Icons.access_time),
        if (suggestions.isEmpty)
          _emptyCard("No clear daily routines found to automate right now.")
        else
          for (final s in suggestions)
            _itemCard(
              icon: Icons.auto_mode,
              iconColor: _teal,
              iconBg: _mint,
              title: s.appliance.label,
              body: "Usually on ${_clock(s.startMinutes)}–${_clock(s.endMinutes)} "
                  "(${s.daysMatched} of the last ${s.daysChecked} days). "
                  "A Timer Control schedule can switch it on and off for you.",
              action: session.canEditSchedules
                  ? TextButton.icon(
                      onPressed: () => _openSuggestedSchedule(s),
                      style: TextButton.styleFrom(foregroundColor: _teal, padding: EdgeInsets.zero),
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text("Set up schedule", style: TextStyle(fontWeight: FontWeight.w600)),
                    )
                  : null,
            ),

        _sectionTitle("AI tips", Icons.auto_awesome),
        _aiCard(),
      ],
    );
  }

  Widget _forecastCard(BillForecast f) {
    final last = f.lastMonthCost;
    final diff = last == null ? null : f.projectedCost - last;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(colors: [Color(0xFF0F766E), Color(0xFF14B8A6)]),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("Projected bill this month", style: TextStyle(fontSize: 12, color: Colors.white70)),
          const SizedBox(height: 4),
          Text(
            _peso(f.projectedCost),
            style: const TextStyle(fontSize: 30, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          Text(
            "${f.projectedKwh.toStringAsFixed(0)} kWh at ₱${f.pesoPerKwh.toStringAsFixed(2)}/kWh",
            style: const TextStyle(fontSize: 11, color: Colors.white70),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(child: _forecastStat("So far", "${_peso(f.monthToDateCost)} · ${f.monthToDateKwh.toStringAsFixed(1)} kWh")),
              Expanded(
                child: _forecastStat(
                  "vs last month",
                  diff == null
                      ? "No data yet"
                      : "${diff <= 0 ? '↓' : '↑'} ${_peso(diff.abs())} (${_peso(last!)} last month)",
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Text(
            "Projected from your average over the last 14 days.",
            style: TextStyle(fontSize: 10, color: Colors.white60),
          ),
        ],
      ),
    );
  }

  Widget _forecastStat(String label, String value) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 10, color: Colors.white70)),
          const SizedBox(height: 2),
          Text(value, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.white)),
        ],
      );

  Widget _sectionTitle(String text, IconData icon) => Padding(
        padding: const EdgeInsets.only(top: 22, bottom: 10),
        child: Row(
          children: [
            Icon(icon, size: 18, color: _teal),
            const SizedBox(width: 6),
            Text(text, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: _ink)),
          ],
        ),
      );

  Widget _emptyCard(String text) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: _line),
        ),
        child: Text(text, style: const TextStyle(fontSize: 12, color: _muted)),
      );

  Widget _itemCard({
    required IconData icon,
    required Color iconColor,
    required Color iconBg,
    required String title,
    required String body,
    Widget? action,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: iconBg, borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, size: 18, color: iconColor),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: _ink)),
                const SizedBox(height: 3),
                Text(body, style: const TextStyle(fontSize: 12, color: _muted, height: 1.35)),
                if (action != null) ...[const SizedBox(height: 4), action],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _aiCard() {
    final tips = _aiTips;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!aiTipsConfigured)
            const Text(
              "AI tips aren't set up in this build. The app needs a Gemini API key to use them.",
              style: TextStyle(fontSize: 12, color: _muted),
            )
          else ...[
            if (tips != null) ...[
              for (final tip in tips)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Padding(
                        padding: EdgeInsets.only(top: 2),
                        child: Icon(Icons.auto_awesome, size: 14, color: _teal),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(tip, style: const TextStyle(fontSize: 12.5, color: _ink, height: 1.4)),
                      ),
                    ],
                  ),
                ),
              Text(
                _aiTipsDate == _dateKey(DateTime.now()) ? "Written today by Google Gemini." : "Written by Google Gemini.",
                style: const TextStyle(fontSize: 10, color: _faint),
              ),
              const SizedBox(height: 10),
            ] else
              const Padding(
                padding: EdgeInsets.only(bottom: 10),
                child: Text(
                  "Get personalised energy-saving tips written by Google Gemini from this household's usage.",
                  style: TextStyle(fontSize: 12, color: _muted),
                ),
              ),
            if (_aiError != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(_aiError!, style: const TextStyle(fontSize: 12, color: Color(0xFFDC2626))),
              ),
            SizedBox(
              width: double.infinity,
              height: 42,
              child: OutlinedButton.icon(
                onPressed: _aiLoading ? null : _requestAiTips,
                style: OutlinedButton.styleFrom(
                  foregroundColor: _teal,
                  side: const BorderSide(color: Color(0xFF99D5CF)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
                ),
                icon: _aiLoading
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: _teal))
                    : const Icon(Icons.auto_awesome, size: 16),
                label: Text(
                  _aiLoading ? "Asking Gemini…" : (tips == null ? "Get AI tips" : "Refresh AI tips"),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              "Sends an anonymous usage summary (appliance types, rooms, kWh and pesos — no names or emails) to Google. "
              "Uses Gemini's free tier, so requests are limited.",
              style: TextStyle(fontSize: 10, color: _faint, height: 1.35),
            ),
          ],
        ],
      ),
    );
  }
}
