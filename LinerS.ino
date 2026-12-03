/*
  LinerS – single-sensor prototype (ESP32-C6)
  Pressure ZD10-100 -> GPIO3 | NTC MF56 -> GPIO4 | SHT35 -> SDA 23, SCL 22
  Vibration motor -> GPIO2 | 3-pin buzzer -> GPIO21
  Thresholds: Table 3 of the LinerS engineering report.
  Serial 115200 – commands: b = baseline, r = reset wear time, c = calibration print
  Library: "Adafruit SHT31 Library"
  BLE: liners_ble.h (same folder) - phone app connects over Bluetooth LE, app commands: b / r
*/

#include <Wire.h>
#include <Adafruit_SHT31.h>
#include "liners_ble.h"   // BLE -> phone app

// ===================== SETTINGS =====================
#define DEMO_MODE 1   // 1 = short times for lab demo, 0 = real times from the report

enum Site { SITE_PT, SITE_PC, SITE_DT, SITE_OTHER };
const Site PRESSURE_SITE = SITE_PT;

const int PIN_PRESSURE = 3;
const int PIN_MOTOR    = 2;
const int PIN_SDA      = 23;
const int PIN_SCL      = 22;
const int PIN_BUZZER   = 21;
const int PIN_NTC      = 4;

// Buzzer: passive KY-006 module (needs a tone)
const bool BUZZER_PASSIVE    = true;
const bool BUZZER_ACTIVE_LOW = false;
const int  BUZZER_FREQ_HZ    = 2700;

// NTC thermistor
const float NTC_R25_OHM   = 10000.0;
const float NTC_BETA      = 3950.0;
const float NTC_FIXED_OHM = 10000.0;

// Pressure divider
const float R_FIXED_OHM = 10000.0;
const float VCC_MV      = 3300.0;

// !!! PLACEHOLDER – calibrate with known weights !!!
float CAL_SLOPE  = 0.125;
float CAL_OFFSET = 0.0;

const int MOTOR_DUTY = 255;

// ===================== THRESHOLDS (Table 3) =====================
struct PressureLimits { float warnKpa; float highKpa; const char* name; };
const PressureLimits LIMITS[] = {
  {24.5, 49.1, "PT"}, {24.4, 51.3, "PC"}, {37.1, 57.6, "DT"}, {24.4, 49.1, "OTHER"},
};
const float TEMP_WARN_DT = 1.4;
const float TEMP_HIGH_DT = 2.2;
const float HUM_WARN_RH  = 90.0;
const float HUM_HIGH_RH  = 98.0;
const float HUM_HIGH_T   = 34.0;

#if DEMO_MODE
const uint32_t PRESSURE_AVG_S = 5, BASELINE_DELAY_S = 20, BASELINE_AVG_S = 5;
const uint32_t TEMP_PERSIST_S = 5, HUM_WARN_S = 20, HUM_HIGH_S = 5, WEAR_LIMIT_S = 120;
#else
const uint32_t PRESSURE_AVG_S = 60, BASELINE_DELAY_S = 15UL*60, BASELINE_AVG_S = 60;
const uint32_t TEMP_PERSIST_S = 10UL*60, HUM_WARN_S = 3UL*3600, HUM_HIGH_S = 60, WEAR_LIMIT_S = 8UL*3600;
#endif

// ===================== INTERNALS =====================
enum Level { NORMAL = 0, WARNING = 1, HIGH_RISK = 2 };
const char* LEVEL_NAME[] = {"NORMAL", "WARNING", "HIGH"};

Adafruit_SHT31 sht;
bool shtOk = false;

const uint32_t P_SAMPLES = PRESSURE_AVG_S * 10;
float pBuf[600];
uint32_t pIdx = 0, pCount = 0;
float pSum = 0, pNowKpa = 0, pAvgKpa = 0, pMv = 0, pUs = 0;

float tempC = NAN, rh = NAN, ntcC = NAN, shtC = NAN;
float baseline = NAN, baseSum = 0;
uint32_t baseN = 0;
bool baselineRequested = false;

uint32_t tStart = 0, tWearStart = 0, lastP = 0, lastE = 0, patternStart = 0;
bool calPrint = false;
Level lvP = NORMAL, lvT = NORMAL, lvH = NORMAL, lvW = NORMAL, lvAll = NORMAL;

struct Persist {
  uint32_t since = 0; bool active = false;
  bool update(bool cond, uint32_t now, uint32_t needS) {
    if (!cond) { active = false; return false; }
    if (!active) { active = true; since = now; }
    return (now - since) >= needS * 1000UL;
  }
};
Persist tWarnP, tHighP, hWarnP, hHighP;

// ===================== PRESSURE =====================
float readPressureMv() {
  uint32_t s = 0;
  for (int i = 0; i < 16; i++) s += analogReadMilliVolts(PIN_PRESSURE);
  return s / 16.0;
}

