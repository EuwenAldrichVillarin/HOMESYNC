import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'insights.dart';

// ===================================================================
// AI TIPS — optional energy advice written by Google's Gemini API, on
// its free (rate-limited) tier.
//
// The key is NOT in the source. Put it in secrets.json at the project
// root (git-ignored):
//   {"GEMINI_API_KEY": "your-key"}
// and pass that file at build/run time:
//   flutter run --dart-define-from-file=secrets.json
//   flutter build apk --dart-define-from-file=secrets.json
// Optionally choose the model with a "GEMINI_MODEL" entry in the same file.
//
// Anything compiled into the app can be extracted from it, so treat the
// key as semi-public: restrict it to the Generative Language API in
// Google Cloud, and move this call to a server before a public release.
//
// Only an anonymous summary is sent: appliance types, rooms and kWh /
// peso figures. No names, emails or account IDs.
// ===================================================================

const String _apiKey = String.fromEnvironment('GEMINI_API_KEY');
// Aliases Google keeps pointed at its current models, so the app doesn't
// break each time a dated model is retired for new keys. Flash-Lite is
// plenty for a few short tips and answers fastest on the free tier; the
// full Flash model is the fallback when Lite is busy.
const String _model = String.fromEnvironment('GEMINI_MODEL', defaultValue: 'gemini-flash-lite-latest');
const String _fallbackModel = 'gemini-flash-latest';

bool get aiTipsConfigured => _apiKey.isNotEmpty;

class AiTipsException implements Exception {
  final String message;
  const AiTipsException(this.message);

  @override
  String toString() => message;
}

/// The numbers the AI is allowed to talk about. Built from the same
/// on-device analysis the rest of the Insights page shows, so the advice
/// can't contradict the screen.
Map<String, Object?> buildAiSummary(List<ApplianceUsage> appliances, DateTime now, double pesoPerKwh) {
  final forecast = forecastBill(appliances, now, pesoPerKwh);
  final weeks = {for (final w in compareWeeks(appliances, now)) w.appliance.id: w};
  final peak = peakHours(appliances, now);
  final anomalies = detectAnomalies(appliances, now);

  // Appliances are numbered rather than named so nothing personal leaves
  // the phone; the type and room are enough for useful advice.
  final ids = {for (int i = 0; i < appliances.length; i++) appliances[i].id: "appliance ${i + 1}"};

  double round(double v) => (v * 100).round() / 100;

  return {
    'country': 'Philippines',
    'currency': 'PHP',
    'pesoPerKwh': pesoPerKwh,
    if (forecast != null)
      'thisMonth': {
        'kwhSoFar': round(forecast.monthToDateKwh),
        'projectedKwh': round(forecast.projectedKwh),
        'projectedPesos': round(forecast.projectedCost),
        if (forecast.lastMonthKwh != null) 'lastMonthKwh': round(forecast.lastMonthKwh!),
      },
    if (peak != null) 'busiestThreeHours': {'startsAt': hourLabel(peak.startHour), 'shareOfWeek': round(peak.share)},
    'appliances': [
      for (final a in appliances)
        {
          'ref': ids[a.id],
          'type': a.type,
          if (a.room.isNotEmpty) 'room': a.room,
          'kwhLast7Days': round(weeks[a.id]?.lastWeek ?? 0),
          'kwhPrevious7Days': round(weeks[a.id]?.weekBefore ?? 0),
        },
    ],
    'unusualUsage': [
      for (final x in anomalies) {'ref': ids[x.appliance.id], 'what': x.headline},
    ],
  };
}

