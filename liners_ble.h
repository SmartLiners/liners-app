/*
 * liners_ble.h - שכבת BLE של LinerS (ESP32-C6, Arduino-ESP32 core 3.x)
 *
 * שירותים תקניים (Bluetooth SIG):
 *   Health Thermometer   0x1809 / Temperature Measurement 0x2A1C (Indicate)
 *       הטמפרטורה שעליה מחושב ה-ΔT (NTC, ואם אין אז SHT35). IEEE-11073 FLOAT, °C
 *   Environmental Sensing 0x181A
 *       Pressure    0x2A6D (Notify)  לחץ רגעי,     uint32, 0.1 Pa
 *       Humidity    0x2A6F (Notify)  לחות SHT35,  uint16, 0.01 %
 *       Temperature 0x2A6E (Notify)  טמפ' SHT35,  sint16, 0.01 °C
 *   Device Information   0x180A / Manufacturer Name 0x2A29
 *
 * שירות ייעודי LinerS (128-bit), כי לרמת סיכון אין מאפיין תקני:
 *   Service       4c494e45-5253-4000-8000-000000000001
 *   Alert Status  4c494e45-5253-4000-8000-000000000002 (Read/Notify), 20 בתים little-endian:
 *      [0] version=1  [1] overall  [2] pressure  [3] temperature  [4] humidity  [5] wear
 *          (0=NORMAL 1=WARNING 2=HIGH)
 *      [6] site (0=PT 1=PC 2=DT 3=OTHER)
 *      [7] flags: bit0 baseline set, bit1 DEMO_MODE, bit2 SHT35 ok, bit3 NTC ok
 *      [8..9]   int16  dT x100 (0x8000 = עדיין אין baseline)
 *      [10..11] uint16 ממוצע לחץ x10 kPa
 *      [12..15] uint32 זמן לבישה בשניות
 *      [16..17] uint16 סף אזהרה x10 kPa   [18..19] uint16 סף סיכון x10 kPa
 *   Control       4c494e45-5253-4000-8000-000000000003 (Write): 'b' = baseline, 'r' = איפוס זמן לבישה
 */
#pragma once
#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

#define LINERS_SERVICE_UUID "4c494e45-5253-4000-8000-000000000001"
#define LINERS_STATUS_UUID  "4c494e45-5253-4000-8000-000000000002"
#define LINERS_CONTROL_UUID "4c494e45-5253-4000-8000-000000000003"

struct LinersStatus {
  uint8_t overall, pressure, temperature, humidity, wear;
  uint8_t site, flags;
  float dT;        // NAN אם אין baseline
  float pAvgKpa;
  uint32_t wearS;
  float warnKpa, highKpa;
};

namespace lble {
static BLECharacteristic *tempC_ = nullptr, *press_ = nullptr, *hum_ = nullptr, *shtT_ = nullptr;
static BLECharacteristic *status_ = nullptr;
static volatile bool connected_ = false;
static volatile char pendingCmd_ = 0;

static void put16(uint8_t *b, uint16_t v) { b[0] = v & 0xFF; b[1] = v >> 8; }
static void put32(uint8_t *b, uint32_t v) { for (int i = 0; i < 4; i++) b[i] = (v >> (8 * i)) & 0xFF; }

class ServerCb : public BLEServerCallbacks {
  void onConnect(BLEServer *) override { connected_ = true; }
  void onDisconnect(BLEServer *) override {
    connected_ = false;
    BLEDevice::startAdvertising();  // לאפשר לטלפון להתחבר שוב
  }
};

class ControlCb : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    auto v = c->getValue();
    if (v.length() > 0) pendingCmd_ = v[0];  // מטופל ב-loop, לא בתוך משימת ה-BLE
  }
};

static BLECharacteristic *make(BLEService *s, BLEUUID uuid, uint32_t props) {
  BLECharacteristic *c = s->createCharacteristic(uuid, props);
  if (props & (BLECharacteristic::PROPERTY_NOTIFY | BLECharacteristic::PROPERTY_INDICATE))
    c->addDescriptor(new BLE2902());
  return c;
}
}  // namespace lble

