import 'dart:async';

import 'package:flutter/material.dart';

import 'monitor.dart';
import 'risk.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'LinerS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF1E2A38),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF3F5F8),
      ),
      builder: (context, child) =>
          Directionality(textDirection: TextDirection.rtl, child: child ?? const SizedBox()),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  Monitor? _monitor;
  StreamSubscription<AlertEvent>? _alertSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // שומרים את המדידות לקובץ כשהאפליקציה יורדת לרקע
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _monitor?.recorder.flush();
    }
  }

  Future<void> _start() async {
    final m = Monitor();
    await m.init();
    if (!mounted) {
      m.dispose();
      return;
    }
    _alertSub = m.alerts.listen(_showSnack);
    setState(() => _monitor = m);
  }

  void _showSnack(AlertEvent e) {
    if (!mounted || e.param == 'חיבור' && e.level == Level.ok) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      backgroundColor: e.level.color,
      duration: const Duration(seconds: 4),
      content: Text(
        e.level == Level.ok ? e.detail : '${e.level.label} – ${e.param}: ${e.detail}',
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _alertSub?.cancel();
    _monitor?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final m = _monitor;
    if (m == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return ListenableBuilder(
      listenable: m,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          backgroundColor: const Color(0xFF1E2A38),
          foregroundColor: Colors.white,
          title: const Text('LinerS · ניטור והתראות'),
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _ConnectionBar(monitor: m),
            const SizedBox(height: 16),
            _StatusCard(monitor: m),
            const SizedBox(height: 12),
            _ActionsRow(monitor: m),
            const SizedBox(height: 12),
            _DetailsCard(monitor: m),
            const SizedBox(height: 12),
            _EventsCard(monitor: m),
            const SizedBox(height: 12),
            _RecordsCard(monitor: m),
          ],
        ),
      ),
    );
  }
}

// ---------------- שורת חיבור ----------------

class _ConnectionBar extends StatelessWidget {
  const _ConnectionBar({required this.monitor});
  final Monitor monitor;

  @override
  Widget build(BuildContext context) {
    final m = monitor;
    final (text, color, busy) = switch (m.state) {
      LinkState.idle => ('לא מחובר', Colors.grey, false),
      LinkState.scanning => ('מחפש חיישן...', Colors.blueGrey, true),
      LinkState.connecting => ('מתחבר...', Colors.blueGrey, true),
      LinkState.connected => ('מחובר · ${m.deviceName ?? ''}', Level.ok.color, false),
      LinkState.reconnecting => ('החיבור נותק – מתחבר מחדש...', Level.warning.color, true),
    };
    final connectedish = m.state == LinkState.connected || m.state == LinkState.reconnecting;

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (busy)
                  const SizedBox(
                      width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Icon(Icons.circle, size: 14, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(text,
                      style: TextStyle(color: color, fontWeight: FontWeight.w600)),
                ),
                if (connectedish)
                  OutlinedButton.icon(
                    onPressed: m.disconnect,
                    icon: const Icon(Icons.bluetooth_disabled),
                    label: const Text('ניתוק'),
                  )
                else
                  FilledButton.icon(
                    onPressed: busy ? null : m.connect,
                    icon: const Icon(Icons.bluetooth_searching),
                    label: const Text('חיבור לחיישן'),
                  ),
              ],
            ),
            if (m.error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(m.error!, style: TextStyle(color: Level.high.color)),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------- כרטיס מצב ראשי (ירוק / כתום / אדום) ----------------

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.monitor});
  final Monitor monitor;

  @override
  Widget build(BuildContext context) {
    final m = monitor;
    final level = m.overall;
    final problems = m.findings.values.where((f) => f.level.isAtLeast(Level.warning)).toList()
      ..sort((a, b) => b.level.index.compareTo(a.level.index));

    final String subtitle;
    if (level == Level.unknown) {
      subtitle = 'יש להתחבר לחיישן כדי להתחיל ניטור';
    } else if (problems.isEmpty) {
      subtitle = 'כל המדדים בטווח התקין';
    } else {
      subtitle = 'סיבה: ${problems.map((p) => '${p.param} (${p.level.label})').join(', ')}';
    }

    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: level.color,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [BoxShadow(color: level.color.withValues(alpha: 0.35), blurRadius: 16)],
      ),
      child: Column(
        children: [
          Icon(level.icon, color: Colors.white, size: 72),
          const SizedBox(height: 8),
          Text(level.label,
              style: const TextStyle(
                  color: Colors.white, fontSize: 34, fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          Text(subtitle,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 16)),
          for (final p in problems)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('${p.param}: ${p.detail}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13)),
            ),
        ],
      ),
    );
  }
}