float mvToKpa(float mv, float* uS) {
  if (mv < 15) { *uS = 0; return 0; }
  if (mv > VCC_MV - 15) mv = VCC_MV - 15;
  float rSensor = R_FIXED_OHM * (VCC_MV - mv) / mv;
  *uS = 1e6 / rSensor;
  float kpa = CAL_SLOPE * (*uS) + CAL_OFFSET;
  if (kpa < 0) kpa = 0;
  return kpa;
}

void samplePressure() {
  pMv = readPressureMv();
  pNowKpa = mvToKpa(pMv, &pUs);
  if (pCount == P_SAMPLES) pSum -= pBuf[pIdx]; else pCount++;
  pBuf[pIdx] = pNowKpa; pSum += pNowKpa;
  pIdx = (pIdx + 1) % P_SAMPLES;
  pAvgKpa = pSum / pCount;
  const PressureLimits& L = LIMITS[PRESSURE_SITE];
  if (pAvgKpa > L.highKpa) lvP = HIGH_RISK;
  else if (pAvgKpa > L.warnKpa) lvP = WARNING;
  else lvP = NORMAL;
}

// ===================== TEMPERATURE / HUMIDITY =====================
float readNtcC() {
  uint32_t s = 0;
  for (int i = 0; i < 16; i++) s += analogReadMilliVolts(PIN_NTC);
  float mv = s / 16.0;
  if (mv < 50 || mv > VCC_MV - 50) return NAN;
  float rNtc = NTC_FIXED_OHM * (VCC_MV - mv) / mv;
  float invT = 1.0 / 298.15 + log(rNtc / NTC_R25_OHM) / NTC_BETA;
  return 1.0 / invT - 273.15;
}

void sampleEnvironment(uint32_t now) {
  ntcC = readNtcC();
  if (shtOk) {
    float t = sht.readTemperature();
    float h = sht.readHumidity();
    if (!isnan(t) && !isnan(h)) { shtC = t; rh = h; }
  }
  tempC = !isnan(ntcC) ? ntcC : shtC;
  if (isnan(tempC)) return;

  uint32_t el = (now - tStart) / 1000;
  if (baselineRequested) {
    baseline = tempC; baselineRequested = false;
    tWarnP = Persist(); tHighP = Persist();
    Serial.printf("# baseline set manually: %.2f C\n", baseline);
  } else if (isnan(baseline) && el >= BASELINE_DELAY_S) {
    baseSum += tempC; baseN++;
    if (baseN >= BASELINE_AVG_S) {
      baseline = baseSum / baseN;
      Serial.printf("# baseline set: %.2f C\n", baseline);
    }
  }

  if (isnan(baseline)) lvT = NORMAL;
  else {
    float dT = tempC - baseline;
    bool high = tHighP.update(dT >= TEMP_HIGH_DT, now, TEMP_PERSIST_S);
    bool warn = tWarnP.update(dT >= TEMP_WARN_DT, now, TEMP_PERSIST_S);
    lvT = high ? HIGH_RISK : (warn ? WARNING : NORMAL);
  }

  bool hHigh = hHighP.update(rh >= HUM_HIGH_RH && tempC >= HUM_HIGH_T, now, HUM_HIGH_S);
  bool hWarn = hWarnP.update(rh >= HUM_WARN_RH, now, HUM_WARN_S);
  lvH = hHigh ? HIGH_RISK : (hWarn ? WARNING : NORMAL);
}

void updateWear(uint32_t now) {
  lvW = ((now - tWearStart) / 1000 > WEAR_LIMIT_S) ? WARNING : NORMAL;
}

// ===================== ALERTS =====================
void setMotor(bool on) { ledcWrite(PIN_MOTOR, on ? MOTOR_DUTY : 0); }

bool buzzerState = false;
void setBuzzer(bool on) {
  if (on == buzzerState) return;
  buzzerState = on;
  if (BUZZER_PASSIVE) ledcWriteTone(PIN_BUZZER, on ? BUZZER_FREQ_HZ : 0);
  else digitalWrite(PIN_BUZZER, (on != BUZZER_ACTIVE_LOW) ? HIGH : LOW);
}

// WARNING: 0.3 s every 10 s | HIGH: 1 s on / 1 s off
void updateAlerts(uint32_t now) {
  uint32_t t = now - patternStart;
  bool on = false;
  if (lvAll == WARNING)   on = (t % 10000) < 300;
  if (lvAll == HIGH_RISK) on = (t % 2000) < 1000;
  setMotor(on);
  setBuzzer(on);
}