inline void linersBleBegin(const char *name = "LinerS") {
  using namespace lble;
  BLEDevice::init(name);
  BLEServer *srv = BLEDevice::createServer();
  srv->setCallbacks(new ServerCb());
  const uint32_t RN = BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY;

  BLEService *hts = srv->createService(BLEUUID((uint16_t)0x1809));
  tempC_ = make(hts, BLEUUID((uint16_t)0x2A1C), BLECharacteristic::PROPERTY_INDICATE);
  hts->start();

  BLEService *ess = srv->createService(BLEUUID((uint16_t)0x181A));
  press_ = make(ess, BLEUUID((uint16_t)0x2A6D), RN);
  hum_ = make(ess, BLEUUID((uint16_t)0x2A6F), RN);
  shtT_ = make(ess, BLEUUID((uint16_t)0x2A6E), RN);
  ess->start();

  BLEService *ls = srv->createService(BLEUUID(LINERS_SERVICE_UUID));
  status_ = make(ls, BLEUUID(LINERS_STATUS_UUID), RN);
  BLECharacteristic *ctl = ls->createCharacteristic(BLEUUID(LINERS_CONTROL_UUID),
                                                    BLECharacteristic::PROPERTY_WRITE);
  ctl->setCallbacks(new ControlCb());
  ls->start();

  BLEService *dis = srv->createService(BLEUUID((uint16_t)0x180A));
  dis->createCharacteristic(BLEUUID((uint16_t)0x2A29), BLECharacteristic::PROPERTY_READ)
     ->setValue("LinerS");
  dis->start();

  BLEAdvertising *adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(BLEUUID((uint16_t)0x1809));
  adv->addServiceUUID(BLEUUID((uint16_t)0x181A));
  adv->setScanResponse(true);
  BLEDevice::startAdvertising();
}

inline bool linersBleConnected() { return lble::connected_; }

// מחזיר פקודה שהתקבלה מהטלפון ('b' / 'r'), או 0 אם אין
inline char linersBleTakeCommand() {
  char c = lble::pendingCmd_;
  lble::pendingCmd_ = 0;
  return c;
}

inline void linersBleUpdate(float pressureNowKpa, float tempForDtC, float rhPct, float shtC,
                            const LinersStatus &s) {
  using namespace lble;
  if (!status_) return;  // לא נקרא linersBleBegin()

  // לחץ רגעי: kPa -> 0.1 Pa
  uint8_t pb[4];
  put32(pb, (uint32_t)lroundf(max(pressureNowKpa, 0.0f) * 10000.0f));
  press_->setValue(pb, 4);

  uint8_t hb[2];
  put16(hb, isnan(rhPct) ? 0xFFFF : (uint16_t)constrain(lroundf(rhPct * 100.0f), 0L, 10000L));
  hum_->setValue(hb, 2);

  uint8_t sb[2];
  put16(sb, isnan(shtC) ? 0x8000 : (uint16_t)(int16_t)lroundf(shtC * 100.0f));
  shtT_->setValue(sb, 2);

  bool haveTemp = !isnan(tempForDtC);
  if (haveTemp) {  // IEEE-11073 FLOAT, exponent -2
    int32_t m = (int32_t)lroundf(tempForDtC * 100.0f);
    uint8_t tb[5] = {0x00, (uint8_t)(m & 0xFF), (uint8_t)((m >> 8) & 0xFF),
                     (uint8_t)((m >> 16) & 0xFF), (uint8_t)(int8_t)-2};
    tempC_->setValue(tb, 5);
  }

  uint8_t st[20];
  st[0] = 1;
  st[1] = s.overall; st[2] = s.pressure; st[3] = s.temperature; st[4] = s.humidity; st[5] = s.wear;
  st[6] = s.site; st[7] = s.flags;
  put16(st + 8, isnan(s.dT) ? 0x8000 : (uint16_t)(int16_t)lroundf(s.dT * 100.0f));
  put16(st + 10, (uint16_t)constrain(lroundf(s.pAvgKpa * 10.0f), 0L, 65535L));
  put32(st + 12, s.wearS);
  put16(st + 16, (uint16_t)lroundf(s.warnKpa * 10.0f));
  put16(st + 18, (uint16_t)lroundf(s.highKpa * 10.0f));
  status_->setValue(st, 20);

  if (connected_) {
    status_->notify();
    press_->notify();
    hum_->notify();
    shtT_->notify();
    if (haveTemp) tempC_->indicate();
  }
}
