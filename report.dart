import 'dart:io';

import 'package:excel/excel.dart';

/// דוח Excel לרופא, מסודר בגיליונות:
///   סיכום | התראות | סיכום יומי | מדידות
/// הקלט הוא שורות קובצי ה-CSV שהאפליקציה שומרת (ראו Recorder ב-monitor.dart).

const _warn = 'אזהרה';
const _high = 'סיכון גבוה';

final _headerBg = ExcelColor.fromHexString('FFF2F2F2');
final _green = ExcelColor.fromHexString('FF2E7D32');
final _orange = ExcelColor.fromHexString('FFEF6C00');
final _red = ExcelColor.fromHexString('FFC62828');
final _greenBg = ExcelColor.fromHexString('FFE8F5E9');
final _orangeBg = ExcelColor.fromHexString('FFFFF3E0');
final _redBg = ExcelColor.fromHexString('FFFFEBEE');
final _grayText = ExcelColor.fromHexString('FF616161');

String _two(int n) => n.toString().padLeft(2, '0');
String _dur(int seconds) {
  final h = seconds ~/ 3600, m = (seconds % 3600) ~/ 60;
  return '${_two(h)}:${_two(m)}';
}

String _num(double? v, [int d = 1]) => v == null ? '-' : v.toStringAsFixed(d);

/// פיצול שורת CSV עם תמיכה בשדות בתוך מירכאות
List<String> _csv(String line) {
  final out = <String>[];
  final cur = StringBuffer();
  var inQ = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (inQ) {
      if (ch == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          cur.write('"');
          i++;
        } else {
          inQ = false;
        }
      } else {
        cur.write(ch);
      }
    } else if (ch == '"') {
      inQ = true;
    } else if (ch == ',') {
      out.add(cur.toString());
      cur.clear();
    } else {
      cur.write(ch);
    }
  }
  out.add(cur.toString());
  return out;
}

class _Param {
  _Param(this.name, this.levelCol, this.thresholds);
  final String name;
  final int levelCol;
  final String thresholds;
  int warnS = 0, highS = 0, warnEvents = 0, highEvents = 0;
  double? max;
}

class _Day {
  int monS = 0, warnS = 0, highS = 0;
  double? maxP, maxDt, maxH;
}

double? _max(double? a, String s) {
  final v = double.tryParse(s);
  if (v == null) return a;
  return (a == null || v > a) ? v : a;
}

