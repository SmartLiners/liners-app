import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'ble_protocol.dart';
import 'risk.dart';
import 'thresholds.dart';

enum LinkState { idle, scanning, connecting, connected, reconnecting }

class AlertEvent {
  AlertEvent(this.time, this.param, this.level, this.detail);
  final DateTime time;
  final String param;
  final Level level;
  final String detail;
}

/// אחראי על החיבור ל-ESP32, חישוב רמת הסיכון והתראות.
class Monitor extends ChangeNotifier {
  Monitor(this.thresholds);

  static const _native = MethodChannel('liners/alerts');
  static const pressureWindow = Duration(seconds: 10); // חלון לממוצע הלחץ
  static const staleAfter = Duration(seconds: 15); // אין נתונים -> אזהרה
  static const repeatHigh = Duration(minutes: 2); // חזרה על התראה אדומה

  Thresholds thresholds;
  LinkState state = LinkState.idle;
  String? deviceName;
  String? error;

  final Map<Signal, double> values = {};
  DateTime? lastPacket;
  double? baseline;
  DateTime? wearStart;

  Map<String, Finding> findings = {};
  Level overall = Level.unknown;
  final List<AlertEvent> events = [];

  final _alerts = StreamController<AlertEvent>.broadcast();
  Stream<AlertEvent> get alerts => _alerts.stream;

  final List<(DateTime, double)> _pressure = [];
  DateTime? _humidSince;
  final Map<String, Level> _lastLevel = {};
  final Map<String, DateTime> _lastHighAlert = {};

  BluetoothDevice? _device;
  final List<StreamSubscription<List<int>>> _dataSubs = [];
  StreamSubscription<BluetoothConnectionState>? _connSub;
  Timer? _tick;
  Timer? _reconnectTimer;
  bool _userDisconnect = false;

