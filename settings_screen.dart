import 'package:flutter/material.dart';

import 'thresholds.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.initial});
  final Thresholds initial;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  static const _fields = <(String, String, String)>[
    ('pressureWarn', 'לחץ – סף אזהרה (כתום)', 'kPa'),
    ('pressureHigh', 'לחץ – סף סיכון גבוה (אדום)', 'kPa'),
    ('dtWarn', 'ΔT – סף אזהרה', '°C'),
    ('dtHigh', 'ΔT – סף סיכון גבוה', '°C'),
    ('humidWarn', 'לחות – סף אזהרה לאורך זמן', '%RH'),
    ('humidWarnMinutes', 'לחות – משך מעל הסף עד אזהרה', 'דקות'),
    ('humidHigh', 'לחות – סף סיכון גבוה', '%RH'),
    ('humidHighTemp', 'לחות – יחד עם טמפ\' מעל', '°C'),
    ('wearHours', 'זמן לבישה מקסימלי', 'שעות'),
  ];

  late final Map<String, TextEditingController> _c;
  late bool _demo;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load(widget.initial);
  }

  void _load(Thresholds t) {
    final m = t.toMap();
    _c = {for (final f in _fields) f.$1: TextEditingController(text: _fmt(m[f.$1]!))};
    _demo = t.demoMode;
  }

  String _fmt(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString();

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _resetDefaults() {
    final m = const Thresholds().toMap();
    setState(() {
      for (final f in _fields) {
        _c[f.$1]!.text = _fmt(m[f.$1]!);
      }
      _demo = false;
      _error = null;
    });
  }

  void _save() {
    final map = <String, double>{};
    for (final f in _fields) {
      final v = double.tryParse(_c[f.$1]!.text.trim().replaceAll(',', '.'));
      if (v == null || v < 0) {
        setState(() => _error = 'ערך לא תקין: ${f.$2}');
        return;
      }
      map[f.$1] = v;
    }
    if (map['pressureWarn']! >= map['pressureHigh']!) {
      setState(() => _error = 'סף האזהרה של הלחץ חייב להיות נמוך מסף הסיכון');
      return;
    }
    if (map['dtWarn']! >= map['dtHigh']!) {
      setState(() => _error = 'סף האזהרה של ΔT חייב להיות נמוך מסף הסיכון');
      return;
    }
    Navigator.of(context).pop(Thresholds.fromMap(map, demoMode: _demo));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ספי התראה'),
        actions: [
          TextButton(onPressed: _resetDefaults, child: const Text('ברירת מחדל')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SwitchListTile(
            title: const Text('מצב הדגמה (DEMO)'),
            subtitle: const Text('זמן לבישה: 2 דקות · לחות גבוהה: 30 שניות'),
            value: _demo,
            onChanged: (v) => setState(() => _demo = v),
          ),
          const SizedBox(height: 8),
          for (final f in _fields)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: TextField(
                controller: _c[f.$1],
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: f.$2,
                  suffixText: f.$3,
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(_error!, style: const TextStyle(color: Color(0xFFC62828))),
            ),
          FilledButton.icon(
            onPressed: _save,
            icon: const Icon(Icons.save),
            label: const Text('שמירה'),
          ),
        ],
      ),
    );
  }
}