/// Asks Gemini for a few short tips. Throws [AiTipsException] with a
/// message fit to show the user.
Future<List<String>> fetchAiTips(Map<String, Object?> summary) async {
  if (!aiTipsConfigured) {
    throw const AiTipsException("AI tips aren't set up yet: the app was built without a Gemini API key.");
  }

  final prompt = '''
You are an energy-saving advisor inside HomeSync, a smart plug app used by households in the Philippines.
Below is this household's electricity usage summary as JSON.

Write 3 to 5 tips to lower their bill. Rules:
- Each tip is one or two short sentences, at most 35 words.
- Be specific to this data: mention the appliance type (and room if given), and peso amounts where useful.
- Only use numbers that are in the data or simple arithmetic on them. Never invent readings.
- Practical, friendly, no scolding. English.
- Output only the tips, one per line, each starting with "- ".

Data:
${jsonEncode(summary)}
''';

  // Busy (503), rate-limited (429) or slow on one model: try the next.
  // Free-tier load differs a lot between models, so a fallback usually
  // answers when the first choice is overloaded.
  final models = <String>{_model, _fallbackModel}.toList();
  late http.Response response;
  String? lastProblem;
  for (final model in models) {
    try {
      response = await _generate(model, prompt);
    } on TimeoutException {
      lastProblem = "Gemini took too long to answer (it's very busy right now). Try again in a minute.";
      continue;
    } catch (_) {
      throw const AiTipsException("Couldn't reach the AI service. Check your internet connection and try again.");
    }
    if (response.statusCode == 503) {
      lastProblem = "Gemini is very busy right now. Try again in a minute.";
      continue;
    }
    if (response.statusCode == 429) {
      lastProblem = "The free AI limit was reached for now. Try again in a minute.";
      continue;
    }
    lastProblem = null;
    break;
  }
  if (lastProblem != null) throw AiTipsException(lastProblem);

  if (response.statusCode == 401 || response.statusCode == 403) {
    throw const AiTipsException("The AI service rejected the request. Check that the Gemini API key is valid.");
  }
  if (response.statusCode == 400 || response.statusCode == 404) {
    // Google's own message says what was wrong (bad key, unknown model, ...).
    final reason = _errorMessage(response.body);
    throw AiTipsException(
      "The AI service couldn't handle the request${reason == null ? '' : ': $reason'}. "
      "Check GEMINI_API_KEY and GEMINI_MODEL in secrets.json.",
    );
  }
  if (response.statusCode != 200) {
    throw AiTipsException("The AI service had a problem (error ${response.statusCode}). Try again later.");
  }

  final text = _extractText(response.body);
  final tips = text
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.startsWith('- ') || line.startsWith('* ') || line.startsWith('• '))
      .map((line) => line.substring(2).trim().replaceAll('**', ''))
      .where((line) => line.isNotEmpty)
      .toList();
  if (tips.isEmpty) {
    throw const AiTipsException("The AI didn't return any tips. Try again in a moment.");
  }
  return tips;
}

Future<http.Response> _generate(String model, String prompt) {
  return http
      .post(
        Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent'),
        headers: {'Content-Type': 'application/json', 'x-goog-api-key': _apiKey},
        body: jsonEncode({
          'contents': [
            {
              'parts': [
                {'text': prompt},
              ],
            },
          ],
          // Roomy limit: newer models spend part of it "thinking" before
          // they write, and a tight cap cuts the tips off.
          'generationConfig': {'temperature': 0.4, 'maxOutputTokens': 2048},
        }),
      )
      .timeout(const Duration(seconds: 40));
}

String? _errorMessage(String body) {
  try {
    final message = jsonDecode(body)['error']?['message'];
    if (message is String && message.trim().isNotEmpty) {
      final firstLine = message.trim().split('\n').first.replaceFirst(RegExp(r'^\*\s*'), '');
      return firstLine.length > 140 ? '${firstLine.substring(0, 140)}…' : firstLine;
    }
  } catch (_) {}
  return null;
}

String _extractText(String body) {
  try {
    final json = jsonDecode(body);
    final parts = json['candidates']?[0]?['content']?['parts'];
    if (parts is List) {
      return parts.map((p) => p is Map && p['text'] is String ? p['text'] as String : '').join('\n');
    }
  } catch (_) {}
  return '';
}
