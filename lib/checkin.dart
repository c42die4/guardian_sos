// v1.22 DAILY CHECK-IN
//
// For someone living alone (e.g. an elderly parent). They (or family,
// on their phone) switch on "Daily check-in" and choose a time.
// The Cloud Function `checkInMonitor` (functions/index.js) runs every
// 5 minutes:
//   - at the check-in time, if they haven't checked in since 04:00,
//     it sends them a reminder ("Tap to say you're OK")
//   - 15 minutes later, if still nothing, it alerts their watchers
//     (officers in their company + linked family members)
//
// Checking in = tapping "I'm OK", or simply opening the Guardian app
// (if that option is on).


import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vibration/vibration.dart';

import 'main.dart';
import 'nearby_help.dart' show nearbyNavigatorKey;

// ─────────────────────────────────────────────────────────────────
// DATA
// ─────────────────────────────────────────────────────────────────

class CheckInSettings {
  bool enabled;
  String time; // "HH:mm", South African time
  bool openAppCounts;
  DateTime? pausedUntil;
  DateTime? lastOkAt;

  CheckInSettings({
    required this.enabled,
    required this.time,
    required this.openAppCounts,
    this.pausedUntil,
    this.lastOkAt,
  });
}

Future<CheckInSettings> loadCheckInSettings() async {
  final deviceId = await getDeviceId();
  final doc = await FirebaseFirestore.instance
      .collection('devices')
      .doc(deviceId)
      .get();
  final d = doc.data() ?? {};
  final prefs = await SharedPreferences.getInstance();
  DateTime? toDate(dynamic v) => v is Timestamp ? v.toDate() : null;
  return CheckInSettings(
    enabled: d['checkInEnabled'] == true,
    time: (d['checkInTime'] ?? '10:00').toString(),
    openAppCounts: prefs.getBool('checkin_open_app_counts') ?? true,
    pausedUntil: toDate(d['checkInPausedUntil']),
    lastOkAt: toDate(d['checkInLastOkAt']),
  );
}

Future<void> saveCheckInSettings(CheckInSettings s) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool('checkin_enabled', s.enabled);
  await prefs.setBool('checkin_open_app_counts', s.openAppCounts);
  final deviceId = await getDeviceId();
  await FirebaseFirestore.instance.collection('devices').doc(deviceId).update({
    'checkInEnabled': s.enabled,
    'checkInTime': s.time,
    'checkInPausedUntil':
        s.pausedUntil == null ? null : Timestamp.fromDate(s.pausedUntil!),
    // Switching on counts as today's check-in, so nobody is alerted
    // straight away if the time has already passed.
    if (s.enabled) 'checkInLastOkAt': FieldValue.serverTimestamp(),
  });
}

/// Records "I'm OK" for this device. Throttled unless [force].
Future<void> markCheckedIn({bool force = false}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('checkin_enabled') ?? false)) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = prefs.getInt('checkin_last_write') ?? 0;
    if (!force && now - last < 30 * 60 * 1000) return;
    final deviceId = await getDeviceId();
    await FirebaseFirestore.instance
        .collection('devices')
        .doc(deviceId)
        .update({'checkInLastOkAt': FieldValue.serverTimestamp()});
    await prefs.setInt('checkin_last_write', now);
  } catch (e) {
    debugPrint('Check-in write error: $e');
  }
}

/// A watcher marks someone else as OK (e.g. after phoning them).
Future<void> markOtherCheckedIn(String deviceId) async {
  await FirebaseFirestore.instance
      .collection('devices')
      .doc(deviceId)
      .update({'checkInLastOkAt': FieldValue.serverTimestamp()});
}

String _fmtTime(DateTime? t) {
  if (t == null) return 'never';
  final now = DateTime.now();
  final hh = t.hour.toString().padLeft(2, '0');
  final mm = t.minute.toString().padLeft(2, '0');
  final sameDay =
      t.year == now.year && t.month == now.month && t.day == now.day;
  if (sameDay) return 'today at $hh:$mm';
  final y = now.subtract(const Duration(days: 1));
  if (t.year == y.year && t.month == y.month && t.day == y.day) {
    return 'yesterday at $hh:$mm';
  }
  return '${t.day}/${t.month} at $hh:$mm';
}

