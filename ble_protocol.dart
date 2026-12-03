import 'dart:math' as math;

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

/// המדדים שה-ESP32 שולח.
enum Signal { pressure, skinTemp, humidity, linerTemp }

/// מזהי השירותים והמאפיינים התקניים (Bluetooth SIG) ופענוח הנתונים.
class BleIds {
  static final Guid healthThermometer = Guid('1809');
  static final Guid environmentalSensing = Guid('181A');

  static bool _is(Guid g, String short) {
    final s = g.toString().toLowerCase();
    return s == short || s == '0000$short-0000-1000-8000-00805f9b34fb';
  }

  static Signal? signalFor(Guid characteristic) {
    if (_is(characteristic, '2a1c')) return Signal.skinTemp; // Temperature Measurement
    if (_is(characteristic, '2a6d')) return Signal.pressure; // Pressure
    if (_is(characteristic, '2a6f')) return Signal.humidity; // Humidity
    if (_is(characteristic, '2a6e')) return Signal.linerTemp; // Temperature (ESS)
    return null;
  }

  /// מחזיר ערך ביחידות האפליקציה: kPa, °C, %RH
  static double? parse(Signal s, List<int> d) {
    switch (s) {
      case Signal.skinTemp:
        return _temperatureMeasurement(d);
      case Signal.pressure:
        if (d.length < 4) return null;
        final raw = d[0] | (d[1] << 8) | (d[2] << 16) | (d[3] << 24);
        return raw / 10000.0; // 0.1 Pa -> kPa
      case Signal.humidity:
        if (d.length < 2) return null;
        final raw = d[0] | (d[1] << 8);
        if (raw == 0xFFFF) return null;
        return raw / 100.0;
      case Signal.linerTemp:
        if (d.length < 2) return null;
        var raw = d[0] | (d[1] << 8);
        if (raw == 0x8000) return null;
        if ((raw & 0x8000) != 0) raw -= 0x10000;
        return raw / 100.0;
    }
  }

  /// Temperature Measurement (0x2A1C): flags + IEEE-11073 32-bit FLOAT
  static double? _temperatureMeasurement(List<int> d) {
    if (d.length < 5) return null;
    final flags = d[0];
    final raw = d[1] | (d[2] << 8) | (d[3] << 16);
    const special = {0x7FFFFF, 0x800000, 0x7FFFFE, 0x800002, 0x800001};
    if (special.contains(raw)) return null;
    final mantissa = (raw & 0x800000) != 0 ? raw - 0x1000000 : raw;
    final exponent = d[4] > 127 ? d[4] - 256 : d[4];
    var value = mantissa * math.pow(10, exponent).toDouble();
    if ((flags & 0x01) != 0) value = (value - 32) * 5 / 9; // פרנהייט -> צלזיוס
    return value;
  }
}
