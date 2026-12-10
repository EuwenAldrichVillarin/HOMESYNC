/*
  HomeSync smart plug + IR remote firmware: one ESP32 that is both a
  smart plug (PZEM-004T energy meter + relay) and an IR hub (HX1838
  receiver + IR LED), synced to Firebase Realtime Database.

  Meant for an appliance like an aircon: the relay cuts its power, the
  PZEM measures what it uses, and IR handles on/off, temperature and mode.
  The IR LED must have line of sight to the appliance, so mount it outside
  the plug's enclosure (a short lead is fine) and keep all IR wiring
  insulated from the mains side.

  It behaves exactly like esp32_smart_plug and esp32_ir_hub running side
  by side, under ONE ID, so the app needs no changes:
    - Add Appliance > Device ID                -> enter the ID
    - Edit Appliance > Remote Control > Hub ID -> enter the same ID

  Libraries (install via Arduino IDE Library Manager):
    - "Firebase Arduino Client Library for ESP8266 and ESP32" by Mobizt
    - "PZEM004Tv30" by Jakub Mandula
    - "IRremoteESP8266" by David Conran, Sebastien Warin, Mark Szabo, Ken Shirriff
    - "WiFiManager" by tzapu (v2.0.x)

  Board settings: "ESP32 Dev Module" with Tools > Partition Scheme >
  "Huge APP (3MB No OTA/1MB SPIFFS)". The sketch doesn't fit the default
  scheme. Checked with esp32 core 3.3.12, Firebase client 4.4.17,
  IRremoteESP8266 2.9.0, PZEM004Tv30 1.2.1 and WiFiManager 2.0.17.

  Wiring:
    PZEM-004T TX  -> ESP32 GPIO16 (RX2)
    PZEM-004T RX  -> ESP32 GPIO17 (TX2)
    PZEM-004T fed from mains via its own CT/voltage taps (see module datasheet)
    Relay IN      -> ESP32 GPIO26
    Relay VCC/GND -> 5V/GND (opto-isolated relay modules recommended)
    HX1838 VCC    -> ESP32 3V3   (keeps its output at 3.3 V, safe for the ESP32)
    HX1838 GND    -> ESP32 GND
    HX1838 OUT    -> ESP32 GPIO15
    IR LED        -> ESP32 GPIO4
      A bare 940 nm IR LED on a GPIO only reaches about a metre. For room
      range, drive it through an NPN transistor (e.g. 2N2222: GPIO4 ->
      1 kΩ -> base, emitter -> GND, collector -> LED cathode, LED anode ->
      ~47 Ω -> 5V). A KY-005 module's S pin connects to GPIO4 directly.

  WiFi setup: with no saved network the board opens the hotspot
  "HomeSync-XXXX" (last 4 characters of the ID). Join it, open
  192.168.4.1, pick the home network; the page shows the ID. To change
  networks later: Reset WiFi in the app (either the plug's or the hub's
  setting works), or hold BOOT while powering on.

  Firebase Realtime Database: the plug half uses devices/{ID}/... and the
  hub half uses hubs/{ID}/..., with exactly the schemas documented in
  esp32_smart_plug.ino and esp32_ir_hub.ino.

  Differences from running the two sketches separately:
    - IR recording no longer blocks. Telemetry, schedules and limit
      checks keep running during the 15-second recording window.
    - Relay commands from the stream are applied in loop() rather than
      inside the stream callback, so the two streams and the main loop
      never use the same Firebase connection at the same time.

  Two streams (relay command + IR command) plus one connection for
  normal reads/writes means three TLS sessions. The free heap is printed
  after start-up and with every status update; if it drops below ~30 KB
  the board may start failing requests.
*/

#include <Arduino.h>
#include <WiFi.h>
#include <esp_mac.h>
#include <time.h>
#include <PZEM004Tv30.h>
#include <WiFiManager.h>
#include <Firebase_ESP_Client.h>
#include <addons/TokenHelper.h>
#include <addons/RTDBHelper.h>
#include <IRremoteESP8266.h>
#include <IRrecv.h>
#include <IRsend.h>
#include <IRutils.h>

// ---------------- USER CONFIG ----------------
#define SETUP_AP_PREFIX   "HomeSync-"

#define API_KEY           "AIzaSyDjk93m1qry_vN5GJisTzv354B5_dJuqPc"
#define DATABASE_URL      "https://homesync-386ee-default-rtdb.asia-southeast1.firebasedatabase.app/"

// Same dedicated device account as the plugs and hubs.
#define DEVICE_AUTH_EMAIL    "device@homesync.local"
#define DEVICE_AUTH_PASSWORD "123456"

#define RELAY_PIN         26
#define RELAY_ACTIVE_LOW  true   // most relay modules switch ON when the pin is driven LOW
#define PZEM_RX_PIN       16     // ESP32 RX2 <- PZEM TX
#define PZEM_TX_PIN       17     // ESP32 TX2 -> PZEM RX
#define IR_RECV_PIN       15     // HX1838 OUT
#define IR_LED_PIN         4     // IR LED / transistor base / KY-005 S
#define BOOT_BUTTON_PIN    0     // hold at power-on to forget WiFi

