/*
 * LinerS_BLE.h - שידור נתוני החיישנים לאפליקציה בטלפון בפרוטוקול BLE תקני
 *
 * איך משלבים בקוד הקיים שלך:
 *   1. מעתיקים את הקובץ הזה לתיקייה של ה-sketch שלך (ליד קובץ ה-.ino)
 *   2. בראש הקוד:        #include "LinerS_BLE.h"
 *   3. בתוך setup():      linersBleBegin();
 *   4. בתוך loop(), כל 1-2 שניות:
 *        linersBleSend(pressureKpa, ntcSkinTempC, sht35HumidityPct, sht35TempC);
 *
 * פרוטוקול (שירותים תקניים של Bluetooth SIG):
 *   Health Thermometer Service    0x1809
 *     Temperature Measurement     0x2A1C  Indicate  טמפ' עור (NTC), IEEE-11073 FLOAT, °C
 *   Environmental Sensing Service 0x181A
 *     Pressure                    0x2A6D  Notify    לחץ ממשק, uint32, יחידות 0.1 Pa
 *     Humidity                    0x2A6F  Notify    לחות (SHT35), uint16, יחידות 0.01 %
 *     Temperature                 0x2A6E  Notify    טמפ' בתוך הליינר (SHT35), sint16, 0.01 °C
 *   Device Information Service    0x180A
 *     Manufacturer Name           0x2A29  Read
 */
#pragma once
#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

namespace liners {

static BLECharacteristic *skinTempChar = nullptr;
static BLECharacteristic *pressureChar = nullptr;
static BLECharacteristic *humidityChar = nullptr;
static BLECharacteristic *linerTempChar = nullptr;
static volatile bool connected = false;

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer *s) override { connected = true; }
  void onDisconnect(BLEServer *s) override {
    connected = false;
    BLEDevice::startAdvertising();  // לאפשר לטלפון להתחבר שוב
  }
};

static BLECharacteristic *makeChar(BLEService *svc, uint16_t uuid, uint32_t props) {
  BLECharacteristic *c = svc->createCharacteristic(BLEUUID(uuid), props);
  if (props & (BLECharacteristic::PROPERTY_NOTIFY | BLECharacteristic::PROPERTY_INDICATE)) {
    c->addDescriptor(new BLE2902());
  }
  return c;
}

// IEEE-11073 32-bit FLOAT: mantissa 24 ביט + exponent 8 ביט (כאן exponent = -2)
static void setTemperatureMeasurement(float celsius) {
  int32_t m = (int32_t)lroundf(celsius * 100.0f);
  uint8_t b[5] = {0x00,  // flags: צלזיוס
                  (uint8_t)(m & 0xFF), (uint8_t)((m >> 8) & 0xFF), (uint8_t)((m >> 16) & 0xFF),
                  (uint8_t)(int8_t)-2};
  skinTempChar->setValue(b, sizeof(b));
}

static void setPressure(float kPa) {
  if (kPa < 0) kPa = 0;
  uint32_t v = (uint32_t)lroundf(kPa * 10000.0f);  // kPa -> 0.1 Pa
  uint8_t b[4] = {(uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF), (uint8_t)((v >> 16) & 0xFF),
                  (uint8_t)((v >> 24) & 0xFF)};
  pressureChar->setValue(b, sizeof(b));
}

static void setHumidity(float pct) {
  uint16_t v = (uint16_t)constrain(lroundf(pct * 100.0f), 0L, 10000L);
  uint8_t b[2] = {(uint8_t)(v & 0xFF), (uint8_t)(v >> 8)};
  humidityChar->setValue(b, sizeof(b));
}

static void setEssTemperature(float celsius) {
  int16_t v = (int16_t)lroundf(celsius * 100.0f);
  uint8_t b[2] = {(uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF)};
  linerTempChar->setValue(b, sizeof(b));
}

}  // namespace liners

inline void linersBleBegin(const char *deviceName = "LinerS") {
  using namespace liners;
  BLEDevice::init(deviceName);
  BLEServer *server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  BLEService *hts = server->createService(BLEUUID((uint16_t)0x1809));
  skinTempChar = makeChar(hts, 0x2A1C, BLECharacteristic::PROPERTY_INDICATE);
  hts->start();

  BLEService *ess = server->createService(BLEUUID((uint16_t)0x181A));
  const uint32_t rn = BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY;
  pressureChar = makeChar(ess, 0x2A6D, rn);
  humidityChar = makeChar(ess, 0x2A6F, rn);
  linerTempChar = makeChar(ess, 0x2A6E, rn);
  ess->start();

  BLEService *dis = server->createService(BLEUUID((uint16_t)0x180A));
  BLECharacteristic *mfr = dis->createCharacteristic(BLEUUID((uint16_t)0x2A29),
                                                     BLECharacteristic::PROPERTY_READ);
  mfr->setValue("LinerS final project");
  dis->start();

  BLEAdvertising *adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(BLEUUID((uint16_t)0x1809));
  adv->addServiceUUID(BLEUUID((uint16_t)0x181A));
  adv->setScanResponse(true);
  BLEDevice::startAdvertising();
}

inline bool linersBleConnected() { return liners::connected; }

// מעבירים ערכים "גולמיים". את הממוצע, ה-ΔT וההחלטה ירוק/כתום/אדום מחשבת האפליקציה.
inline void linersBleSend(float pressureKpa, float skinTempC, float humidityPct, float linerTempC) {
  using namespace liners;
  if (!skinTempChar) return;  // לא נקרא linersBleBegin()
  setTemperatureMeasurement(skinTempC);
  setPressure(pressureKpa);
  setHumidity(humidityPct);
  setEssTemperature(linerTempC);
  if (connected) {
    skinTempChar->indicate();
    pressureChar->notify();
    humidityChar->notify();
    linerTempChar->notify();
  }
}
