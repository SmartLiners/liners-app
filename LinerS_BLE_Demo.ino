/*
 * LinerS BLE Demo - בדיקת האפליקציה בלי חיישנים
 *
 * הקוד שולח ערכים מדומים בתרחיש שחוזר כל 2 דקות:
 *   0-30 שנ'    ירוק  - הכל תקין
 *   30-50 שנ'   כתום  - לחץ מעל 24.5 kPa
 *   50-70 שנ'   אדום  - לחץ מעל 49.1 kPa
 *   70-90 שנ'   כתום  - ΔT של עור +1.6°C
 *   90-110 שנ'  אדום  - לחות 99% עם 35.5°C
 *   110-120 שנ' ירוק
 *
 * אחרי שהכל עובד, משלבים את LinerS_BLE.h בקוד האמיתי שלך (ההוראות בראש הקובץ).
 */
#include "LinerS_BLE.h"

const float BASE_SKIN = 32.0f;

void setup() {
  Serial.begin(115200);
  linersBleBegin("LinerS");
  Serial.println("LinerS demo: advertising over BLE");
}

float noise(float amp) { return random(-1000, 1001) / 1000.0f * amp; }

void loop() {
  uint32_t t = (millis() / 1000) % 120;

  float pressure = 15.0f + noise(2);
  float skin = BASE_SKIN + noise(0.1f);
  float humidity = 60.0f + noise(2);
  float linerT = 31.0f + noise(0.2f);

  if (t >= 30 && t < 50) pressure = 32.0f + noise(2);
  else if (t >= 50 && t < 70) pressure = 58.0f + noise(3);
  else if (t >= 70 && t < 90) skin = BASE_SKIN + 1.6f + noise(0.1f);
  else if (t >= 90 && t < 110) { humidity = 99.0f; linerT = 35.5f; }

  linersBleSend(pressure, skin, humidity, linerT);
  Serial.printf("t=%3lus  P=%.1f kPa  skin=%.2f C  RH=%.1f %%  T=%.1f C  %s\n",
                (unsigned long)t, pressure, skin, humidity, linerT,
                linersBleConnected() ? "[phone connected]" : "[waiting]");
  delay(1000);
}