#define TELEMETRY_INTERVAL_MS  3000
#define HISTORY_INTERVAL_MS    60000   // how often to update today's/this hour's kWh
#define SCHEDULE_FETCH_INTERVAL_MS 15000 // how often to re-read devices/{id}/schedule (picks up app edits)
#define SCHEDULE_EVAL_INTERVAL_MS  1000  // how often to compare the clock against the cached schedule
#define LIFESPAN_INTERVAL_MS   60000   // how often to add a light's on-time to lifespan/usedHours
#define LIMITS_INTERVAL_MS     60000   // how often to re-read limits, owner and name
#define WIFI_RESET_INTERVAL_MS 10000   // how often to check both wifiReset flags
#define STATUS_INTERVAL_MS     60000   // how often to write hubs/{id}/status

#define DEFAULT_CARRIER_KHZ 38
#define RECORD_WINDOW_MS    15000   // must match kIrRecordWindow in the app
#define COMMAND_MAX_AGE_MS  60000   // ignore IR commands older than this
#define REPEAT_GAP_MS       40      // pause between repeats of the same signal

// Aircon remotes send long messages, hence the large buffer and 50 ms
// end-of-message timeout (IRremoteESP8266's recommendation for aircons).
const uint16_t kCaptureBufferSize = 1024;
const uint8_t kCaptureTimeoutMs = 50;
const uint16_t kMinRawLength = 12;   // shorter captures are noise or "repeat" codes

#define GMT_OFFSET_SEC   (8 * 3600)  // Asia/Manila, UTC+8
#define DST_OFFSET_SEC   0
// ----------------------------------------------

PZEM004Tv30 pzem(Serial2, PZEM_RX_PIN, PZEM_TX_PIN);

FirebaseData fbdo;          // all normal reads/writes, used only from loop()/setup()
FirebaseData relayStream;   // devices/{id}/command
FirebaseData irStream;      // hubs/{id}/command
FirebaseAuth auth;
FirebaseConfig config;

WiFiManager wifiManager;
String deviceId;   // also the hub ID

IRrecv irrecv(IR_RECV_PIN, kCaptureBufferSize, kCaptureTimeoutMs, true);
IRsend irsend(IR_LED_PIN);
decode_results results;

unsigned long lastTelemetryMs = 0;
unsigned long lastHistoryMs = 0;
unsigned long lastScheduleFetchMs = 0;
unsigned long lastScheduleEvalMs = 0;
unsigned long lastLimitsMs = 0;
unsigned long lastWifiResetMs = 0;
unsigned long lastStatusMs = 0;

// ---- plug state ----
bool relayState = false;
volatile bool relayCommandPending = false;
volatile bool relayCommandValue = false;

float maxWatts = 0;
float maxDailyKwh = 0;
String ownerUid;
String deviceName;

String alertLatchedDate;
bool powerAlertFired = false;
bool dailyAlertFired = false;

// Server timestamp (command/at) of the last relay command applied. A
// stream reconnect re-sends the current command; if its timestamp matches
// this, it's a replay of something already acted on and is ignored, so it
// can't undo a schedule switch made since. 0 = unknown.
volatile double lastCommandAt = 0;

// Local copy of devices/{id}/schedule. It's re-read every
// SCHEDULE_FETCH_INTERVAL_MS but compared with the clock every second,
// with no network involved, so a boundary fires within about a second.
struct CachedSchedule {
  bool enabled = false;
  uint8_t days = 0;   // bit n set = runs on tm_wday n (0 = Sunday)
  int startMin = -1;
  int endMin = -1;
};
// Light lifespan: ms the relay has been ON and not yet added to
// devices/{id}/lifespan/usedHours.
unsigned long lifespanOnMs = 0;
unsigned long lifespanTickMs = 0;
unsigned long lastLifespanMs = 0;
double lifespanAlertedFor = 0;   // installedAt of the bulb already alerted on

CachedSchedule schedule;
bool scheduleKnown = false;    // true once the schedule has been read at least once
int scheduleFiredDay = -1;     // tm_year * 1000 + tm_yday the fired flags below apply to
bool scheduleStartFired = false;
bool scheduleEndFired = false;

float lastEnergyReading = NAN;
String currentDay;
float dayStartEnergy = 0;
bool dayBaselineReady = false;

String currentHourDate;
int currentHour = -1;
float hourStartEnergy = 0;

// ---- IR state ----
// The stream callback only stores the command; loop() does the work.
volatile bool irCommandPending = false;
String cmdId;
String cmdAction;
String cmdPulses;
int cmdKhz = DEFAULT_CARRIER_KHZ;
int cmdRepeat = 1;
String lastHandledId;

