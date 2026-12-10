/*
  Homesync smart plug firmware — ESP32 + PZEM-004T (v3.0) + relay,
  synced to Firebase Realtime Database.

  Libraries (install via Arduino IDE Library Manager):
    - "Firebase Arduino Client Library for ESP8266 and ESP32" by Mobizt
    - "PZEM-004T-v30" by Jakub Mandula
    - "WiFiManager" by tzapu (v2.0.x)

  WiFi setup (no credentials in this file):
    On first boot, or after "Reset WiFi" in the app, the plug has no saved
    network and opens its own open hotspot named "HomeSync-XXXX" (last 4
    characters of the Device ID). Join it from a phone, the setup page
    opens (or browse to 192.168.4.1), tap "Configure WiFi", pick the home
    network and enter its password. The page also shows the Device ID to
    type into the app's Add Appliance screen. The network is saved on the
    plug, which then restarts normally and keeps using it.

    If the saved network is unreachable at boot the plug keeps retrying
    it rather than reopening the hotspot, so a router outage doesn't
    leave the plug stuck in setup mode. Changing networks is done from
    the app (Edit Appliance > Reset WiFi), which sets
    devices/{DEVICE_ID}/wifiReset; the plug clears it, forgets its WiFi
    and restarts into the hotspot. If the plug can't get online at all,
    hold BOOT for 3 s while it's running (e.g. while it prints "Connecting
    to saved WiFi...") to do the same. Don't hold BOOT while pressing
    EN/RST: that boots into download mode instead.

  Wiring:
    PZEM-004T TX  -> ESP32 GPIO16 (RX2)
    PZEM-004T RX  -> ESP32 GPIO17 (TX2)
    PZEM-004T fed from mains via its own CT/voltage taps (see module datasheet)
    Relay IN      -> ESP32 GPIO26
    Relay VCC/GND -> 5V/GND (opto-isolated relay modules recommended)

  Firebase Realtime Database schema (must match lib/add_appliance.dart
  and lib/appliances.dart in the Homesync app):
    devices/{DEVICE_ID}/state/relay      bool    actual relay state   (this device writes)
    devices/{DEVICE_ID}/telemetry/*      number  power/voltage/etc.   (this device writes)
    devices/{DEVICE_ID}/command/relay    bool    desired relay state  (the app writes, this device listens)
    devices/{DEVICE_ID}/command/at       number  server time of that command (the app writes it with relay);
                                                  tells a new command apart from the same one being
                                                  replayed when the stream reconnects
    devices/{DEVICE_ID}/info             map     {name, room, type}   (the app writes, never touched here)
    devices/{DEVICE_ID}/ownerId          string  set by the app when a user claims this device
    devices/{DEVICE_ID}/history/{date}   number  kWh used on that calendar date (YYYY-MM-DD, local time),
                                                  this device writes it — the app's Report screen reads it
                                                  to build the daily/weekly/monthly usage chart
    devices/{DEVICE_ID}/hourly/{date}/{HH} number kWh used in that hour of that date (HH = "00".."23",
                                                  local time), this device writes it — the Report
                                                  screen's Hour view reads today's 24 values
    devices/{DEVICE_ID}/schedule         map     {enabled, days: {mon..sun}, startMinutes, endMinutes}
    devices/{DEVICE_ID}/limits           map     {maxWatts, maxDailyKwh}  (the app writes, this device reads)
    devices/{DEVICE_ID}/lifespan         map     {hours, usedHours, installedAt} for lights only. The app writes
                                                  hours/installedAt; this device adds the relay's ON time to
                                                  usedHours and files a "lifespan" alert at 10% left
    devices/{DEVICE_ID}/wifiReset        bool    true = forget WiFi and reopen the setup hotspot
                                                  (the app sets it, this device clears it)
    alerts/{OWNER_UID}/{ALERT_ID}        map     raised here when a limit is exceeded; the id is
                                                  "{DEVICE_ID}-{kind}-{YYYY-MM-DD}" so the same breach
                                                  can only ever be filed once a day
                                                  set by the app's Schedule screen, read-only here. Only
                                                  same-day windows are supported (startMinutes < endMinutes) —
                                                  this device turns the relay ON at startMinutes and OFF at
                                                  endMinutes on any enabled day, then leaves it alone for the
                                                  rest of the day, so a manual toggle in between sticks until
                                                  the next scheduled boundary.

  The app's "Add Appliance" screen only lets a user claim a device that
  already has a devices/{DEVICE_ID} node, so this firmware must publish
  at least once (see sendTelemetry) before the device ID can be added
  in the app.

  DEVICE_ID is derived from this ESP32's WiFi MAC address at boot (colons
  stripped, e.g. "AABBCCDDEEFF") rather than hardcoded, so every board gets
  a unique ID automatically. It's printed to Serial on startup — read it
  off the Serial Monitor once and type it into the app's Device ID field
  (or print it on a label/QR code for the physical plug).

  Relay response:
    The command stream's callback runs in the Firebase library's own task,
    in parallel with loop(). It only drives the relay pin, which is
    instant, and marks the new state as unconfirmed. loop() then writes
    state/relay (the app's confirmation) over its own connection,
    stateFbdo, retrying every second until it succeeds. The pending
    confirmation is also checked between each of loop()'s slower steps
    (PZEM read, telemetry upload, schedule and limit checks), so it never
    waits behind a whole loop pass.

    That's three TLS sessions (fbdo, streamFbdo, stateFbdo). The free heap
    is printed after start-up; below ~30 KB the board may start failing
    requests.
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

// ---------------- USER CONFIG ----------------
// WiFi is no longer set here: it's entered through the setup hotspot
// (see the top of this file).
#define SETUP_AP_PREFIX   "HomeSync-"

#define API_KEY           "AIzaSyDjk93m1qry_vN5GJisTzv354B5_dJuqPc"
#define DATABASE_URL      "https://homesync-386ee-default-rtdb.asia-southeast1.firebasedatabase.app/"

// Create a dedicated Firebase Auth user for devices (e.g. in the Firebase
// console under Authentication > Users) and put its credentials here.
// Your RTDB security rules must allow this user to read/write "devices/*".
#define DEVICE_AUTH_EMAIL    "device@homesync.local"
#define DEVICE_AUTH_PASSWORD "123456"

#define RELAY_PIN         26
#define RELAY_ACTIVE_LOW  true             // most relay modules switch ON when the pin is driven LOW

#define PZEM_RX_PIN       16   // ESP32 RX2 <- PZEM TX
#define PZEM_TX_PIN       17   // ESP32 TX2 -> PZEM RX

#define BOOT_BUTTON_PIN    0   // hold at power-on to forget WiFi and reopen the hotspot

#define TELEMETRY_INTERVAL_MS 3000
#define HISTORY_INTERVAL_MS   60000  // how often to update today's running kWh total
#define SCHEDULE_FETCH_INTERVAL_MS 15000 // how often to re-read devices/{id}/schedule (picks up app edits)
#define SCHEDULE_EVAL_INTERVAL_MS  1000  // how often to compare the clock against the cached schedule
#define LIFESPAN_INTERVAL_MS  60000  // how often to add the light's on-time to lifespan/usedHours
#define LIMITS_INTERVAL_MS    60000  // how often to re-read devices/{id}/limits
#define WIFI_RESET_INTERVAL_MS 10000 // how often to check devices/{id}/wifiReset
#define RELAY_CONFIRM_RETRY_MS 1000  // wait between attempts after a failed state/relay write

#define GMT_OFFSET_SEC   (8 * 3600) // Asia/Manila, UTC+8 — change for your timezone
#define DST_OFFSET_SEC   0
// ----------------------------------------------

PZEM004Tv30 pzem(Serial2, PZEM_RX_PIN, PZEM_TX_PIN);

FirebaseData fbdo;        // loop()'s general reads/writes
FirebaseData streamFbdo;  // devices/{id}/command/relay stream
FirebaseData stateFbdo;   // devices/{id}/state/relay confirmations only
FirebaseAuth auth;
FirebaseConfig config;

WiFiManager wifiManager;
unsigned long lastWifiResetMs = 0;

// Written from both the stream task and loop(), hence volatile.
volatile bool relayState = false;
volatile bool relayStateDirty = false;   // relayState not yet written to state/relay
unsigned long lastRelayConfirmFailMs = 0; // 0 = last attempt succeeded
unsigned long lastTelemetryMs = 0;
unsigned long lastHistoryMs = 0;
unsigned long lastScheduleFetchMs = 0;
unsigned long lastScheduleEvalMs = 0;
unsigned long lastLimitsMs = 0;
String deviceId; // set in setup() from the WiFi MAC address

// High-consumption limits, re-read from the database so the app can
// change them without this device being re-flashed. 0 means "no limit",
// which is also what an unset value reads back as.
float maxWatts = 0;
float maxDailyKwh = 0;
String ownerUid;    // devices/{id}/ownerId — the household alerts are filed under
String deviceName;  // devices/{id}/info/name — so an alert reads as a name, not a MAC

// One alert per kind per day. Without this a sustained overload would
// file an alert every telemetry cycle, i.e. every three seconds.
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

float lastEnergyReading = NAN;   // most recent successful pzem.energy() reading
String currentDay;               // "YYYY-MM-DD" this device is currently logging against
float dayStartEnergy = 0;        // cumulative energy reading at the start of currentDay
bool dayBaselineReady = false;   // false until dayStartEnergy means something

String currentHourDate;          // "YYYY-MM-DD" of the hour being logged
int currentHour = -1;            // 0..23, -1 until the first hourly baseline is set
float hourStartEnergy = 0;       // cumulative energy reading at the start of currentHour

// Reads the WiFi station MAC straight from eFuse. WiFi.macAddress() can't
// be used here: on esp32 core 3.x it returns 00:00:00:00:00:00 until the
// WiFi driver has fully started, which gave every board the same ID.
String macToDeviceId() {
  uint8_t mac[6];
  esp_read_mac(mac, ESP_MAC_WIFI_STA);
  char buf[13];
  snprintf(buf, sizeof(buf), "%02X%02X%02X%02X%02X%02X",
           mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
  return String(buf); // e.g. "AABBCCDDEEFF"
}

String devicePath(const String &suffix) {
  return String("devices/") + deviceId + "/" + suffix;
}

// Returns today's date as "YYYY-MM-DD" in local time, or "" if the clock
// hasn't synced with NTP yet.
String getDateString() {
  struct tm timeinfo;
  if (!getLocalTime(&timeinfo, 1000)) {
    return "";
  }
  char buf[11];
  strftime(buf, sizeof(buf), "%Y-%m-%d", &timeinfo);
  return String(buf);
}

// Sets dayStartEnergy so that (currentEnergy - dayStartEnergy) equals kWh
// used so far today. If Firebase already has a partial total for today
// (e.g. this device rebooted mid-day), that's recovered instead of
// restarting the day's count from zero.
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

// Path of one hour's slot, e.g. "hourly/2026-11-13/09".
String hourlyPath(const String &date, int hour) {
  char hh[3];
  snprintf(hh, sizeof(hh), "%02d", hour);
  return "hourly/" + date + "/" + String(hh);
}

// Reads the local date and hour. Returns false if the clock isn't synced.
bool getDateAndHour(String &date, int &hour) {
  struct tm timeinfo;
  if (!getLocalTime(&timeinfo, 1000)) return false;
  char buf[11];
  strftime(buf, sizeof(buf), "%Y-%m-%d", &timeinfo);
  date = String(buf);
  hour = timeinfo.tm_hour;
  return true;
}

// Same idea as initDailyBaseline, for the current hour: recovers any
// partial total already logged this hour so a reboot doesn't reset it.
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

// Publishes this hour's kWh-so-far. When the hour changes, the finished
// hour gets one last write with its final total before the new hour
// starts counting, so usage between the last update and the change of
// hour isn't lost.
void updateHourly(float currentEnergy) {
  String date;
  int hour;
  if (!getDateAndHour(date, hour)) return; // clock not synced yet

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
  if (hourKwh < 0) hourKwh = 0; // guards against a PZEM counter reset

  if (!Firebase.RTDB.setFloat(&fbdo, devicePath(hourlyPath(currentHourDate, currentHour)), hourKwh)) {
    Serial.println("Hourly update failed: " + fbdo.errorReason());
  }
}

// Publishes today's kWh-so-far, rolling the baseline over whenever the
// local calendar date changes.
void updateHistory(float currentEnergy) {
  String today = getDateString();
  if (today == "") return; // clock not synced yet, skip this cycle

  if (today != currentDay) {
    currentDay = today;
    dayStartEnergy = currentEnergy;
    dayBaselineReady = true;
  }

  float todayKwh = currentEnergy - dayStartEnergy;
  if (todayKwh < 0) todayKwh = 0; // guards against a PZEM counter reset

  if (!Firebase.RTDB.setFloat(&fbdo, devicePath("history/" + currentDay), todayKwh)) {
    Serial.println("History update failed: " + fbdo.errorReason());
  }
}

// Re-reads the limits, the owner and the display name. All three are
// the app's to change at any time, so they're polled rather than read
// once at boot.
void refreshLimits() {
  maxWatts = Firebase.RTDB.getFloat(&fbdo, devicePath("limits/maxWatts")) ? fbdo.floatData() : 0;
  publishRelayState();
  maxDailyKwh = Firebase.RTDB.getFloat(&fbdo, devicePath("limits/maxDailyKwh")) ? fbdo.floatData() : 0;
  publishRelayState();
  ownerUid = Firebase.RTDB.getString(&fbdo, devicePath("ownerId")) ? fbdo.stringData() : String("");
  publishRelayState();
  deviceName = Firebase.RTDB.getString(&fbdo, devicePath("info/name")) ? fbdo.stringData() : String("");
}

// Files one alert under the owning household.
//
// The id is derived from the device, the kind and today's date rather
// than pushed, so it names the same slot every time. The security rules
// only allow a create where nothing exists yet, which makes a repeat
// write harmlessly fail — that's also what stops this device and the
// app from double-reporting the same breach.
void raiseAlert(const char *kind, float value, float limit) {
  String today = getDateString();
  if (today == "") return; // clock not synced yet
  fileAlert(deviceId + "-" + String(kind) + "-" + today, kind, value, limit);
}

// Writes one alert at alerts/{owner}/{alertId}. The rules only allow a
// create, so filing an id that already exists is a harmless no-op.
void fileAlert(const String &alertId, const char *kind, float value, float limit) {
  if (ownerUid == "") return; // unclaimed plug: nowhere to file it

  String path = "alerts/" + ownerUid + "/" + alertId;

  FirebaseJson json;
  json.set("at/.sv", "timestamp"); // resolved by the server, like the app does
  json.set("deviceId", deviceId);
  json.set("deviceName", deviceName.length() ? deviceName : deviceId);
  json.set("kind", kind);
  json.set("value", value);
  json.set("limit", limit);
  json.set("acknowledged", false);

  if (Firebase.RTDB.setJSON(&fbdo, path, &json)) {
    Serial.printf("Alert raised: %s %.2f over %.2f\n", kind, value, limit);
  } else {
    // Expected whenever this breach is already on record for today.
    Serial.println("Alert not filed: " + fbdo.errorReason());
  }
}

// Compares the latest readings against the limits. Called from the
// telemetry cycle, so a power spike is caught within a few seconds.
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

  // Without a baseline, todayKwh would be the meter's lifetime total
  // rather than today's use, and would trip any budget immediately.
  if (!dailyAlertFired && dayBaselineReady && maxDailyKwh > 0 && todayKwh > maxDailyKwh) {
    dailyAlertFired = true;
    raiseAlert("daily", todayKwh, maxDailyKwh);
  }
}

// ---------------- LIGHT LIFESPAN ----------------
// For a light with a rated lifespan (devices/{id}/lifespan, set in the
// app), counts the time the relay is ON and adds it to usedHours once a
// minute. When 10% or less is left, one alert is filed for that bulb:
// its id ends in installedAt, so it fires once per bulb, and the app's
// "I replaced the bulb" (which resets installedAt) re-arms it.

// Adds the time since the last tick to lifespanOnMs if the relay is on.
// Cheap, so it runs every loop pass.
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

// ---------------- SCHEDULE ----------------
// The relay is flipped only at the window's two boundaries (start / end),
// at most once each per day. Between them nothing is re-asserted, so a
// manual toggle from the app in the middle of the window sticks until the
// next boundary — the schedule only acts at the edges, it doesn't fight you.
//
// Only same-day windows are supported: startMinutes must be < endMinutes.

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

  // Edited in the app: the fired flags belong to the old window, so re-arm
  // them for the new one. A start that has just come into effect fires now
  // (saving 18:00-22:00 at 19:00 turns it on), but an end that's already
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

// Compares the clock with the cached schedule. Makes no network calls, so
// it runs every second, even while Firebase is reconnecting.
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

void writeRelayPin(bool on) {
  bool pinLevel = RELAY_ACTIVE_LOW ? !on : on;
  digitalWrite(RELAY_PIN, pinLevel ? HIGH : LOW);
  relayState = on;
}

// Switches the relay now; the app's confirmation (state/relay) follows
// from publishRelayState(). Safe to call from the stream task: it makes
// no Firebase calls.
void setRelay(bool on) {
  writeRelayPin(on);
  relayStateDirty = true;
}

// Writes the relay's actual state to state/relay if it hasn't been yet.
// Called from loop() and between its slow steps. A failed write is
// retried after RELAY_CONFIRM_RETRY_MS rather than dropped.
void publishRelayState() {
  if (!relayStateDirty) return;
  if (lastRelayConfirmFailMs != 0 && millis() - lastRelayConfirmFailMs < RELAY_CONFIRM_RETRY_MS) return;
  if (!Firebase.ready()) return;

  // Clear the flag before reading the state: a command that lands during
  // the write sets it again and gets its own write next time.
  relayStateDirty = false;
  bool value = relayState;

  if (Firebase.RTDB.setBool(&stateFbdo, devicePath("state/relay"), value)) {
    lastRelayConfirmFailMs = 0;
    Serial.printf("Relay %s confirmed\n", value ? "ON" : "OFF");
  } else {
    relayStateDirty = true;
    lastRelayConfirmFailMs = millis();
    Serial.println("Relay state write failed, retrying: " + stateFbdo.errorReason());
  }
}

// Listens on devices/{id}/command. The app writes relay and at together,
// which arrives as one JSON event; an older app writing only relay
// arrives as a bare boolean at /relay and is applied as before.
void streamCallback(FirebaseStream data) {
  String path = data.dataPath();
  String type = data.dataType();

  if (path == "/relay" && type == "boolean") {
    setRelay(data.boolData());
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
  setRelay(on);
}

void streamTimeoutCallback(bool timeout) {
  if (timeout) {
    Serial.println("Command stream timed out, resuming...");
  }
  if (!streamFbdo.httpConnected()) {
    Serial.printf(
        "Command stream error, code: %d, reason: %s\n",
        streamFbdo.httpCode(), streamFbdo.errorReason().c_str());
  }
}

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

  publishRelayState(); // don't make a confirmation wait behind the upload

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

  // Same readings we just published, checked against the user's limits.
  float todayKwh = energy - dayStartEnergy;
  if (todayKwh < 0) todayKwh = 0;
  checkLimits(power, todayKwh);
}

// ---------------- WIFI SETUP ----------------

// Holding BOOT for BOOT_HOLD_MS while the firmware runs forgets WiFi and
// restarts into the setup hotspot. It has to be pressed AFTER start-up:
// held during a reset, BOOT puts the chip in download mode instead.
#define BOOT_HOLD_MS 3000
unsigned long bootPressedMs = 0;

void checkBootHold() {
  if (digitalRead(BOOT_BUTTON_PIN) != LOW) {
    bootPressedMs = 0;
    return;
  }
  if (bootPressedMs == 0) {
    bootPressedMs = millis();
    Serial.println("\nBOOT pressed: keep holding 3 s to reset WiFi");
    return;
  }
  if (millis() - bootPressedMs >= BOOT_HOLD_MS) {
    Serial.println("BOOT held: forgetting WiFi and restarting into the setup hotspot");
    wifiManager.resetSettings();
    delay(1000);
    ESP.restart();
  }
}

// Connects to the saved network, or opens the setup hotspot if there
// isn't one. Blocks until connected either way.
void connectWiFi() {
  if (!wifiManager.getWiFiIsSaved()) {
    runSetupPortal();
    return;
  }

  // A saved network: keep retrying it. Deliberately no fallback to the
  // hotspot here, so a router being down for a while doesn't strand the
  // plug in setup mode. Changing networks is done from the app.
  WiFi.begin();
  Serial.print("Connecting to saved WiFi");
  while (WiFi.status() != WL_CONNECTED) {
    checkBootHold();
    delay(300);
    Serial.print(".");
  }
  Serial.println("\nWiFi connected: " + WiFi.localIP().toString());
}

// Opens the "HomeSync-XXXX" hotspot and waits for the user to choose a
// network on the setup page. Restarts once the network is saved.
void runSetupPortal() {
  String apName = String(SETUP_AP_PREFIX) + deviceId.substring(deviceId.length() - 4);

  // Shown on the "Configure WiFi" page so the user can copy the Device ID
  // into the app. WiFiManager keeps a pointer to this, hence static.
  static String deviceIdHtml;
  deviceIdHtml =
      "<p style='margin:12px 0 4px'>Device ID (enter this in the HomeSync app):</p>"
      "<p style='font-size:1.4em;font-weight:bold;letter-spacing:1px;margin:0 0 12px'>" +
      deviceId + "</p>";
  static WiFiManagerParameter deviceIdInfo(deviceIdHtml.c_str());
  wifiManager.addParameter(&deviceIdInfo);

  wifiManager.setTitle("HomeSync Smart Plug");
  wifiManager.setConfigPortalTimeout(0); // stay open until set up
  wifiManager.setConnectTimeout(20);

  Serial.println("No WiFi saved. Join the hotspot \"" + apName +
                 "\" and open 192.168.4.1 to set it up.");

  if (wifiManager.startConfigPortal(apName.c_str())) {
    Serial.println("WiFi saved: " + WiFi.SSID());
  }
  // Start clean on the newly saved network (or retry the portal if it
  // somehow returned without one).
  delay(1000);
  ESP.restart();
}

// The app's "Reset WiFi" sets devices/{id}/wifiReset = true. The flag is
// cleared first so the plug doesn't loop on it after reconnecting, then
// the saved network is forgotten and the plug restarts into the hotspot.
void checkWifiReset() {
  if (!Firebase.RTDB.getBool(&fbdo, devicePath("wifiReset"))) return;
  if (!fbdo.boolData()) return;

  Serial.println("WiFi reset requested from the app");
  if (!Firebase.RTDB.deleteNode(&fbdo, devicePath("wifiReset"))) {
    Serial.println("Couldn't clear wifiReset: " + fbdo.errorReason());
    return; // try again next cycle rather than reset in a loop
  }
  wifiManager.resetSettings();
  delay(1000);
  ESP.restart();
}

void setup() {
  Serial.begin(115200);

  pinMode(RELAY_PIN, OUTPUT);
  writeRelayPin(false); // safe default before Firebase/WiFi are up

  WiFi.mode(WIFI_STA);
  deviceId = macToDeviceId();
  Serial.println("======================================");
  Serial.println("DEVICE ID (enter this in the Homesync app): " + deviceId);
  Serial.println("======================================");

  pinMode(BOOT_BUTTON_PIN, INPUT_PULLUP);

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

  // Establish today's kWh baseline (recovers any partial total already
  // logged today if this device is rebooting mid-day).
  float bootEnergy = pzem.energy();
  if (!isnan(bootEnergy)) {
    lastEnergyReading = bootEnergy;
    initDailyBaseline(bootEnergy);
    initHourlyBaseline(bootEnergy);
  }

  // Pick up any relay command left pending from before this device booted.
  // Its timestamp is remembered so the stream's first event (the same
  // command again) doesn't re-apply it over the schedule check below.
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
  publishRelayState();

  if (!Firebase.RTDB.beginStream(&streamFbdo, devicePath("command"))) {
    Serial.println("Command stream begin failed: " + streamFbdo.errorReason());
  }
  Firebase.RTDB.setStreamCallback(&streamFbdo, streamCallback, streamTimeoutCallback);

  refreshLimits(); // before the first telemetry cycle, so it can already alert
  lastLimitsMs = millis();

  sendTelemetry(); // publish once immediately so devices/{DEVICE_ID} exists right away
  lastTelemetryMs = millis();

  refreshSchedule();
  lastScheduleFetchMs = millis();
  evaluateSchedule(); // let a schedule immediately override the restored command above if needed
  lastScheduleEvalMs = millis();
  publishRelayState();

  Serial.printf("Free heap after start-up: %u bytes\n", ESP.getFreeHeap());
}

// publishRelayState() runs between every step so a relay confirmation
// waits for at most one Firebase request, not a whole loop pass.
void loop() {
  checkBootHold();

  // Outside Firebase.ready(): needs only the clock, so a boundary fires on
  // time even when the connection is down.
  if (millis() - lastScheduleEvalMs >= SCHEDULE_EVAL_INTERVAL_MS) {
    lastScheduleEvalMs = millis();
    evaluateSchedule();
  }
  tickLifespan();
  publishRelayState();

  if (Firebase.ready() && millis() - lastTelemetryMs > TELEMETRY_INTERVAL_MS) {
    lastTelemetryMs = millis();
    sendTelemetry();
    publishRelayState();
  }

  if (Firebase.ready() && millis() - lastHistoryMs > HISTORY_INTERVAL_MS) {
    lastHistoryMs = millis();
    if (!isnan(lastEnergyReading)) {
      updateHistory(lastEnergyReading);
      publishRelayState();
      updateHourly(lastEnergyReading);
      publishRelayState();
    }
  }

  if (Firebase.ready() && millis() - lastWifiResetMs > WIFI_RESET_INTERVAL_MS) {
    lastWifiResetMs = millis();
    checkWifiReset();
    publishRelayState();
  }

  if (Firebase.ready() && millis() - lastScheduleFetchMs > SCHEDULE_FETCH_INTERVAL_MS) {
    lastScheduleFetchMs = millis();
    refreshSchedule();
    evaluateSchedule(); // act on an edit straight away
    publishRelayState();
  }

  if (Firebase.ready() && millis() - lastLifespanMs > LIFESPAN_INTERVAL_MS) {
    lastLifespanMs = millis();
    updateLifespan();
    publishRelayState();
  }

  if (Firebase.ready() && millis() - lastLimitsMs > LIMITS_INTERVAL_MS) {
    lastLimitsMs = millis();
    refreshLimits();
    publishRelayState();
  }
}
