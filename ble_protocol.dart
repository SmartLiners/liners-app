import 'dart:math' as math;

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'risk.dart';

/// המדידות שה-ESP32 שולח בשירותים התקניים.
enum Signal { pressure, tempForDt, humidity, shtTemp }

/// מזהי השירותים (תקניים + שירות LinerS) ופענוח הבתים.
class BleIds {
  static final Guid healthThermometer = Guid('1809');
  static const linersService = '4c494e45-5253-4000-8000-000000000001';
  static const linersStatus = '4c494e45-5253-4000-8000-000000000002';
  static const linersControl = '4c494e45-5253-4000-8000-000000000003';

  static bool is16(Guid g, String short) {
    final s = g.toString().toLowerCase();
    return s == short || s == '0000$short-0000-1000-8000-00805f9b34fb';
  }

  static bool is128(Guid g, String full) => g.toString().toLowerCase() == full;

  static Signal? signalFor(Guid c) {
    if (is16(c, '2a1c')) return Signal.tempForDt; // Temperature Measurement
    if (is16(c, '2a6d')) return Signal.pressure; // Pressure
    if (is16(c, '2a6f')) return Signal.humidity; // Humidity
    if (is16(c, '2a6e')) return Signal.shtTemp; // Temperature (ESS)
    return null;
  }

  /// ערך ביחידות האפליקציה: kPa, °C, %RH
  static double? parse(Signal s, List<int> d) {
    switch (s) {
      case Signal.tempForDt:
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
      case Signal.shtTemp:
        if (d.length < 2) return null;
        final raw = d[0] | (d[1] << 8);
        if (raw == 0x8000) return null;
        return (raw >= 0x8000 ? raw - 0x10000 : raw) / 100.0;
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
    if ((flags & 0x01) != 0) value = (value - 32) * 5 / 9;
    return value;
  }
}

/// מאפיין Alert Status של LinerS: הרמות שה-ESP32 חישב לפי טבלה 3.
class DeviceStatus {
  DeviceStatus({
    required this.overall,
    required this.pressure,
    required this.temperature,
    required this.humidity,
    required this.wear,
    required this.site,
    required this.baselineSet,
    required this.demoMode,
    required this.shtOk,
    required this.ntcOk,
    required this.dT,
    required this.pAvgKpa,
    required this.wearTime,
    required this.warnKpa,
    required this.highKpa,
  });

  final Level overall, pressure, temperature, humidity, wear;
  final int site;
  final bool baselineSet, demoMode, shtOk, ntcOk;
  final double? dT;
  final double pAvgKpa;
  final Duration wearTime;
  final double warnKpa, highKpa;

  String get siteName => const ['PT', 'PC', 'DT', 'OTHER'][site.clamp(0, 3)];

  static Level _lv(int x) => switch (x) {
        0 => Level.ok,
        1 => Level.warning,
        2 => Level.high,
        _ => Level.unknown,
      };

  static DeviceStatus? parse(List<int> d) {
    if (d.length < 20 || d[0] != 1) return null;
    int u16(int i) => d[i] | (d[i + 1] << 8);
    final rawDt = u16(8);
    final wearS = d[12] | (d[13] << 8) | (d[14] << 16) | (d[15] << 24);
    return DeviceStatus(
      overall: _lv(d[1]),
      pressure: _lv(d[2]),
      temperature: _lv(d[3]),
      humidity: _lv(d[4]),
      wear: _lv(d[5]),
      site: d[6],
      baselineSet: (d[7] & 1) != 0,
      demoMode: (d[7] & 2) != 0,
      shtOk: (d[7] & 4) != 0,
      ntcOk: (d[7] & 8) != 0,
      dT: rawDt == 0x8000 ? null : (rawDt >= 0x8000 ? rawDt - 0x10000 : rawDt) / 100.0,
      pAvgKpa: u16(10) / 10.0,
      wearTime: Duration(seconds: wearS),
      warnKpa: u16(16) / 10.0,
      highKpa: u16(18) / 10.0,
    );
  }
}