// ===================== SERIAL =====================
void printCsv(uint32_t now) {
  float dT = (isnan(baseline) || isnan(tempC)) ? NAN : tempC - baseline;
  Serial.printf("%lu,%.1f,%.1f,%.2f,%.1f,%.2f,%lu,%s,%s,%s,%s,%s,%.2f,%.2f\n",
    (unsigned long)((now - tStart) / 1000), pNowKpa, pAvgKpa, tempC, rh, dT,
    (unsigned long)((now - tWearStart) / 1000),
    LEVEL_NAME[lvP], LEVEL_NAME[lvT], LEVEL_NAME[lvH], LEVEL_NAME[lvW], LEVEL_NAME[lvAll],
    ntcC, shtC);
  if (calPrint) Serial.printf("# CAL  mV=%.0f  conductance=%.1f uS  kPa(now)=%.1f\n", pMv, pUs, pNowKpa);
}

// same commands from Serial and from the phone app (BLE)
void handleCommand(char c) {
  if (c == 'b') baselineRequested = true;
  else if (c == 'r') { tWearStart = millis(); Serial.println("# wear time reset"); }
  else if (c == 'c') { calPrint = !calPrint; Serial.printf("# calibration print %s\n", calPrint ? "ON" : "OFF"); }
}

void handleSerial() {
  while (Serial.available()) handleCommand(Serial.read());
  char bc = linersBleTakeCommand();
  if (bc) handleCommand(bc);
}

// ===================== BLE (phone app) =====================
void sendBle(uint32_t now) {
  LinersStatus s;
  s.overall = lvAll; s.pressure = lvP; s.temperature = lvT; s.humidity = lvH; s.wear = lvW;
  s.site = PRESSURE_SITE;
  s.flags = (!isnan(baseline) ? 1 : 0) | (DEMO_MODE ? 2 : 0) | (shtOk ? 4 : 0) | (!isnan(ntcC) ? 8 : 0);
  s.dT = (isnan(baseline) || isnan(tempC)) ? NAN : tempC - baseline;
  s.pAvgKpa = pAvgKpa;
  s.wearS = (now - tWearStart) / 1000;
  s.warnKpa = LIMITS[PRESSURE_SITE].warnKpa;
  s.highKpa = LIMITS[PRESSURE_SITE].highKpa;
  linersBleUpdate(pNowKpa, tempC, rh, shtC, s);
}

// ===================== SETUP / LOOP =====================
void setup() {
  Serial.begin(115200);
  delay(1500);
  analogReadResolution(12);
  analogSetPinAttenuation(PIN_PRESSURE, ADC_11db);
  analogSetPinAttenuation(PIN_NTC, ADC_11db);

  ledcAttach(PIN_MOTOR, 1000, 8);
  if (BUZZER_PASSIVE) ledcAttach(PIN_BUZZER, BUZZER_FREQ_HZ, 8);
  else { pinMode(PIN_BUZZER, OUTPUT); digitalWrite(PIN_BUZZER, BUZZER_ACTIVE_LOW ? HIGH : LOW); }

  setMotor(true); setBuzzer(true); delay(200);
  setMotor(false); setBuzzer(false);

  Wire.begin(PIN_SDA, PIN_SCL);
  shtOk = sht.begin(0x44);
  if (!shtOk) Serial.println("# ERROR: SHT35 not found at 0x44 - check SDA=23, SCL=22, 3V3, GND");

  float n = readNtcC();
  if (isnan(n)) Serial.println("# NTC not detected on GPIO4 - using SHT35 temperature");
  else          Serial.printf("# NTC on GPIO4: %.2f C (used for dT)\n", n);

  Serial.printf("# LinerS single-sensor | site=%s | warn>%.1f kPa high>%.1f kPa | DEMO_MODE=%d\n",
                LIMITS[PRESSURE_SITE].name, LIMITS[PRESSURE_SITE].warnKpa, LIMITS[PRESSURE_SITE].highKpa, DEMO_MODE);
  Serial.println("time_s,p_kPa,p_avg_kPa,temp_C,rh_pct,dT_C,wear_s,lvl_P,lvl_T,lvl_H,lvl_W,ALERT,ntc_C,sht_C");
  linersBleBegin("LinerS");
  Serial.println("# BLE advertising as \"LinerS\"");
  tStart = tWearStart = lastP = lastE = millis();
}

void loop() {
  uint32_t now = millis();
  if (now - lastP >= 100)  { lastP += 100;  samplePressure(); }
  if (now - lastE >= 1000) { lastE += 1000; sampleEnvironment(now); updateWear(now); printCsv(now); sendBle(now); }

  int a = max((int)lvP, (int)lvT);
  int b = max((int)lvH, (int)lvW);
  Level newAll = (Level)max(a, b);
  if (newAll != lvAll) {
    lvAll = newAll;
    patternStart = now;
    Serial.printf("# ALERT LEVEL -> %s\n", LEVEL_NAME[lvAll]);
    sendBle(now);   // update the phone immediately
  }
  updateAlerts(now);
  handleSerial();
}