// ─────────────────────────────────────────────────────────────────
// CONTROLLER - started once from AppShell
// ─────────────────────────────────────────────────────────────────

class CheckInController with WidgetsBindingObserver {
  CheckInController._();
  static final CheckInController instance = CheckInController._();
  bool _started = false;

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _syncLocalFlagAndAutoCheckIn();

    FirebaseMessaging.onMessageOpenedApp.listen(_open);
    FirebaseMessaging.instance.getInitialMessage().then((m) {
      if (m != null) {
        Future.delayed(const Duration(milliseconds: 900), () => _open(m));
      }
    });
    FirebaseMessaging.onMessage.listen(_inApp);
  }

  // Keep the local "enabled" flag in step with Firestore (e.g. after
  // reinstall), then count this app-open as a check-in if allowed.
  Future<void> _syncLocalFlagAndAutoCheckIn() async {
    try {
      final s = await loadCheckInSettings();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('checkin_enabled', s.enabled);
      if (s.enabled && s.openAppCounts) await markCheckedIn();
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      SharedPreferences.getInstance().then((p) {
        if (p.getBool('checkin_open_app_counts') ?? true) markCheckedIn();
      });
    }
  }

  void _open(RemoteMessage m) {
    final kind = m.data['kind'];
    final nav = nearbyNavigatorKey.currentState;
    if (nav == null) return;
    if (kind == 'CHECKIN_REMINDER') {
      nav.push(MaterialPageRoute(builder: (_) => const CheckInNowScreen()));
    } else if (kind == 'CHECKIN_MISSED' || kind == 'CHECKIN_OK') {
      final id = m.data['deviceId'];
      if (id == null || id.isEmpty) return;
      nav.push(MaterialPageRoute(
          builder: (_) => MissedCheckInScreen(deviceId: id)));
    }
  }

  void _inApp(RemoteMessage m) {
    final kind = m.data['kind'];
    final ctx = nearbyNavigatorKey.currentContext;
    if (ctx == null) return;
    if (kind == 'CHECKIN_REMINDER') {
      // The app is open on screen - that already proves they're OK.
      markCheckedIn(force: true);
      ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(const SnackBar(
        content: Text("Checked in for today. Your family knows you're OK."),
        backgroundColor: Colors.green,
      ));
    } else if (kind == 'CHECKIN_MISSED') {
      Vibration.vibrate(pattern: [0, 600, 200, 600, 200, 600]);
      showDialog(
        context: ctx,
        builder: (dCtx) => AlertDialog(
          backgroundColor: Colors.grey[900],
          title: Text(m.notification?.title ?? 'Missed check-in'),
          content: Text(m.notification?.body ?? ''),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: const Text('Close', style: TextStyle(color: Colors.grey)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
              onPressed: () {
                Navigator.of(dCtx).pop();
                _open(m);
              },
              child: const Text('View'),
            ),
          ],
        ),
      );
    } else if (kind == 'CHECKIN_OK') {
      ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(
        content: Text(m.notification?.title ?? 'Checked in'),
        backgroundColor: Colors.green,
      ));
    }
  }
}

// ─────────────────────────────────────────────────────────────────
// SETTINGS SCREEN
// ─────────────────────────────────────────────────────────────────

class CheckInSettingsScreen extends StatefulWidget {
  const CheckInSettingsScreen({super.key});
  @override
  State<CheckInSettingsScreen> createState() => _CheckInSettingsScreenState();
}

