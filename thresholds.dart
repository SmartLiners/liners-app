import 'package:shared_preferences/shared_preferences.dart';

/// ספי ההתראה. ברירות המחדל לקוחות מה-GUI של הפרויקט.
class Thresholds {
  const Thresholds({
    this.pressureWarn = 24.5,
    this.pressureHigh = 49.1,
    this.dtWarn = 1.4,
    this.dtHigh = 2.2,
    this.humidWarn = 90,
    this.humidWarnMinutes = 10,
    this.humidHigh = 98,
    this.humidHighTemp = 35,
    this.wearHours = 8,
    this.demoMode = false,
  });

  final double pressureWarn; // kPa, ממוצע מעל -> כתום
  final double pressureHigh; // kPa, ממוצע מעל -> אדום
  final double dtWarn; // °C, ΔT מעל baseline -> כתום
  final double dtHigh; // °C -> אדום
  final double humidWarn; // %RH לאורך זמן -> כתום
  final double humidWarnMinutes; // כמה זמן מעל הסף עד אזהרה
  final double humidHigh; // %RH ...
  final double humidHighTemp; // ... יחד עם טמפ' מעל זה -> אדום
  final double wearHours; // זמן לבישה מקסימלי -> כתום
  final bool demoMode; // מצב הדגמה: זמן לבישה 2 דק', לחות 30 שנ'

  Duration get wearLimit =>
      demoMode ? const Duration(minutes: 2) : Duration(minutes: (wearHours * 60).round());

  Duration get humidDuration =>
      demoMode ? const Duration(seconds: 30) : Duration(seconds: (humidWarnMinutes * 60).round());

  Map<String, double> toMap() => {
        'pressureWarn': pressureWarn,
        'pressureHigh': pressureHigh,
        'dtWarn': dtWarn,
        'dtHigh': dtHigh,
        'humidWarn': humidWarn,
        'humidWarnMinutes': humidWarnMinutes,
        'humidHigh': humidHigh,
        'humidHighTemp': humidHighTemp,
        'wearHours': wearHours,
      };

  factory Thresholds.fromMap(Map<String, double> m, {required bool demoMode}) {
    const d = Thresholds();
    return Thresholds(
      pressureWarn: m['pressureWarn'] ?? d.pressureWarn,
      pressureHigh: m['pressureHigh'] ?? d.pressureHigh,
      dtWarn: m['dtWarn'] ?? d.dtWarn,
      dtHigh: m['dtHigh'] ?? d.dtHigh,
      humidWarn: m['humidWarn'] ?? d.humidWarn,
      humidWarnMinutes: m['humidWarnMinutes'] ?? d.humidWarnMinutes,
      humidHigh: m['humidHigh'] ?? d.humidHigh,
      humidHighTemp: m['humidHighTemp'] ?? d.humidHighTemp,
      wearHours: m['wearHours'] ?? d.wearHours,
      demoMode: demoMode,
    );
  }

  static Future<Thresholds> load() async {
    final p = await SharedPreferences.getInstance();
    final m = <String, double>{};
    for (final k in const Thresholds().toMap().keys) {
      final v = p.getDouble(k);
      if (v != null) m[k] = v;
    }
    return Thresholds.fromMap(m, demoMode: p.getBool('demoMode') ?? false);
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    for (final e in toMap().entries) {
      await p.setDouble(e.key, e.value);
    }
    await p.setBool('demoMode', demoMode);
  }
}