  Future<void> init() async {
    try {
      await _native.invokeMethod('requestPermission');
    } catch (_) {}
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _evaluate());
  }

  double? get pressureAvg {
    if (_pressure.isEmpty) return null;
    var sum = 0.0;
    for (final s in _pressure) {
      sum += s.$2;
    }
    return sum / _pressure.length;
  }

  Duration? get wornFor {
    final ws = wearStart;
    return ws == null ? null : DateTime.now().difference(ws);
  }

  // ---------------- חיבור ----------------

  Future<void> connect() async {
    error = null;
    _userDisconnect = false;
    if (!await FlutterBluePlus.isSupported) {
      error = 'הטלפון לא תומך ב-Bluetooth LE';
      _set(LinkState.idle);
      return;
    }
    if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
      try {
        await FlutterBluePlus.turnOn();
        await FlutterBluePlus.adapterState
            .where((s) => s == BluetoothAdapterState.on)
            .first
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        error = 'יש להפעיל Bluetooth בטלפון';
        _set(LinkState.idle);
        return;
      }
    }

    _set(LinkState.scanning);
    BluetoothDevice? found;
    final sub = FlutterBluePlus.onScanResults.listen((results) {
      if (results.isNotEmpty && found == null) {
        found = results.last.device;
        FlutterBluePlus.stopScan();
      }
    });
    try {
      await FlutterBluePlus.startScan(
        withServices: [BleIds.healthThermometer],
        timeout: const Duration(seconds: 12),
      );
      await FlutterBluePlus.isScanning.where((s) => !s).first;
    } catch (e) {
      error = 'שגיאה בסריקה: $e';
    }
    await sub.cancel();

    final d = found;
    if (d == null) {
      error ??= 'לא נמצא חיישן. יש לוודא שה-ESP32 דולק, קרוב, ולא מחובר למכשיר אחר.';
      _set(LinkState.idle);
      return;
    }
    await _connectTo(d);
  }

  Future<void> _connectTo(BluetoothDevice d) async {
    _device = d;
    deviceName = d.platformName.isNotEmpty ? d.platformName : d.remoteId.str;
    if (state != LinkState.reconnecting) _set(LinkState.connecting);
    await _connSub?.cancel();
    _connSub = null;
    try {
      await d.connect(timeout: const Duration(seconds: 15));
      await _subscribe(d);
      _connSub = d.connectionState.listen(_onConnState);
      wearStart ??= DateTime.now();
      _set(LinkState.connected);
      _log('חיבור', Level.ok, 'מחובר ל-$deviceName');
    } catch (e) {
      _cancelData();
      try {
        await d.disconnect();
      } catch (_) {}
      if (state == LinkState.reconnecting && !_userDisconnect) {
        _scheduleReconnect();
      } else {
        error = 'החיבור נכשל: $e';
        _set(LinkState.idle);
      }
    }
  }

  Future<void> _subscribe(BluetoothDevice d) async {
    final services = await d.discoverServices();
    var count = 0;
    for (final s in services) {
      for (final c in s.characteristics) {
        final sig = BleIds.signalFor(c.characteristicUuid);
        if (sig == null) continue;
        count++;
        if (c.properties.notify || c.properties.indicate) {
          _dataSubs.add(c.onValueReceived.listen((data) => _onData(sig, data)));
          await c.setNotifyValue(true);
        } else if (c.properties.read) {
          _onData(sig, await c.read());
        }
      }
    }
    if (count == 0) {
      throw Exception('המכשיר לא חושף את מאפייני המדידה של LinerS');
    }
  }

  void _onConnState(BluetoothConnectionState s) {
    if (s != BluetoothConnectionState.disconnected || state != LinkState.connected) return;
    _cancelData();
    if (_userDisconnect) {
      _set(LinkState.idle);
      return;
    }
    _set(LinkState.reconnecting);
    _evaluate();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 5), () {
      final d = _device;
      if (d == null || _userDisconnect || state != LinkState.reconnecting) return;
      _connectTo(d);
    });
  }

  Future<void> disconnect() async {
    _userDisconnect = true;
    _reconnectTimer?.cancel();
    _cancelData();
    await _connSub?.cancel();
    _connSub = null;
    final d = _device;
    if (d != null) {
      try {
        await d.disconnect();
      } catch (_) {}
    }
    values.clear();
    _pressure.clear();
    _humidSince = null;
    lastPacket = null;
    _set(LinkState.idle);
    _evaluate();
  }

  void _cancelData() {
    for (final s in _dataSubs) {
      s.cancel();
    }
    _dataSubs.clear();
  }

  // ---------------- נתונים ----------------

  void _onData(Signal sig, List<int> data) {
    final v = BleIds.parse(sig, data);
    if (v == null) return;
    final now = DateTime.now();
    values[sig] = v;
    lastPacket = now;
    if (sig == Signal.pressure) {
      _pressure.add((now, v));
      _pressure.removeWhere((s) => now.difference(s.$1) > pressureWindow);
    }
    if (sig == Signal.skinTemp && baseline == null) baseline = v;
    _evaluate();
  }

  void setBaseline() {
    final skin = values[Signal.skinTemp];
    if (skin == null) return;
    baseline = skin;
    _log('טמפרטורה', Level.ok, 'נקבע baseline: ${skin.toStringAsFixed(2)} °C');
    _evaluate();
  }

  void resetWear() {
    wearStart = state == LinkState.idle ? null : DateTime.now();
    _log('זמן לבישה', Level.ok, 'זמן הלבישה אופס');
    _evaluate();
  }

  void updateThresholds(Thresholds t) {
    thresholds = t;
    t.save();
    _evaluate();
  }

  // ---------------- חישוב רמת סיכון ----------------

  void _evaluate() {
    final t = thresholds;
    final now = DateTime.now();
    final f = <String, Finding>{};

    if (state == LinkState.reconnecting) {
      f['חיבור'] = const Finding('חיבור', Level.warning, 'החיבור לחיישן נותק – מנסה להתחבר מחדש');
    }

    if (state == LinkState.connected) {
      final lp = lastPacket;
      if (lp != null && now.difference(lp) > staleAfter) {
        f['חיבור'] = const Finding('חיבור', Level.warning, 'לא מתקבלים נתונים מהחיישן');
      }

      // לחץ: ממוצע על פני חלון זמן
      _pressure.removeWhere((s) => now.difference(s.$1) > pressureWindow);
      final pAvg = pressureAvg;
      if (pAvg != null) {
        final lvl = pAvg > t.pressureHigh
            ? Level.high
            : pAvg > t.pressureWarn
                ? Level.warning
                : Level.ok;
        f['לחץ'] = Finding('לחץ', lvl,
            'ממוצע ${pAvg.toStringAsFixed(1)} kPa (אזהרה מעל ${t.pressureWarn}, סיכון מעל ${t.pressureHigh})');
      }

      // טמפרטורה: ΔT ביחס ל-baseline
      final skin = values[Signal.skinTemp];
      final base = baseline;
      if (skin != null && base != null) {
        final dt = skin - base;
        final lvl = dt >= t.dtHigh
            ? Level.high
            : dt >= t.dtWarn
                ? Level.warning
                : Level.ok;
        final sign = dt >= 0 ? '+' : '';
        f['טמפרטורה'] = Finding('טמפרטורה', lvl,
            'ΔT $sign${dt.toStringAsFixed(2)} °C (עור ${skin.toStringAsFixed(2)}, baseline ${base.toStringAsFixed(2)})');
      }

      // לחות: גבוהה לאורך זמן -> כתום, כמעט 100% עם חום -> אדום
      final h = values[Signal.humidity];
      if (h != null) {
        final airT = values[Signal.linerTemp] ?? skin;
        if (h >= t.humidWarn) {
          _humidSince ??= now;
        } else {
          _humidSince = null;
        }
        final since = _humidSince;
        var lvl = Level.ok;
        if (h >= t.humidHigh && airT != null && airT >= t.humidHighTemp) {
          lvl = Level.high;
        } else if (since != null && now.difference(since) >= t.humidDuration) {
          lvl = Level.warning;
        }
        var detail = '${h.toStringAsFixed(1)} %RH';
        if (airT != null) detail += ' · ${airT.toStringAsFixed(1)} °C';
        if (since != null) detail += ' · מעל ${t.humidWarn.toStringAsFixed(0)}% כבר ${fmtDuration(now.difference(since))}';
        f['לחות'] = Finding('לחות', lvl, detail);
      }
    }

    // זמן לבישה
    final worn = wornFor;
    if (worn != null && state != LinkState.idle) {
      final lvl = worn >= t.wearLimit ? Level.warning : Level.ok;
      f['זמן לבישה'] = Finding('זמן לבישה', lvl,
          '${fmtDuration(worn)} (סף ${fmtDuration(t.wearLimit)}${t.demoMode ? ' – מצב הדגמה' : ''})');
    }

    findings = f;
    overall = f.isEmpty
        ? Level.unknown
        : f.values.map((e) => e.level).reduce((a, b) => a.index >= b.index ? a : b);
    _handleTransitions(f, now);
    notifyListeners();
  }

  void _handleTransitions(Map<String, Finding> f, DateTime now) {
    for (final x in f.values) {
      final prev = _lastLevel[x.param] ?? Level.ok;
      if (x.level.isAtLeast(Level.warning) && x.level.index > prev.index) {
        _raise(x, now);
      } else if (x.level == Level.high && prev == Level.high) {
        final last = _lastHighAlert[x.param];
        if (last == null || now.difference(last) >= repeatHigh) _raise(x, now);
      } else if (x.level == Level.ok && prev.isAtLeast(Level.warning)) {
        _log(x.param, Level.ok, '${x.param} חזר לטווח התקין');
      }
      _lastLevel[x.param] = x.level;
    }
    for (final k in _lastLevel.keys.where((k) => !f.containsKey(k)).toList()) {
      if (_lastLevel[k]!.isAtLeast(Level.warning) && state == LinkState.connected) {
        _log(k, Level.ok, '$k: חזר לתקין');
      }
      _lastLevel.remove(k);
    }
  }

  void _raise(Finding x, DateTime now) {
    final e = AlertEvent(now, x.param, x.level, x.detail);
    _addEvent(e);
    if (x.level == Level.high) _lastHighAlert[x.param] = now;
    _nativeNotify('${x.level.label}: ${x.param}', x.detail, x.level == Level.high);
    HapticFeedback.heavyImpact();
  }

  void _log(String param, Level level, String detail) {
    _addEvent(AlertEvent(DateTime.now(), param, level, detail));
  }

  void _addEvent(AlertEvent e) {
    events.insert(0, e);
    if (events.length > 300) events.removeLast();
    _alerts.add(e);
  }

  Future<void> _nativeNotify(String title, String body, bool high) async {
    try {
      await _native.invokeMethod('notify', {'title': title, 'body': body, 'high': high});
    } catch (_) {}
  }

  void _set(LinkState s) {
    state = s;
    notifyListeners();
  }

  @override
  void dispose() {
    _tick?.cancel();
    _reconnectTimer?.cancel();
    _cancelData();
    _connSub?.cancel();
    _device?.disconnect();
    _alerts.close();
    super.dispose();
  }
}