class _CheckInSettingsScreenState extends State<CheckInSettingsScreen> {
  CheckInSettings? _s;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    loadCheckInSettings().then((s) {
      if (mounted) setState(() => _s = s);
    });
  }

  Future<void> _pickTime() async {
    final s = _s!;
    final parts = s.time.split(':');
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
          hour: int.tryParse(parts.first) ?? 10,
          minute: int.tryParse(parts.last) ?? 0),
    );
    if (picked != null) {
      setState(() => s.time =
          '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}');
    }
  }

  Future<void> _pause(int days) async {
    final s = _s!;
    setState(() {
      if (days == 0) {
        s.pausedUntil = null;
      } else {
        final now = DateTime.now();
        // Until midnight at the end of the last paused day.
        s.pausedUntil = DateTime(now.year, now.month, now.day + days);
      }
    });
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await saveCheckInSettings(_s!);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(_s!.enabled
              ? 'Saved. Check-in every day at ${_s!.time}.'
              : 'Saved. Daily check-in is off.'),
          backgroundColor: Colors.green[800],
        ));
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Could not save: $e')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(title: const Text('Daily check-in')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  'For someone who lives alone. If there is no "I\'m OK" by '
                  'the check-in time, a reminder is sent to this phone. If '
                  'there is still nothing 15 minutes later, family and your '
                  'group\'s responders are alerted to call and check.',
                  style: TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Daily check-in',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                  subtitle: Text(
                      s.enabled
                          ? 'On · last check-in ${_fmtTime(s.lastOkAt)}'
                          : 'Off',
                      style: const TextStyle(color: Colors.grey)),
                  value: s.enabled,
                  onChanged: (v) => setState(() => s.enabled = v),
                ),
                const Divider(),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  enabled: s.enabled,
                  leading: const Icon(Icons.schedule, color: Colors.orange),
                  title: const Text('Check-in time'),
                  subtitle: const Text('South African time',
                      style: TextStyle(color: Colors.grey)),
                  trailing: Text(s.time,
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.bold)),
                  onTap: s.enabled ? _pickTime : null,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Opening Guardian SOS counts as "I\'m OK"'),
                  subtitle: const Text(
                      'Any time after 04:00. Turn off if the phone is sometimes '
                      'used by someone else.',
                      style: TextStyle(color: Colors.grey, fontSize: 12)),
                  value: s.openAppCounts,
                  onChanged: s.enabled
                      ? (v) => setState(() => s.openAppCounts = v)
                      : null,
                ),
                const Divider(),
                const Text('Pause',
                    style: TextStyle(
                        fontWeight: FontWeight.bold, color: Colors.orange)),
                const SizedBox(height: 4),
                Text(
                  s.pausedUntil == null
                      ? 'Not paused'
                      : 'Paused until ${s.pausedUntil!.day}/${s.pausedUntil!.month}',
                  style: const TextStyle(color: Colors.grey),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final opt in const [
                      [1, 'Today'],
                      [3, '3 days'],
                      [7, '1 week'],
                      [0, 'Resume'],
                    ])
                      ActionChip(
                        label: Text(opt[1] as String),
                        onPressed:
                            s.enabled ? () => _pause(opt[0] as int) : null,
                      ),
                  ],
                ),
                const SizedBox(height: 28),
                SizedBox(
                  height: 50,
                  child: ElevatedButton(
                    style:
                        ElevatedButton.styleFrom(backgroundColor: Colors.green),
                    onPressed: _saving ? null : _save,
                    child: Text(_saving ? 'Saving...' : 'SAVE',
                        style: const TextStyle(fontSize: 16)),
                  ),
                ),
                const SizedBox(height: 16),
                if (s.enabled)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.check_circle, color: Colors.green),
                    label: const Text("I'm OK today"),
                    onPressed: () async {
                      await markCheckedIn(force: true);
                      final fresh = await loadCheckInSettings();
                      if (mounted) setState(() => s.lastOkAt = fresh.lastOkAt);
                    },
                  ),
              ],
            ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────
// "ARE YOU OK?" - opened from the reminder
// ─────────────────────────────────────────────────────────────────

class CheckInNowScreen extends StatefulWidget {
  const CheckInNowScreen({super.key});
  @override
  State<CheckInNowScreen> createState() => _CheckInNowScreenState();
}

class _CheckInNowScreenState extends State<CheckInNowScreen> {
  bool _done = false;
  bool _busy = false;