// ---------------- פעולות ----------------

class _ActionsRow extends StatelessWidget {
  const _ActionsRow({required this.monitor});
  final Monitor monitor;

  @override
  Widget build(BuildContext context) {
    final m = monitor;
    final worn = m.status?.wearTime;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                const Icon(Icons.timer_outlined),
                const SizedBox(width: 8),
                Text('זמן לבישה: ${worn == null ? '—' : fmtDuration(worn)}',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: m.canControl ? m.setBaseline : null,
                  icon: const Icon(Icons.thermostat),
                  label: const Text('קבע baseline'),
                ),
                OutlinedButton.icon(
                  onPressed: m.canControl ? m.resetWear : null,
                  icon: const Icon(Icons.restart_alt),
                  label: const Text('איפוס זמן לבישה'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------- פרטים (מוסתר כברירת מחדל) ----------------

class _DetailsCard extends StatelessWidget {
  const _DetailsCard({required this.monitor});
  final Monitor monitor;

  @override
  Widget build(BuildContext context) {
    final f = monitor.findings.values.toList();
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        leading: const Icon(Icons.analytics_outlined),
        title: const Text('פרטי מדדים'),
        children: [
          if (f.isEmpty) const ListTile(title: Text('אין נתונים עדיין')),
          for (final x in f)
            ListTile(
              leading: Icon(x.level.icon, color: x.level.color),
              title: Text(x.param),
              subtitle: Text(x.detail),
              trailing: _LevelChip(level: x.level),
            ),
        ],
      ),
    );
  }
}

class _LevelChip extends StatelessWidget {
  const _LevelChip({required this.level});
  final Level level;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration:
          BoxDecoration(color: level.color, borderRadius: BorderRadius.circular(20)),
      child: Text(level.label,
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
    );
  }
}

// ---------------- יומן התראות ----------------

class _EventsCard extends StatelessWidget {
  const _EventsCard({required this.monitor});
  final Monitor monitor;

  @override
  Widget build(BuildContext context) {
    final ev = monitor.events;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        leading: const Icon(Icons.notifications_active_outlined),
        title: Text('יומן התראות (${ev.length})'),
        children: [
          if (ev.isEmpty) const ListTile(title: Text('אין התראות')),
          for (final e in ev.take(100))
            ListTile(
              dense: true,
              leading: Icon(e.level.icon, color: e.level.color),
              title: Text(e.level == Level.ok ? e.detail : '${e.level.label} – ${e.param}'),
              subtitle: e.level == Level.ok ? null : Text(e.detail),
              trailing: Text(fmtTime(e.time)),
            ),
        ],
      ),
    );
  }
}

// ---------------- נתונים לרופא ----------------

class _RecordsCard extends StatelessWidget {
  const _RecordsCard({required this.monitor});
  final Monitor monitor;

  Future<void> _confirmClear(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: const Text('מחיקת כל הנתונים'),
          content: const Text('כל המדידות וההתראות השמורות יימחקו. מומלץ לייצא דוח לפני כן.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('ביטול')),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('מחיקה', style: TextStyle(color: Level.high.color)),
            ),
          ],
        ),
      ),
    );
    if (ok == true) await monitor.clearData();
  }

  @override
  Widget build(BuildContext context) {
    final m = monitor;
    final since = m.recorder.since;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.description_outlined),
                SizedBox(width: 8),
                Text('נתונים לרופא', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              since == null
                  ? 'המדידות נשמרות בטלפון אוטומטית מרגע החיבור לחיישן.'
                  : 'נשמרים נתונים מאז ${since.day}/${since.month}/${since.year} ${fmtTime(since)}',
              style: TextStyle(color: Colors.grey.shade700),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: m.exporting ? null : m.exportReport,
                  icon: m.exporting
                      ? const SizedBox(
                          width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.table_chart_outlined),
                  label: const Text('ייצוא דוח לרופא'),
                ),
                TextButton.icon(
                  onPressed: () => _confirmClear(context),
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('מחיקת נתונים'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
