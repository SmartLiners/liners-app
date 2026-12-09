import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'ble_protocol.dart';
import 'report.dart';
import 'risk.dart';

enum LinkState { idle, scanning, connecting, connected, reconnecting }

class AlertEvent {
  AlertEvent(this.time, this.param, this.level, this.detail);
  final DateTime time;
  final String param;
  final Level level;
  final String detail;
}

/// מתחבר ל-ESP32, קורא את רמות הסיכון שהלוח חישב (טבלה 3) ומתריע בטלפון.
/// בנוסף, הטלפון עצמו מתריע על ניתוק או על הפסקה בקבלת נתונים.
class Monitor extends ChangeNotifier {
  static const _native = MethodChannel('liners/alerts');
  static const staleAfter = Duration(seconds: 15);
  static const repeatHigh = Duration(minutes: 2);

  LinkState state = LinkState.idle;
  String? deviceName;
  String? error;

  final Map<Signal, double> values = {};
  DeviceStatus? status;
  DateTime? lastPacket;

  Map<String, Finding> findings = {};
  Level overall = Level.unknown;
  final List<AlertEvent> events = [];

  final _alerts = StreamController<AlertEvent>.broadcast();
  Stream<AlertEvent> get alerts => _alerts.stream;

  final Map<String, Level> _lastLevel = {};
  final Map<String, DateTime> _lastHighAlert = {};

  BluetoothDevice? _device;
  BluetoothCharacteristic? _control;
  final List<StreamSubscription<List<int>>> _dataSubs = [];
  StreamSubscription<BluetoothConnectionState>? _connSub;
  Timer? _tick;
  Timer? _reconnectTimer;
  bool _userDisconnect = false;

  bool get canControl => state == LinkState.connected && _control != null;

  /// שמירת כל המדדים והאירועים בטלפון, לייצוא לרופא
  final recorder = Recorder();
  DeviceStatus? _lastStatus; // נשמר גם אחרי ניתוק, בשביל הספים בדוח
  bool exporting = false;