  Future<void> _ok() async {
    setState(() => _busy = true);
    await markCheckedIn(force: true);
    if (mounted) {
      setState(() {
        _busy = false;
        _done = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Daily check-in')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: _done
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.check_circle,
                        color: Colors.green, size: 120),
                    const SizedBox(height: 16),
                    const Text('Thank you!',
                        style: TextStyle(
                            fontSize: 28, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    const Text("Your family knows you're OK today.",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 18)),
                    const SizedBox(height: 32),
                    OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('Close'),
                    ),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Good morning!',
                        style: TextStyle(
                            fontSize: 28, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    const Text('Tap the green button to let your family know '
                        "you're OK.",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 18)),
                    const SizedBox(height: 32),
                    SizedBox(
                      width: double.infinity,
                      height: 120,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.green,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(24))),
                        onPressed: _busy ? null : _ok,
                        child: const Text("I'M OK",
                            style: TextStyle(
                                fontSize: 40, fontWeight: FontWeight.bold)),
                      ),
                    ),
                    const SizedBox(height: 32),
                    const Text('Not OK? Go back and press the big SOS button.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white70)),
                  ],
                ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────
// WATCHER VIEW - "Mom hasn't checked in"
// ─────────────────────────────────────────────────────────────────

class MissedCheckInScreen extends StatelessWidget {
  final String deviceId;
  const MissedCheckInScreen({super.key, required this.deviceId});

  @override
  Widget build(BuildContext context) {
    final db = FirebaseFirestore.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('Daily check-in')),
      body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: db.collection('devices').doc(deviceId).snapshots(),
        builder: (context, devSnap) {
          if (!devSnap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final d = devSnap.data!.data() ?? {};
          final lastOk = d['checkInLastOkAt'] is Timestamp
              ? (d['checkInLastOkAt'] as Timestamp).toDate()
              : null;
          final now = DateTime.now();
          final todayStart = DateTime(now.year, now.month, now.day, 4);
          final okToday = lastOk != null && lastOk.isAfter(todayStart);

          return FutureBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            future: db.collection('profiles').doc(deviceId).get(),
            builder: (context, profSnap) {
              final p = profSnap.data?.data() ?? {};
              final name = (p['name'] ?? 'They').toString();
              final first = name.trim().split(RegExp(r'\s+')).first;
              final phone = (p['mobilePhone'] ?? '').toString().trim();

              return ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  Icon(okToday ? Icons.check_circle : Icons.warning_amber,
                      color: okToday ? Colors.green : Colors.orange, size: 96),
                  const SizedBox(height: 16),
                  Text(
                    okToday
                        ? '$first checked in ${_fmtTime(lastOk)}'
                        : "$first hasn't checked in today",
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 24, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Last check-in: ${_fmtTime(lastOk)}',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70),
                  ),
                  const SizedBox(height: 32),
                  if (phone.isNotEmpty)
                    SizedBox(
                      height: 60,
                      child: ElevatedButton.icon(
                        icon: const Icon(Icons.call, size: 28),
                        label: Text('CALL $first',
                            style: const TextStyle(
                                fontSize: 20, fontWeight: FontWeight.bold)),
                        style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.green),
                        onPressed: () => launchUrl(Uri.parse('tel:$phone')),
                      ),
                    )
                  else
                    const Text(
                      'No phone number on their profile. Add it in their '
                      'Guardian profile so you can call from here.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.orange),
                    ),
                  const SizedBox(height: 12),
                  if (!okToday)
                    OutlinedButton(
                      onPressed: () async {
                        await markOtherCheckedIn(deviceId);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text('Marked $first as OK for today.'),
                            backgroundColor: Colors.green[800],
                          ));
                        }
                      },
                      child: Text("I've spoken to $first - they're OK"),
                    ),
                  const SizedBox(height: 24),
                  const Text(
                    "Can't reach them? Go there or ask someone nearby to "
                    'check. In an emergency call 10177 (ambulance) or '
                    '112 from a mobile.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}