// A recording in progress. loop() polls it, so nothing else stops.
bool recording = false;
String recordId;
unsigned long recordStartMs = 0;
bool recordOverflowed = false;

// ================= HELPERS =================

// Reads the WiFi station MAC straight from eFuse. WiFi.macAddress()
// returns 00:00:00:00:00:00 on esp32 core 3.x until WiFi has started.
String macToId() {
  uint8_t mac[6];
  esp_read_mac(mac, ESP_MAC_WIFI_STA);
  char buf[13];
  snprintf(buf, sizeof(buf), "%02X%02X%02X%02X%02X%02X",
           mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
  return String(buf);
}

String devicePath(const String &suffix) {
  return String("devices/") + deviceId + "/" + suffix;
}

String hubPath(const String &suffix) {
  return String("hubs/") + deviceId + "/" + suffix;
}

uint64_t nowMs() {
  time_t seconds;
  time(&seconds);
  return (uint64_t)seconds * 1000ULL;
}

String getDateString() {
  struct tm timeinfo;
  if (!getLocalTime(&timeinfo, 1000)) return "";
  char buf[11];
  strftime(buf, sizeof(buf), "%Y-%m-%d", &timeinfo);
  return String(buf);
}

bool getDateAndHour(String &date, int &hour) {
  struct tm timeinfo;
  if (!getLocalTime(&timeinfo, 1000)) return false;
  char buf[11];
  strftime(buf, sizeof(buf), "%Y-%m-%d", &timeinfo);
  date = String(buf);
  hour = timeinfo.tm_hour;
  return true;
}

String hourlyPath(const String &date, int hour) {
  char hh[3];
  snprintf(hh, sizeof(hh), "%02d", hour);
  return "hourly/" + date + "/" + String(hh);
}

// ================= PLUG: RELAY =================

void writeRelayPin(bool on) {
  bool pinLevel = RELAY_ACTIVE_LOW ? !on : on;
  digitalWrite(RELAY_PIN, pinLevel ? HIGH : LOW);
  relayState = on;
}

void setRelay(bool on) {
  writeRelayPin(on);
  Firebase.RTDB.setBool(&fbdo, devicePath("state/relay"), relayState);
}

// Listens on devices/{id}/command. The app writes relay and at together,
// which arrives as one JSON event; an older app writing only relay
// arrives as a bare boolean at /relay and is applied as before.
void relayStreamCallback(FirebaseStream data) {
  String path = data.dataPath();
  String type = data.dataType();

  if (path == "/relay" && type == "boolean") {
    relayCommandValue = data.boolData();
    relayCommandPending = true;
    return;
  }
  if (path == "/at" && (type == "int" || type == "double" || type == "float")) {
    lastCommandAt = data.doubleData();
    return;
  }
  if (path != "/" || type != "json") return;

  FirebaseJson &json = data.jsonObject();
  FirebaseJsonData result;
  json.get(result, "relay");
  if (!result.success || result.type != "boolean") return;
  bool on = result.boolValue;

  json.get(result, "at");
  double at = result.success ? result.doubleValue : 0;
  if (at != 0 && at == lastCommandAt) return; // replayed after a reconnect: already applied

  lastCommandAt = at;
  relayCommandValue = on;
  relayCommandPending = true;
}

void relayStreamTimeoutCallback(bool timeout) {
  if (timeout) Serial.println("Relay stream timed out, resuming...");
  if (!relayStream.httpConnected()) {
    Serial.printf("Relay stream error, code: %d, reason: %s\n",
                  relayStream.httpCode(), relayStream.errorReason().c_str());
  }
}

void handlePendingRelay() {
  if (!relayCommandPending) return;
  relayCommandPending = false;
  setRelay(relayCommandValue);
}

// ================= PLUG: ENERGY HISTORY =================

// Recovers any partial total already logged today, so a reboot mid-day
// doesn't restart the day's count from zero.
void initDailyBaseline(float currentEnergy) {
  dayBaselineReady = true;
  currentDay = getDateString();
  if (currentDay == "") {
    dayStartEnergy = currentEnergy;
    return;
  }
  if (Firebase.RTDB.getFloat(&fbdo, devicePath("history/" + currentDay))) {
    dayStartEnergy = currentEnergy - fbdo.floatData();
  } else {
    dayStartEnergy = currentEnergy;
  }
}

void initHourlyBaseline(float currentEnergy) {
  String date;
  int hour;
  if (!getDateAndHour(date, hour)) return;
  currentHourDate = date;
  currentHour = hour;
  if (Firebase.RTDB.getFloat(&fbdo, devicePath(hourlyPath(date, hour)))) {
    hourStartEnergy = currentEnergy - fbdo.floatData();
  } else {
    hourStartEnergy = currentEnergy;
  }
}

// When the hour changes, the finished hour gets one last write with its
// final total before the new hour starts counting.
void updateHourly(float currentEnergy) {
  String date;
  int hour;
  if (!getDateAndHour(date, hour)) return;

  if (currentHour < 0) {
    initHourlyBaseline(currentEnergy);
  } else if (date != currentHourDate || hour != currentHour) {
    float finished = currentEnergy - hourStartEnergy;
    if (finished < 0) finished = 0;
    if (!Firebase.RTDB.setFloat(&fbdo, devicePath(hourlyPath(currentHourDate, currentHour)), finished)) {
      Serial.println("Hourly update failed: " + fbdo.errorReason());
    }
    currentHourDate = date;
    currentHour = hour;
    hourStartEnergy = currentEnergy;
  }

  float hourKwh = currentEnergy - hourStartEnergy;
  if (hourKwh < 0) hourKwh = 0;   // guards against a PZEM counter reset
  if (!Firebase.RTDB.setFloat(&fbdo, devicePath(hourlyPath(currentHourDate, currentHour)), hourKwh)) {
    Serial.println("Hourly update failed: " + fbdo.errorReason());
  }
}

void updateHistory(float currentEnergy) {
  String today = getDateString();
  if (today == "") return;

  if (today != currentDay) {
    currentDay = today;
    dayStartEnergy = currentEnergy;
    dayBaselineReady = true;
  }

  float todayKwh = currentEnergy - dayStartEnergy;
  if (todayKwh < 0) todayKwh = 0;
  if (!Firebase.RTDB.setFloat(&fbdo, devicePath("history/" + currentDay), todayKwh)) {
    Serial.println("History update failed: " + fbdo.errorReason());
  }
}

// ================= PLUG: LIMITS & ALERTS =================

void refreshLimits() {
  maxWatts = Firebase.RTDB.getFloat(&fbdo, devicePath("limits/maxWatts")) ? fbdo.floatData() : 0;
  maxDailyKwh = Firebase.RTDB.getFloat(&fbdo, devicePath("limits/maxDailyKwh")) ? fbdo.floatData() : 0;
  ownerUid = Firebase.RTDB.getString(&fbdo, devicePath("ownerId")) ? fbdo.stringData() : String("");
  deviceName = Firebase.RTDB.getString(&fbdo, devicePath("info/name")) ? fbdo.stringData() : String("");
}

// The id names the same slot each day, and the rules only allow creating
// it once, so a repeat write harmlessly fails.
void raiseAlert(const char *kind, float value, float limit) {
  String today = getDateString();
  if (today == "") return;
  fileAlert(deviceId + "-" + String(kind) + "-" + today, kind, value, limit);
}

// Writes one alert at alerts/{owner}/{alertId}. The rules only allow a
// create, so filing an id that already exists is a harmless no-op.
void fileAlert(const String &alertId, const char *kind, float value, float limit) {
  if (ownerUid == "") return;

  String path = "alerts/" + ownerUid + "/" + alertId;

  FirebaseJson json;
  json.set("at/.sv", "timestamp");
  json.set("deviceId", deviceId);
  json.set("deviceName", deviceName.length() ? deviceName : deviceId);
  json.set("kind", kind);
  json.set("value", value);
  json.set("limit", limit);
  json.set("acknowledged", false);

  if (Firebase.RTDB.setJSON(&fbdo, path, &json)) {
    Serial.printf("Alert raised: %s %.2f over %.2f\n", kind, value, limit);
  } else {
    Serial.println("Alert not filed: " + fbdo.errorReason());
  }
}

void checkLimits(float power, float todayKwh) {
  String today = getDateString();
  if (today == "") return;

  if (today != alertLatchedDate) {
    alertLatchedDate = today;
    powerAlertFired = false;
    dailyAlertFired = false;
  }

  if (!powerAlertFired && maxWatts > 0 && power > maxWatts) {
    powerAlertFired = true;
    raiseAlert("power", power, maxWatts);
  }
  if (!dailyAlertFired && dayBaselineReady && maxDailyKwh > 0 && todayKwh > maxDailyKwh) {
    dailyAlertFired = true;
    raiseAlert("daily", todayKwh, maxDailyKwh);
  }
}

// ================= PLUG: LIGHT LIFESPAN =================
// Same as esp32_smart_plug: counts the relay's ON time for a light with
// a rated lifespan, adds it to lifespan/usedHours once a minute, and
// files one alert per bulb when 10% or less is left.

void tickLifespan() {
  unsigned long now = millis();
  if (relayState) lifespanOnMs += now - lifespanTickMs;
  lifespanTickMs = now;
}

void updateLifespan() {
  tickLifespan();

  if (!Firebase.RTDB.get(&fbdo, devicePath("lifespan"))) {
    return; // network trouble: keep the on-time and add it next round
  }
  if (fbdo.dataType() != "json") {
    lifespanOnMs = 0; // no lifespan set (not a light): nothing to count
    return;
  }

  FirebaseJson &json = fbdo.jsonObject();
  FirebaseJsonData result;
  json.get(result, "hours");
  double hours = result.success ? result.doubleValue : 0;
  json.get(result, "usedHours");
  double used = result.success ? result.doubleValue : 0;
  json.get(result, "installedAt");
  double installedAt = result.success ? result.doubleValue : 0;

  if (hours <= 0 || installedAt <= 0) {
    lifespanOnMs = 0;
    return;
  }

  if (lifespanOnMs > 0) {
    double next = used + lifespanOnMs / 3600000.0;
    if (Firebase.RTDB.setDouble(&fbdo, devicePath("lifespan/usedHours"), next)) {
      used = next;
      lifespanOnMs = 0;
    } else {
      Serial.println("Lifespan update failed: " + fbdo.errorReason());
    }
  }

  double remaining = hours - used;
  if (remaining < 0) remaining = 0;
  if (remaining <= hours * 0.10 && installedAt != lifespanAlertedFor) {
    lifespanAlertedFor = installedAt;
    char id[80];
    snprintf(id, sizeof(id), "%s-lifespan-%.0f", deviceId.c_str(), installedAt);
    fileAlert(String(id), "lifespan", remaining, hours);
  }
}

// ================= PLUG: SCHEDULE =================

// Flips the relay only at the window's start and end, once each per day,
// so a manual toggle in between sticks until the next boundary. Only
// same-day windows are supported (startMinutes < endMinutes).

bool scheduleRunsOn(const CachedSchedule &s, int wday) {
  return s.enabled && (s.days & (1 << wday)) && s.startMin >= 0 && s.endMin > s.startMin;
}

// Re-reads devices/{id}/schedule into the cache. A failed read keeps the
// previous copy, so a network blip doesn't stop the schedule firing.
void refreshSchedule() {
  if (!Firebase.RTDB.get(&fbdo, devicePath("schedule"))) {
    Serial.println("Schedule read failed: " + fbdo.errorReason());
    return;
  }

  CachedSchedule next; // stays disabled if no schedule is saved
  if (fbdo.dataType() == "json") {
    FirebaseJson &json = fbdo.jsonObject();
    FirebaseJsonData result;

    json.get(result, "enabled");
    next.enabled = result.success && result.boolValue;

    static const char *dayKeys[7] = {"sun", "mon", "tue", "wed", "thu", "fri", "sat"};
    for (int i = 0; i < 7; i++) {
      json.get(result, String("days/") + dayKeys[i]);
      if (result.success && result.boolValue) next.days |= (1 << i);
    }

    json.get(result, "startMinutes");
    if (result.success) next.startMin = result.intValue;
    json.get(result, "endMinutes");
    if (result.success) next.endMin = result.intValue;
  }

  // Edited in the app: re-arm the fired flags for the new window. A start
  // that has just come into effect fires now, but an end that's already
  // past today isn't enforced retroactively.
  struct tm timeinfo;
  if (scheduleKnown && getLocalTime(&timeinfo, 10)) {
    int wday = timeinfo.tm_wday;
    int nowMin = timeinfo.tm_hour * 60 + timeinfo.tm_min;
    bool becameActive = !scheduleRunsOn(schedule, wday) && scheduleRunsOn(next, wday);
    if (becameActive || next.startMin != schedule.startMin || next.endMin != schedule.endMin) {
      scheduleStartFired = false;
      scheduleEndFired = nowMin >= next.endMin;
    }
  }

  schedule = next;
  scheduleKnown = true;
}

// Compares the clock with the cached schedule. Makes no network calls
// except setRelay()'s confirmation, so it runs every second.
void evaluateSchedule() {
  if (!scheduleKnown) return;

  struct tm timeinfo;
  if (!getLocalTime(&timeinfo, 10)) return;

  int dayKey = timeinfo.tm_year * 1000 + timeinfo.tm_yday;
  if (dayKey != scheduleFiredDay) {
    scheduleFiredDay = dayKey;
    scheduleStartFired = false;
    scheduleEndFired = false;
  }

  if (!scheduleRunsOn(schedule, timeinfo.tm_wday)) return;

  int nowMin = timeinfo.tm_hour * 60 + timeinfo.tm_min;

  if (!scheduleStartFired && nowMin >= schedule.startMin && nowMin < schedule.endMin) {
    scheduleStartFired = true;
    Serial.println("Schedule: window started, relay ON");
    setRelay(true);
  }
  if (!scheduleEndFired && nowMin >= schedule.endMin) {
    scheduleEndFired = true;
    Serial.println("Schedule: window ended, relay OFF");
    setRelay(false);
  }
}

// ================= PLUG: TELEMETRY =================

void sendTelemetry() {
  float voltage = pzem.voltage();
  float current = pzem.current();
  float power = pzem.power();
  float energy = pzem.energy();
  float frequency = pzem.frequency();
  float pf = pzem.pf();

  if (isnan(voltage)) {
    Serial.println("PZEM read error (check wiring)");
    return;
  }

  lastEnergyReading = energy;

  FirebaseJson json;
  json.set("power", power);
  json.set("voltage", voltage);
  json.set("current", current);
  json.set("energy", energy);
  json.set("frequency", frequency);
  json.set("pf", pf);

  if (Firebase.RTDB.updateNode(&fbdo, devicePath("telemetry"), &json)) {
    Serial.printf("Telemetry sent: %.1fW, %.1fV, %.2fA\n", power, voltage, current);
  } else {
    Serial.println("Telemetry send failed: " + fbdo.errorReason());
  }

  float todayKwh = energy - dayStartEnergy;
  if (todayKwh < 0) todayKwh = 0;
  checkLimits(power, todayKwh);
}

// ================= IR =================

void writeResult(const String &id, const char *status, const String &pulses, const String &message) {
  FirebaseJson json;
  json.set("id", id);
  json.set("status", status);
  if (pulses.length() > 0) json.set("pulses", pulses);
  if (message.length() > 0) json.set("message", message);
  json.set("at/.sv", "timestamp");
  if (!Firebase.RTDB.setJSON(&fbdo, hubPath("result"), &json)) {
    Serial.println("Result write failed: " + fbdo.errorReason());
  }
}

void startRecording(const String &id) {
  Serial.println("Recording IR...");
  irrecv.enableIRIn();
  irrecv.resume();   // drop anything captured before this command
  recording = true;
  recordId = id;
  recordStartMs = millis();
  recordOverflowed = false;
}

void stopRecording() {
  irrecv.disableIRIn();
  recording = false;
}

// Called every loop(). The receiver captures by interrupt into its own
// buffer and holds a finished message until resume(), so a slow loop
// iteration (e.g. a Firebase write) doesn't lose it.
void pollRecording() {
  if (!recording) return;

  if (irrecv.decode(&results)) {
    if (results.overflow) {
      recordOverflowed = true;
      irrecv.resume();
    } else if (results.rawlen >= kMinRawLength) {
      // Durations in microseconds, mark first.
      uint16_t *raw = resultToRawArray(&results);
      uint16_t length = getCorrectedRawLength(&results);
      String pulses;
      pulses.reserve(length * 6);
      for (uint16_t i = 0; i < length; i++) {
        if (i > 0) pulses += ',';
        pulses += String(raw[i]);
      }
      delete[] raw;
      String id = recordId;
      stopRecording();
      Serial.printf("Recorded %u durations (%s)\n", length, typeToString(results.decode_type).c_str());
      writeResult(id, "recorded", pulses, "");
      return;
    } else {
      irrecv.resume();   // noise or a "button held" repeat code
    }
  }

  if (millis() - recordStartMs >= RECORD_WINDOW_MS) {
    String id = recordId;
    bool overflowed = recordOverflowed;
    stopRecording();
    Serial.println("Nothing recognisable picked up");
    writeResult(id, "error", "",
                overflowed ? "That remote's signal was too long to record."
                           : "Nothing was picked up. Point the remote at the receiver from close by and press the button again.");
  }
}

void handleSend(const String &id, int khz, const String &pulses, int repeat) {
  static uint16_t durations[kCaptureBufferSize];
  uint16_t count = 0;
  int startIdx = 0;
  for (int i = 0; i <= (int)pulses.length() && count < kCaptureBufferSize; i++) {
    if (i == (int)pulses.length() || pulses[i] == ',') {
      long value = pulses.substring(startIdx, i).toInt();
      if (value > 0) durations[count++] = value > 65000 ? 65000 : value;
      startIdx = i + 1;
    }
  }
  if (count < 2) {
    writeResult(id, "error", "", "That button's recording is empty. Record it again.");
    return;
  }
  if (khz < 30 || khz > 60) khz = DEFAULT_CARRIER_KHZ;
  if (repeat < 1) repeat = 1;
  if (repeat > 5) repeat = 5;

  Serial.printf("Sending %u durations x%d at %d kHz\n", count, repeat, khz);
  for (int r = 0; r < repeat; r++) {
    if (r > 0) delay(REPEAT_GAP_MS);
    irsend.sendRaw(durations, count, khz);
  }
  writeResult(id, "sent", "", "");
}

void irStreamCallback(FirebaseStream data) {
  // Only whole-command writes matter; the app always sets the full node.
  if (data.dataType() != "json") return;
  FirebaseJson *json = data.jsonObjectPtr();
  FirebaseJsonData item;

  String id, action, pulses;
  int khz = DEFAULT_CARRIER_KHZ;
  int repeat = 1;
  double at = 0;

  if (json->get(item, "id")) id = item.stringValue;
  if (json->get(item, "action")) action = item.stringValue;
  if (json->get(item, "pulses")) pulses = item.stringValue;
  if (json->get(item, "khz")) khz = (int)(item.floatValue + 0.5);
  if (json->get(item, "repeat")) repeat = item.intValue;
  if (json->get(item, "at")) at = item.doubleValue;

  if (id.length() == 0 || id == lastHandledId) return;
  if (at > 0 && nowMs() > (uint64_t)at + COMMAND_MAX_AGE_MS) {
    Serial.println("Ignoring stale IR command " + id);
    lastHandledId = id;
    return;
  }

  cmdId = id;
  cmdAction = action;
  cmdPulses = pulses;
  cmdKhz = khz;
  cmdRepeat = repeat;
  irCommandPending = true;
}

void irStreamTimeoutCallback(bool timeout) {
  if (timeout) Serial.println("IR stream timed out, resuming...");
  if (!irStream.httpConnected()) {
    Serial.printf("IR stream error, code: %d, reason: %s\n",
                  irStream.httpCode(), irStream.errorReason().c_str());
  }
}

void handlePendingIrCommand() {
  if (!irCommandPending) return;
  irCommandPending = false;
  String id = cmdId;
  lastHandledId = id;

  // A new command ends any recording still waiting for a remote.
  if (recording) {
    String oldId = recordId;
    stopRecording();
    writeResult(oldId, "error", "", "Recording was cancelled by another command.");
  }

  if (cmdAction == "record") {
    startRecording(id);
  } else if (cmdAction == "send") {
    handleSend(id, cmdKhz, cmdPulses, cmdRepeat);
  } else {
    writeResult(id, "error", "", "Unknown command");
  }
}

void publishStatus() {
  FirebaseJson json;
  json.set("lastSeen/.sv", "timestamp");
  json.set("ip", WiFi.localIP().toString());
  if (!Firebase.RTDB.updateNode(&fbdo, hubPath("status"), &json)) {
    Serial.println("Status write failed: " + fbdo.errorReason());
  }
  Serial.printf("Free heap: %u bytes (lowest: %u)\n", ESP.getFreeHeap(), ESP.getMinFreeHeap());
}

// ================= WIFI =================

void runSetupPortal() {
  String apName = String(SETUP_AP_PREFIX) + deviceId.substring(deviceId.length() - 4);

  static String idHtml;
  idHtml =
      "<p style='margin:12px 0 4px'>Device ID (enter it in the HomeSync app as the Device ID "
      "and again as the Hub ID under Remote Control):</p>"
      "<p style='font-size:1.4em;font-weight:bold;letter-spacing:1px;margin:0 0 12px'>" +
      deviceId + "</p>";
  static WiFiManagerParameter idInfo(idHtml.c_str());
  wifiManager.addParameter(&idInfo);

  wifiManager.setTitle("HomeSync Smart Plug + IR");
  wifiManager.setConfigPortalTimeout(0);   // stay open until set up
  wifiManager.setConnectTimeout(20);

  Serial.println("No WiFi saved. Join the hotspot \"" + apName + "\" and open 192.168.4.1 to set it up.");
  if (wifiManager.startConfigPortal(apName.c_str())) {
    Serial.println("WiFi saved: " + WiFi.SSID());
  }
  delay(1000);
  ESP.restart();
}

// With a saved network, keep retrying it rather than reopening the
// hotspot, so a router outage doesn't strand the board in setup mode.
void connectWiFi() {
  if (!wifiManager.getWiFiIsSaved()) {
    runSetupPortal();
    return;
  }
  WiFi.begin();
  Serial.print("Connecting to saved WiFi");
  while (WiFi.status() != WL_CONNECTED) {
    delay(300);
    Serial.print(".");
  }
  Serial.println("\nWiFi connected: " + WiFi.localIP().toString());
}

// Returns true if the flag at `path` was set and has now been cleared.
bool takeResetFlag(const String &path) {
  if (!Firebase.RTDB.getBool(&fbdo, path)) return false;
  if (!fbdo.boolData()) return false;
  if (!Firebase.RTDB.deleteNode(&fbdo, path)) {
    Serial.println("Couldn't clear " + path + ": " + fbdo.errorReason());
    return false;   // try again next cycle rather than reset in a loop
  }
  return true;
}

// Reset WiFi from either the plug's or the hub's setting in the app.
void checkWifiReset() {
  if (!takeResetFlag(devicePath("wifiReset")) && !takeResetFlag(hubPath("wifiReset"))) return;
  Serial.println("WiFi reset requested from the app");
  wifiManager.resetSettings();
  delay(1000);
  ESP.restart();
}

// ================= SETUP / LOOP =================

void setup() {
  Serial.begin(115200);
  pinMode(BOOT_BUTTON_PIN, INPUT_PULLUP);

  pinMode(RELAY_PIN, OUTPUT);
  writeRelayPin(false);   // safe default before Firebase/WiFi are up

  irsend.begin();         // LED pin low (off) until a send
  irrecv.setUnknownThreshold(kMinRawLength);

  WiFi.mode(WIFI_STA);
  deviceId = macToId();
  Serial.println("======================================");
  Serial.println("DEVICE ID (use as both Device ID and Hub ID): " + deviceId);
  Serial.println("======================================");

  // BOOT held at power-on: forget WiFi and reopen the setup hotspot.
  if (digitalRead(BOOT_BUTTON_PIN) == LOW) {
    delay(2000);
    if (digitalRead(BOOT_BUTTON_PIN) == LOW) {
      Serial.println("BOOT held: forgetting WiFi");
      wifiManager.resetSettings();
    }
  }

  connectWiFi();

  configTime(GMT_OFFSET_SEC, DST_OFFSET_SEC, "pool.ntp.org", "time.nist.gov");
  Serial.print("Syncing time");
  struct tm timeinfo;
  while (!getLocalTime(&timeinfo, 1000)) {
    Serial.print(".");
  }
  Serial.println();

  config.api_key = API_KEY;
  config.database_url = DATABASE_URL;
  config.token_status_callback = tokenStatusCallback;
  auth.user.email = DEVICE_AUTH_EMAIL;
  auth.user.password = DEVICE_AUTH_PASSWORD;

  Firebase.begin(&config, &auth);
  Firebase.reconnectWiFi(true);

  Serial.print("Authenticating with Firebase");
  while (!Firebase.ready()) {
    delay(300);
    Serial.print(".");
  }
  Serial.println("\nFirebase ready");

  float bootEnergy = pzem.energy();
  if (!isnan(bootEnergy)) {
    lastEnergyReading = bootEnergy;
    initDailyBaseline(bootEnergy);
    initHourlyBaseline(bootEnergy);
  }

  // Pick up any relay command left pending from before this boot. Its
  // timestamp is remembered so the stream's first event (the same command
  // again) doesn't re-apply it over the schedule check below.
  bool bootRelay = false;
  if (Firebase.RTDB.get(&fbdo, devicePath("command")) && fbdo.dataType() == "json") {
    FirebaseJson &json = fbdo.jsonObject();
    FirebaseJsonData result;
    json.get(result, "relay");
    if (result.success && result.type == "boolean") bootRelay = result.boolValue;
    json.get(result, "at");
    if (result.success) lastCommandAt = result.doubleValue;
  }
  setRelay(bootRelay);

  refreshLimits();
  lastLimitsMs = millis();

  // Create devices/{id} and hubs/{id} right away so the app can add both.
  sendTelemetry();
  lastTelemetryMs = millis();
  publishStatus();
  lastStatusMs = millis();

  if (!Firebase.RTDB.beginStream(&relayStream, devicePath("command"))) {
    Serial.println("Relay stream begin failed: " + relayStream.errorReason());
  }
  Firebase.RTDB.setStreamCallback(&relayStream, relayStreamCallback, relayStreamTimeoutCallback);

  if (!Firebase.RTDB.beginStream(&irStream, hubPath("command"))) {
    Serial.println("IR stream begin failed: " + irStream.errorReason());
  }
  Firebase.RTDB.setStreamCallback(&irStream, irStreamCallback, irStreamTimeoutCallback);

  refreshSchedule();
  lastScheduleFetchMs = millis();
  evaluateSchedule();   // may override the restored relay command
  lastScheduleEvalMs = millis();

  Serial.printf("Start-up done. Free heap: %u bytes\n", ESP.getFreeHeap());
}

void loop() {
  pollRecording();   // needs no network, so it runs even while Firebase reconnects
  tickLifespan();    // likewise: the light keeps aging while offline

  if (!Firebase.ready()) return;

  handlePendingRelay();
  if (millis() - lastScheduleEvalMs >= SCHEDULE_EVAL_INTERVAL_MS) {
    lastScheduleEvalMs = millis();
    evaluateSchedule();
  }
  handlePendingIrCommand();

  if (millis() - lastTelemetryMs > TELEMETRY_INTERVAL_MS) {
    lastTelemetryMs = millis();
    sendTelemetry();
  }

  if (millis() - lastHistoryMs > HISTORY_INTERVAL_MS) {
    lastHistoryMs = millis();
    if (!isnan(lastEnergyReading)) {
      updateHistory(lastEnergyReading);
      updateHourly(lastEnergyReading);
    }
  }

  if (millis() - lastScheduleFetchMs > SCHEDULE_FETCH_INTERVAL_MS) {
    lastScheduleFetchMs = millis();
    refreshSchedule();
    evaluateSchedule();   // act on an edit straight away
  }

  if (millis() - lastLifespanMs > LIFESPAN_INTERVAL_MS) {
    lastLifespanMs = millis();
    updateLifespan();
  }

  if (millis() - lastLimitsMs > LIMITS_INTERVAL_MS) {
    lastLimitsMs = millis();
    refreshLimits();
  }

  if (millis() - lastStatusMs > STATUS_INTERVAL_MS) {
    lastStatusMs = millis();
    publishStatus();
  }

  if (millis() - lastWifiResetMs > WIFI_RESET_INTERVAL_MS) {
    lastWifiResetMs = millis();
    checkWifiReset();
  }
}