  Future<void> init() async {
    try {
      await recorder.init();
    } catch (_) {}
    try {
      await _native.invokeMethod('requestPermission');
    } catch (_) {}
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _evaluate());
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
      // License.nonprofit: personal / educational use (FlutterBluePlus license)
      await d.connect(license: License.nonprofit, timeout: const Duration(seconds: 15));
      await _subscribe(d);
      _connSub = d.connectionState.listen(_onConnState);
      lastPacket = DateTime.now();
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
    var hasStatus = false;
    _control = null;
    for (final s in services) {
      for (final c in s.characteristics) {
        final uuid = c.characteristicUuid;
        if (BleIds.is128(uuid, BleIds.linersControl)) {
          _control = c;
          continue;
        }
        final isStatus = BleIds.is128(uuid, BleIds.linersStatus);
        final sig = BleIds.signalFor(uuid);
        if (!isStatus && sig == null) continue;
        if (isStatus) hasStatus = true;

        void handle(List<int> data) {
          if (isStatus) {
            _onStatus(data);
          } else if (sig != null) {
            _onData(sig, data);
          }
        }

        final subscribed = c.properties.notify || c.properties.indicate;
        if (subscribed) {
          _dataSubs.add(c.onValueReceived.listen(handle));
          await c.setNotifyValue(true);
        }
        if (c.properties.read) {
          try {
            final v = await c.read(); // on Android a read also arrives via onValueReceived
            if (!subscribed) handle(v);
          } catch (_) {}
        }
      }
    }
    if (!hasStatus) {
      throw Exception('בקוד של ה-ESP32 חסר שירות LinerS. יש להעלות ללוח את LinerS.ino המעודכן');
    }
  }

  void _onConnState(BluetoothConnectionState s) {
    if (s != BluetoothConnectionState.disconnected || state != LinkState.connected) return;
    _cancelData();
    _control = null;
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
    _control = null;
    await _connSub?.cancel();
    _connSub = null;
    final d = _device;
    if (d != null) {
      try {
        await d.disconnect();
      } catch (_) {}
    }
    values.clear();
    status = null;
    lastPacket = null;
    recorder.flush();
    _set(LinkState.idle);
    _evaluate();
  }

  void _cancelData() {
    for (final s in _dataSubs) {
      s.cancel();
    }
    _dataSubs.clear();
  }

  // ---------------- פקודות ללוח ----------------

  Future<void> _command(String cmd, String logText) async {
    final c = _control;
    if (c == null) return;
    try {
      await c.write(cmd.codeUnits);
      _log('פקודה', Level.ok, logText);
    } catch (e) {
      error = 'שליחת הפקודה נכשלה: $e';
      notifyListeners();
    }
  }

  Future<void> setBaseline() => _command('b', 'נשלחה בקשה לקביעת baseline');
  Future<void> resetWear() => _command('r', 'זמן הלבישה אופס');

  // ---------------- נתונים ----------------

  void _onData(Signal sig, List<int> data) {
    final v = BleIds.parse(sig, data);
    lastPacket = DateTime.now();
    if (v == null) {
      values.remove(sig);
    } else {
      values[sig] = v;
    }
  }

  void _onStatus(List<int> data) {
    final s = DeviceStatus.parse(data);
    if (s == null) return;
    status = s;
    _lastStatus = s;
    final now = DateTime.now();
    lastPacket = now;
    recorder.record(
      now: now,
      s: s,
      pNow: values[Signal.pressure],
      temp: values[Signal.tempForDt],
      hum: values[Signal.humidity],
      sht: values[Signal.shtTemp],
    );
    _evaluate();
  }

  // ---------------- ייצוא לרופא ----------------

  Future<void> exportReport() async {
    if (exporting) return;
    exporting = true;
    error = null;
    notifyListeners();
    try {
      final s = _lastStatus;
      final file = await recorder.buildReport(
        site: s?.siteName ?? 'PT',
        warnKpa: s?.warnKpa ?? 24.5,
        highKpa: s?.highKpa ?? 49.1,
      );
      await SharePlus.instance.share(ShareParams(
        files: [
          XFile(file.path,
              mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'),
        ],
        subject: 'LinerS – דוח ניטור',
        text: 'מצורף דוח ניטור LinerS (קובץ Excel).',
      ));
    } catch (e) {
      error = 'הייצוא נכשל: $e';
    }
    exporting = false;
    notifyListeners();
  }

  Future<void> clearData() async {
    await recorder.clear();
    events.clear();
    notifyListeners();
  }

  // ---------------- רמות והתראות ----------------

  void _evaluate() {
    final now = DateTime.now();
    final f = <String, Finding>{};

    if (state == LinkState.reconnecting) {
      f['חיבור'] = const Finding('חיבור', Level.warning, 'החיבור לחיישן נותק – מנסה להתחבר מחדש');
    }

    final s = status;
    if (state == LinkState.connected) {
      final lp = lastPacket;
      if (lp != null && now.difference(lp) > staleAfter) {
        f['חיבור'] = const Finding('חיבור', Level.warning, 'לא מתקבלים נתונים מהחיישן');
      }
      if (s != null) {
        f['לחץ'] = Finding('לחץ', s.pressure,
            'ממוצע ${s.pAvgKpa.toStringAsFixed(1)} kPa · אזהרה מעל ${s.warnKpa} · סיכון מעל ${s.highKpa} · ${s.siteName}');

        final t = values[Signal.tempForDt];
        final dt = s.dT;
        final tText = t == null ? '' : ' · ${t.toStringAsFixed(2)} °C ${s.ntcOk ? '(NTC)' : '(SHT35)'}';
        f['טמפרטורה'] = Finding(
            'טמפרטורה',
            s.temperature,
            dt == null
                ? 'ממתין לקביעת baseline$tText'
                : 'ΔT ${dt >= 0 ? '+' : ''}${dt.toStringAsFixed(2)} °C$tText');

        final h = values[Signal.humidity];
        final st = values[Signal.shtTemp];
        f['לחות'] = Finding(
            'לחות',
            s.humidity,
            !s.shtOk
                ? 'חיישן SHT35 לא מזוהה'
                : '${h?.toStringAsFixed(1) ?? '—'} %RH${st == null ? '' : ' · ${st.toStringAsFixed(1)} °C'}');

        f['זמן לבישה'] = Finding('זמן לבישה', s.wear,
            '${fmtDuration(s.wearTime)}${s.demoMode ? ' (DEMO)' : ''}');
      }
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
    _addEvent(AlertEvent(now, x.param, x.level, x.detail));
    if (x.level == Level.high) _lastHighAlert[x.param] = now;
    _nativeNotify('${x.level.label}: ${x.param}', x.detail, x.level == Level.high);
    HapticFeedback.heavyImpact();
  }

  void _log(String param, Level level, String detail) {
    _addEvent(AlertEvent(DateTime.now(), param, level, detail));
  }

  void _addEvent(AlertEvent e) {
    recorder.logEvent(e.time, e.param, e.level, e.detail);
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

/// שומר מדידות (כל 5 שניות ובכל שינוי רמה) ואירועים בקבצים בטלפון,
/// ומפיק מהם דוח CSV לרופא: סיכום, יומן התראות וכל המדידות.
class Recorder {
  static const recordEvery = Duration(seconds: 5);

  static const _dataHeader = 'תאריך,שעה,לחץ רגעי (kPa),לחץ ממוצע (kPa),טמפרטורה (°C),ΔT (°C),'
      'לחות (%RH),טמפ\' SHT35 (°C),זמן לבישה (שניות),רמת לחץ,רמת טמפרטורה,רמת לחות,'
      'רמת זמן לבישה,רמה כללית';

  File? _data;
  File? _events;
  final _pending = StringBuffer();
  int _pendingRows = 0;
  String? _lastKey;
  DateTime _lastRow = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _chain = Future.value();

  /// מתי התחילה השמירה (השורה הראשונה בקובץ)
  DateTime? since;

  Future<void> init() async {
    final dir = await getApplicationDocumentsDirectory();
    _data = File('${dir.path}/liners_measurements.csv');
    _events = File('${dir.path}/liners_events.csv');
    final f = _data!;
    if (await f.exists()) {
      try {
        final first = await f.openRead().transform(utf8.decoder).transform(const LineSplitter()).first;
        since = _parseTime(first.split(','));
      } catch (_) {}
    }
  }

  static String levelName(Level l) => switch (l) {
        Level.ok => 'תקין',
        Level.warning => 'אזהרה',
        Level.high => 'סיכון גבוה',
        Level.unknown => '—',
      };

  static String _date(DateTime t) => '${t.year}-${two(t.month)}-${two(t.day)}';
  static String _num(double? v, [int digits = 2]) => v == null ? '' : v.toStringAsFixed(digits);
  static String _quote(String s) => '"${s.replaceAll('"', '""')}"';

  static DateTime? _parseTime(List<String> c) =>
      c.length < 2 ? null : DateTime.tryParse('${c[0]}T${c[1]}');

  void record({
    required DateTime now,
    required DeviceStatus s,
    double? pNow,
    double? temp,
    double? hum,
    double? sht,
  }) {
    final key = '${s.overall.index}${s.pressure.index}${s.temperature.index}'
        '${s.humidity.index}${s.wear.index}';
    if (key == _lastKey && now.difference(_lastRow) < recordEvery) return;
    _lastKey = key;
    _lastRow = now;
    since ??= now;
    _pending.writeln([
      _date(now),
      fmtTime(now),
      _num(pNow, 1),
      _num(s.pAvgKpa, 1),
      _num(temp),
      _num(s.dT),
      _num(hum, 1),
      _num(sht, 1),
      '${s.wearTime.inSeconds}',
      levelName(s.pressure),
      levelName(s.temperature),
      levelName(s.humidity),
      levelName(s.wear),
      levelName(s.overall),
    ].join(','));
    _pendingRows++;
    if (_pendingRows >= 12) flush();
  }

  void logEvent(DateTime t, String param, Level level, String detail) {
    final f = _events;
    if (f == null) return;
    final line = '${_date(t)},${fmtTime(t)},${_quote(param)},${levelName(level)},${_quote(detail)}\n';
    _append(f, line);
  }

  Future<void> flush() {
    final f = _data;
    if (f == null || _pending.isEmpty) return _chain;
    final text = _pending.toString();
    _pending.clear();
    _pendingRows = 0;
    return _append(f, text);
  }

  Future<void> _append(File f, String text) {
    _chain = _chain.then((_) async {
      try {
        await f.writeAsString(text, mode: FileMode.append, flush: true);
      } catch (_) {}
    });
    return _chain;
  }

  Future<void> clear() async {
    _pending.clear();
    _pendingRows = 0;
    await _chain;
    for (final f in [_data, _events]) {
      if (f != null && await f.exists()) await f.delete();
    }
    since = null;
    _lastKey = null;
  }

  /// מפיק דוח Excel מסודר לרופא (סיכום, התראות, סיכום יומי, מדידות)
  Future<File> buildReport({
    required String site,
    required double warnKpa,
    required double highKpa,
  }) async {
    await flush();
    final data = _data;
    final ev = _events;
    final dataLines = (data != null && await data.exists()) ? await data.readAsLines() : <String>[];
    final eventLines = (ev != null && await ev.exists()) ? await ev.readAsLines() : <String>[];
    final dir = await getTemporaryDirectory();
    return buildExcelReport(
      dataLines: dataLines,
      eventLines: eventLines,
      site: site,
      warnKpa: warnKpa,
      highKpa: highKpa,
      out: File('${dir.path}/LinerS_report_${_date(DateTime.now())}.xlsx'),
    );
  }
}