Future<File> buildExcelReport({
  required List<String> dataLines,
  required List<String> eventLines,
  required String site,
  required double warnKpa,
  required double highKpa,
  required File out,
}) async {
  // ---------- חישובים ----------
  final params = [
    _Param('לחץ', 9, 'אזהרה מעל $warnKpa kPa, סיכון מעל $highKpa kPa (ממוצע, $site)'),
    _Param('טמפרטורה (dT)', 10, 'אזהרה מ-1.4, סיכון מ-2.2 מעלות מעל baseline'),
    _Param('לחות', 11, 'אזהרה 90% לאורך זמן, סיכון 98% יחד עם 34 מעלות'),
    _Param('זמן לבישה', 12, 'אזהרה אחרי 8 שעות רצופות'),
  ];
  final days = <String, _Day>{};
  DateTime? first, last, prev;
  var monS = 0, okS = 0, warnS = 0, highS = 0;

  for (final line in dataLines) {
    final c = line.split(',');
    if (c.length < 14) continue;
    final t = DateTime.tryParse('${c[0]}T${c[1]}');
    if (t == null) continue;
    first ??= t;
    final day = days.putIfAbsent(c[0], () => _Day());
    final p = prev;
    final gap = p == null ? 0 : t.difference(p).inSeconds;
    final counted = gap > 0 && gap <= 15; // פער גדול = לא היה חיבור
    if (counted) {
      monS += gap;
      day.monS += gap;
      if (c[13] == _high) {
        highS += gap;
        day.highS += gap;
      } else if (c[13] == _warn) {
        warnS += gap;
        day.warnS += gap;
      } else {
        okS += gap;
      }
      for (final pr in params) {
        if (c[pr.levelCol] == _high) pr.highS += gap;
        if (c[pr.levelCol] == _warn) pr.warnS += gap;
      }
    }
    prev = t;
    last = t;
    params[0].max = _max(params[0].max, c[3]);
    params[1].max = _max(params[1].max, c[5]);
    params[2].max = _max(params[2].max, c[6]);
    params[3].max = _max(params[3].max, c[8]);
    day.maxP = _max(day.maxP, c[3]);
    day.maxDt = _max(day.maxDt, c[5]);
    day.maxH = _max(day.maxH, c[6]);
  }

  final alertRows = <List<String>>[];
  var totalWarnEv = 0, totalHighEv = 0;
  for (final line in eventLines) {
    final c = _csv(line);
    if (c.length < 5) continue;
    final level = c[3];
    if (level != _warn && level != _high) continue;
    if (level == _high) totalHighEv++;
    if (level == _warn) totalWarnEv++;
    for (final pr in params) {
      if (pr.name.startsWith(c[2])) {
        if (level == _high) pr.highEvents++;
        if (level == _warn) pr.warnEvents++;
      }
    }
    alertRows.add([c[0], c[1], c[2], level, c[4]]);
  }


  String when(DateTime? t) =>
      t == null ? '-' : '${_two(t.day)}/${_two(t.month)}/${t.year} ${_two(t.hour)}:${_two(t.minute)}';
  String dmy(String isoDate) => isoDate.split('-').reversed.join('/');

  // ---------- סגנונות ----------
  final thin = Border(borderStyle: BorderStyle.Thin, borderColorHex: ExcelColor.fromHexString('FFBDBDBD'));
  CellStyle style({
    ExcelColor? bg,
    ExcelColor? color,
    bool bold = false,
    int? size,
    bool border = true,
    bool wrap = false,
  }) =>
      CellStyle(
        backgroundColorHex: bg ?? ExcelColor.none,
        fontColorHex: color ?? ExcelColor.black,
        bold: bold,
        fontSize: size,
        horizontalAlign: HorizontalAlign.Right,
        verticalAlign: VerticalAlign.Center,
        textWrapping: wrap ? TextWrapping.WrapText : null,
        leftBorder: border ? thin : null,
        rightBorder: border ? thin : null,
        topBorder: border ? thin : null,
        bottomBorder: border ? thin : null,
      );
  final headerStyle = style(bg: _headerBg, bold: true);
  final cellStyle = style();
  final wrapStyle = style(wrap: true);
  CellStyle levelStyle(String level) => level == _high
      ? style(bg: _redBg, color: _red, bold: true)
      : level == _warn
          ? style(bg: _orangeBg, color: _orange, bold: true)
          : style(bg: _greenBg, color: _green);

  CellValue v(Object? x) {
    if (x == null) return TextCellValue('-');
    if (x is int) return IntCellValue(x);
    if (x is double) return DoubleCellValue(double.parse(x.toStringAsFixed(2)));
    return TextCellValue('$x');
  }

  final excel = Excel.createExcel();
  final first0 = excel.getDefaultSheet() ?? 'Sheet1';
  excel.rename(first0, 'סיכום');

  /// כותב שורה ומעצב אותה. מחזיר את מספר השורה הבאה.
  int put(Sheet sh, int row, List<Object?> cells, CellStyle Function(int col, Object? value) st) {
    for (var c = 0; c < cells.length; c++) {
      final cell = sh.cell(CellIndex.indexByColumnRow(columnIndex: c, rowIndex: row));
      cell.value = v(cells[c]);
      cell.cellStyle = st(c, cells[c]);
    }
    return row + 1;
  }

  void widths(Sheet sh, List<double> w) {
    for (var i = 0; i < w.length; i++) {
      sh.setColumnWidth(i, w[i]);
    }
  }

  // ---------- גיליון 1: סיכום ----------
  final sum = excel['סיכום'];
  sum.isRTL = true;
  widths(sum, [30, 46, 16, 14, 14, 22]);
  var r = 0;
  r = put(sum, r, ['פרטי הניטור', ''], (_, __) => headerStyle);
  for (final row in [
    ['שם המטופל', ''],
    ['מיקום חיישן הלחץ', site],
    ['תחילת הניטור', when(first)],
    ['סוף הניטור', when(last)],
    ['זמן ניטור בפועל (שעות:דקות)', _dur(monS)],
  ]) {
    r = put(sum, r, row, (c, _) => c == 0 ? style(bold: true) : cellStyle);
  }
  r++;

  final String verdict;
  final CellStyle verdictStyle;
  if (dataLines.isEmpty) {
    verdict = 'לא נשמרו מדידות בתקופה זו';
    verdictStyle = style(bold: true, size: 13);
  } else if (totalHighEv > 0) {
    verdict = 'נרשמו $totalHighEv התראות סיכון גבוה ו-$totalWarnEv התראות אזהרה';
    verdictStyle = style(bg: _redBg, color: _red, bold: true, size: 13);
  } else if (totalWarnEv > 0) {
    verdict = 'נרשמו $totalWarnEv התראות אזהרה, ללא סיכון גבוה';
    verdictStyle = style(bg: _orangeBg, color: _orange, bold: true, size: 13);
  } else {
    verdict = 'לא נרשמו חריגות בתקופת הניטור';
    verdictStyle = style(bg: _greenBg, color: _green, bold: true, size: 13);
  }
  r = put(sum, r, ['מסקנה', verdict], (c, _) => c == 0 ? style(bold: true, size: 13) : verdictStyle);
  r++;

  final total = okS + warnS + highS;
  int pct(int s) => total == 0 ? 0 : (s * 100 / total).round();
  r = put(sum, r, ['חלוקת זמן הניטור', 'רמה', 'זמן (שעות:דקות)', 'אחוז'], (_, __) => headerStyle);
  for (final (name, secs) in [('תקין', okS), (_warn, warnS), (_high, highS)]) {
    r = put(sum, r, ['', name, _dur(secs), '${pct(secs)}%'], (c, _) => c == 1 ? levelStyle(name) : cellStyle);
  }
  r++;

  r = put(sum, r, ['מדד', 'ספי התראה', 'ערך מרבי', 'זמן באזהרה', 'זמן בסיכון', 'מספר התראות'],
      (_, __) => headerStyle);
  for (final pr in params) {
    final maxText = switch (pr.levelCol) {
      9 => '${_num(pr.max)} kPa',
      10 => pr.max == null ? '-' : '+${_num(pr.max, 2)} מעלות',
      11 => '${_num(pr.max)}%',
      _ => pr.max == null ? '-' : _dur(pr.max!.round()),
    };
    final worst = pr.highS > 0 || pr.highEvents > 0
        ? _high
        : (pr.warnS > 0 || pr.warnEvents > 0)
            ? _warn
            : 'תקין';
    r = put(sum, r, [
      pr.name,
      pr.thresholds,
      maxText,
      _dur(pr.warnS),
      _dur(pr.highS),
      '${pr.warnEvents} אזהרה, ${pr.highEvents} סיכון',
    ], (c, _) => c == 0 ? levelStyle(worst) : (c == 1 ? wrapStyle : cellStyle));
  }
  r++;
  put(sum, r, ['אב-טיפוס לפרויקט גמר, אינו מכשיר רפואי מאושר. פירוט מלא בגיליונות הבאים.'],
      (_, __) => style(color: _grayText, border: false));

  // ---------- גיליון 2: התראות ----------
  final al = excel['התראות'];
  al.isRTL = true;
  widths(al, [13, 11, 15, 13, 60]);
  var ra = put(al, 0, ['תאריך', 'שעה', 'מדד', 'רמה', 'פירוט'], (_, __) => headerStyle);
  if (alertRows.isEmpty) {
    put(al, ra, ['לא נרשמו התראות'], (_, __) => cellStyle);
  }
  for (final a in alertRows) {
    ra = put(al, ra, [dmy(a[0]), a[1], a[2], a[3], a[4]], (c, _) => c == 3 ? levelStyle(a[3]) : cellStyle);
  }

  // ---------- גיליון 3: סיכום יומי ----------
  final dy = excel['סיכום יומי'];
  dy.isRTL = true;
  widths(dy, [13, 13, 13, 13, 18, 12, 14]);
  var rd = put(dy, 0, ['תאריך', 'זמן ניטור', 'זמן באזהרה', 'זמן בסיכון', 'לחץ ממוצע מרבי (kPa)', 'dT מרבי', 'לחות מרבית (%)'],
      (_, __) => headerStyle);
  final dayKeys = days.keys.toList()..sort();
  for (final k in dayKeys) {
    final d = days[k]!;
    final lvl = d.highS > 0 ? _high : (d.warnS > 0 ? _warn : 'תקין');
    rd = put(dy, rd, [dmy(k), _dur(d.monS), _dur(d.warnS), _dur(d.highS), d.maxP, d.maxDt, d.maxH],
        (c, _) => c == 0 ? levelStyle(lvl) : cellStyle);
  }

  // ---------- גיליון 4: מדידות ----------
  final ms = excel['מדידות'];
  ms.isRTL = true;
  widths(ms, [12, 10, 12, 12, 12, 9, 10, 12, 12, 11, 11, 11, 11, 11]);
  var rm = put(ms, 0, [
    'תאריך', 'שעה', 'לחץ רגעי (kPa)', 'לחץ ממוצע (kPa)', 'טמפרטורה (°C)', 'dT (°C)', 'לחות (%)',
    'טמפ\' SHT35 (°C)', 'זמן לבישה (דקות)', 'רמת לחץ', 'רמת טמפ\'', 'רמת לחות', 'רמת זמן לבישה', 'רמה כללית',
  ], (_, __) => headerStyle);
  final plain = CellStyle(horizontalAlign: HorizontalAlign.Right);
  for (final line in dataLines) {
    final c = line.split(',');
    if (c.length < 14) continue;
    double? n(String s) => double.tryParse(s);
    final wearMin = int.tryParse(c[8]);
    rm = put(ms, rm, [
      dmy(c[0]), c[1], n(c[2]), n(c[3]), n(c[4]), n(c[5]), n(c[6]), n(c[7]),
      wearMin == null ? null : (wearMin / 60).round(),
      c[9], c[10], c[11], c[12], c[13],
    ], (col, val) => col >= 9 && (val == _warn || val == _high) ? levelStyle('$val') : plain);
  }

  excel.setDefaultSheet('סיכום');
  final bytes = excel.encode();
  if (bytes == null) throw Exception('יצירת קובץ ה-Excel נכשלה');
  await out.writeAsBytes(bytes, flush: true);
  return out;
}
