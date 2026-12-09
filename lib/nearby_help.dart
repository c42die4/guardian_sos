// v1.22 HELP PEOPLE NEARBY
//
// Lets anyone switch on "Help people nearby" so they are alerted when
// someone near them needs help, even if that person is in a different
// club / company or in none. The Cloud Function `onAlertCreated` finds
// matching helpers (see notifyNearbyHelpers in functions/index.js).
//
// What lives here:
//  - settings (on/off, incident types, distance) + consent
//  - rough-location updates for helpers (rounded to about 1 km)
//  - handling a "NEARBY" push (tap or while the app is open)
//  - NearbyIncidentsScreen: list of active incidents near you
//  - NearbyAlertScreen: one incident, with "I'm coming"

import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vibration/vibration.dart';

import 'main.dart';

/// Set on the MaterialApp so pushes can open screens from anywhere.
final GlobalKey<NavigatorState> nearbyNavigatorKey =
    GlobalKey<NavigatorState>();

const Map<String, String> kHelpCategories = {
  'EMERGENCY': 'Emergencies (SOS, crash, medical)',
  'BREAKDOWN': 'Breakdowns and fuel',
  'LOST': 'Lost riders',
  'OTHER': 'Other help requests',
};

const List<int> kHelpRadiusOptions = [2, 5, 10, 25, 50];

/// Must match helpCategory() in functions/index.js.
String helpCategoryFor(String helpType) {
  switch (helpType) {
    case 'SOS':
    case 'CRASH':
    case 'MEDICAL':
      return 'EMERGENCY';
    case 'BREAKDOWN':
    case 'FUEL':
      return 'BREAKDOWN';
    case 'LOST':
      return 'LOST';
    default:
      return 'OTHER';
  }
}

String helpTypeLabel(String helpType) {
  switch (helpType) {
    case 'CRASH':
      return 'Crash detected';
    case 'MEDICAL':
      return 'Medical emergency';
    case 'BREAKDOWN':
      return 'Breakdown';
    case 'FUEL':
      return 'Out of fuel';
    case 'LOST':
      return 'Lost';
    case 'OTHER':
      return 'Needs help';
    default:
      return 'Emergency SOS';
  }
}

IconData helpTypeIcon(String helpType) {
  switch (helpType) {
    case 'CRASH':
      return Icons.car_crash;
    case 'MEDICAL':
      return Icons.medical_services;
    case 'BREAKDOWN':
      return Icons.build;
    case 'FUEL':
      return Icons.local_gas_station;
    case 'LOST':
      return Icons.explore_off;
    case 'OTHER':
      return Icons.more_horiz;
    default:
      return Icons.sos;
  }
}

Color helpTypeColor(String helpType) {
  switch (helpCategoryFor(helpType)) {
    case 'EMERGENCY':
      return Colors.red;
    case 'BREAKDOWN':
      return Colors.purple;
    case 'LOST':
      return Colors.blue;
    default:
      return Colors.grey;
  }
}

String _firstName(String name) {
  final parts = name.trim().split(RegExp(r'\s+'));
  return parts.isEmpty || parts.first.isEmpty ? 'Someone' : parts.first;
}

String _kmText(double km) =>
    km < 1 ? 'under 1 km' : '${km.toStringAsFixed(km < 10 ? 1 : 0)} km';

String _agoText(dynamic ts) {
  if (ts is! Timestamp) return '';
  final mins = DateTime.now().difference(ts.toDate()).inMinutes;
  if (mins < 1) return 'just now';
  if (mins < 60) return '$mins min ago';
  return '${mins ~/ 60} h ago';
}

// ─────────────────────────────────────────────────────────────────
// SETTINGS
// ─────────────────────────────────────────────────────────────────

class NearbyHelpSettings {
  bool enabled;
  List<String> types;
  int radiusKm;
  bool consented;

  NearbyHelpSettings({
    required this.enabled,
    required this.types,
    required this.radiusKm,
    required this.consented,
  });
}

Future<NearbyHelpSettings> loadNearbyHelpSettings() async {
  final prefs = await SharedPreferences.getInstance();
  return NearbyHelpSettings(
    enabled: prefs.getBool('help_nearby') ?? false,
    types: prefs.getStringList('help_types') ?? ['EMERGENCY'],
    radiusKm: prefs.getInt('help_radius_km') ?? 10,
    consented: prefs.getBool('help_consented') ?? false,
  );
}

Future<void> saveNearbyHelpSettings(NearbyHelpSettings s) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool('help_nearby', s.enabled);
  await prefs.setStringList('help_types', s.types);
  await prefs.setInt('help_radius_km', s.radiusKm);
  await prefs.setBool('help_consented', s.consented);

  final deviceId = await getDeviceId();
  final update = <String, dynamic>{
    'helpNearby': s.enabled,
    'helpTypes': s.types,
    'helpRadiusKm': s.radiusKm,
  };
  if (!s.enabled) {
    // Turning it off removes the stored rough location too.
    update['helpLat'] = FieldValue.delete();
    update['helpLng'] = FieldValue.delete();
    update['helpSeenAt'] = FieldValue.delete();
  }
  await FirebaseFirestore.instance
      .collection('devices')
      .doc(deviceId)
      .update(update);

  if (s.enabled) await updateHelperLocation(force: true);
}

/// Saves the helper's rough location (about 1 km) so the Cloud Function
/// can match them to nearby alerts. Throttled to once every 15 minutes
/// unless [force] is true. Does nothing when the feature is off.
Future<void> updateHelperLocation({bool force = false}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('help_nearby') ?? false)) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    final last = prefs.getInt('help_last_update') ?? 0;
    if (!force && now - last < 15 * 60 * 1000) return;

    if (!await Geolocator.isLocationServiceEnabled()) return;
    final perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) return;

    Position? pos;
    try {
      pos = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.medium,
          timeLimit: const Duration(seconds: 15));
    } catch (_) {
      pos = await Geolocator.getLastKnownPosition();
    }
    if (pos == null) return;

    // Round to 2 decimals (about 1 km) - rough area only.
    double round2(double v) => (v * 100).roundToDouble() / 100;

    final deviceId = await getDeviceId();
    await FirebaseFirestore.instance.collection('devices').doc(deviceId).update({
      'helpLat': round2(pos.latitude),
      'helpLng': round2(pos.longitude),
      'helpSeenAt': FieldValue.serverTimestamp(),
    });
    await prefs.setInt('help_last_update', now);
  } catch (e) {
    debugPrint('Helper location update error: $e');
  }
}

// ─────────────────────────────────────────────────────────────────
// CONTROLLER - started once from AppShell
// ─────────────────────────────────────────────────────────────────

class NearbyHelpController with WidgetsBindingObserver {
  NearbyHelpController._();
  static final NearbyHelpController instance = NearbyHelpController._();

  bool _started = false;
  Timer? _timer;

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);

    updateHelperLocation();
    _timer = Timer.periodic(
        const Duration(minutes: 20), (_) => updateHelperLocation());

    // Push tapped while the app was in the background.
    FirebaseMessaging.onMessageOpenedApp.listen(_openFromMessage);
    // Push tapped while the app was closed.
    FirebaseMessaging.instance.getInitialMessage().then((m) {
      if (m != null) {
        // Give the first screen a moment to build.
        Future.delayed(
            const Duration(milliseconds: 800), () => _openFromMessage(m));
      }
    });
    // Push arriving while the app is open on screen.
    FirebaseMessaging.onMessage.listen(_showInAppPrompt);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) updateHelperLocation();
  }

  void _openFromMessage(RemoteMessage m) {
    if (m.data['kind'] != 'NEARBY') return;
    final alertId = m.data['alertId'];
    if (alertId == null || alertId.isEmpty) return;
    nearbyNavigatorKey.currentState?.push(MaterialPageRoute(
        builder: (_) => NearbyAlertScreen(alertId: alertId)));
  }

  void _showInAppPrompt(RemoteMessage m) {
    if (m.data['kind'] != 'NEARBY') return;
    final ctx = nearbyNavigatorKey.currentContext;
    final alertId = m.data['alertId'];
    if (ctx == null || alertId == null) return;
    Vibration.vibrate(pattern: [0, 500, 200, 500]);
    showDialog(
      context: ctx,
      builder: (dCtx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: Text(m.notification?.title ?? 'Someone nearby needs help'),
        content: Text(m.notification?.body ?? ''),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: const Text('Not now', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.green),
            onPressed: () {
              Navigator.of(dCtx).pop();
              _openFromMessage(m);
            },
            child: const Text('View'),
          ),
        ],
      ),
    );
  }

  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
  }
}

// ─────────────────────────────────────────────────────────────────
// SETTINGS SCREEN
// ─────────────────────────────────────────────────────────────────

class NearbyHelpSettingsScreen extends StatefulWidget {
  const NearbyHelpSettingsScreen({super.key});
  @override
  State<NearbyHelpSettingsScreen> createState() =>
      _NearbyHelpSettingsScreenState();
}

class _NearbyHelpSettingsScreenState extends State<NearbyHelpSettingsScreen> {
  NearbyHelpSettings? _s;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    loadNearbyHelpSettings().then((s) {
      if (mounted) setState(() => _s = s);
    });
  }

  Future<bool> _askConsent() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Help people nearby'),
        content: const Text(
          'When this is on, Guardian SOS keeps your rough location '
          '(to about 1 km) so it can alert you when someone near you '
          'needs help.\n\n'
          'Other users never see your location unless you tap '
          '"I\'m coming" on an alert. Then the person you are helping, '
          'and their group, can see you approaching until the alert ends.\n\n'
          'Helping is always your choice, and you can switch this off at '
          'any time.',
          style: TextStyle(color: Colors.white70, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.green),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('I agree'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _toggle(bool v) async {
    final s = _s!;
    if (v && !s.consented) {
      if (!await _askConsent()) return;
      s.consented = true;
    }
    if (v) {
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Location permission is needed for this')));
        }
        return;
      }
    }
    setState(() => s.enabled = v);
  }

  Future<void> _save() async {
    final s = _s!;
    if (s.enabled && s.types.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Choose at least one type of incident')));
      return;
    }
    setState(() => _saving = true);
    try {
      await saveNearbyHelpSettings(s);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(s.enabled
              ? 'Saved. You will be alerted to incidents within ${s.radiusKm} km.'
              : 'Saved. Nearby alerts are off.'),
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
      appBar: AppBar(title: const Text('Help people nearby')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  'Be alerted when someone near you needs help, even if they '
                  'are not in your club or group. You only see the exact '
                  'location once you tap "I\'m coming".',
                  style: TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Help people nearby',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                  subtitle: Text(s.enabled ? 'On' : 'Off',
                      style: const TextStyle(color: Colors.grey)),
                  value: s.enabled,
                  onChanged: _toggle,
                ),
                const Divider(),
                const Text('Alert me about',
                    style: TextStyle(
                        fontWeight: FontWeight.bold, color: Colors.orange)),
                ...kHelpCategories.entries.map((e) => CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: s.types.contains(e.key),
                      title: Text(e.value),
                      activeColor: Colors.orange,
                      onChanged: s.enabled
                          ? (v) => setState(() {
                                if (v == true) {
                                  s.types = [...s.types, e.key];
                                } else {
                                  s.types =
                                      s.types.where((t) => t != e.key).toList();
                                }
                              })
                          : null,
                    )),
                const SizedBox(height: 12),
                const Text('How far away',
                    style: TextStyle(
                        fontWeight: FontWeight.bold, color: Colors.orange)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: kHelpRadiusOptions.map((km) {
                    final selected = s.radiusKm == km;
                    return ChoiceChip(
                      label: Text('$km km'),
                      selected: selected,
                      selectedColor: Colors.orange,
                      onSelected: s.enabled
                          ? (_) => setState(() => s.radiusKm = km)
                          : null,
                    );
                  }).toList(),
                ),
                const SizedBox(height: 16),
                const Text(
                  'Your rough location updates when you open the app, and '
                  'every 20 minutes while it is open.',
                  style: TextStyle(color: Colors.grey, fontSize: 12),
                ),
                const SizedBox(height: 24),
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
              ],
            ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────
// LIST OF INCIDENTS NEAR ME
// ─────────────────────────────────────────────────────────────────

class NearbyIncidentsScreen extends StatefulWidget {
  const NearbyIncidentsScreen({super.key});
  @override
  State<NearbyIncidentsScreen> createState() => _NearbyIncidentsScreenState();
}

class _NearbyIncidentsScreenState extends State<NearbyIncidentsScreen> {
  NearbyHelpSettings? _s;
  Position? _me;
  String _deviceId = '';
  String _companyId = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = await loadNearbyHelpSettings();
    final id = await getDeviceId();
    final company = await getSavedCompanyId() ?? '';
    Position? me;
    try {
      me = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.medium,
          timeLimit: const Duration(seconds: 15));
    } catch (_) {
      me = await Geolocator.getLastKnownPosition();
    }
    if (mounted) {
      setState(() {
        _s = s;
        _deviceId = id;
        _companyId = company;
        _me = me;
      });
    }
  }

  Future<void> _openSettings() async {
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => const NearbyHelpSettingsScreen()));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Incidents near me'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'Settings',
            onPressed: _openSettings,
          ),
        ],
      ),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : !s.enabled
              ? _off()
              : _me == null
                  ? const Center(
                      child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                          'Could not get your location. Check that location '
                          'is on, then open this screen again.',
                          textAlign: TextAlign.center),
                    ))
                  : _list(s),
    );
  }

  Widget _off() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.volunteer_activism, size: 64, color: Colors.green),
            const SizedBox(height: 16),
            const Text('Help people nearby is off',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'Switch it on to be alerted when someone near you needs help, '
              'even if they are not in your club or group.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.green),
              onPressed: _openSettings,
              child: const Text('Switch it on'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(NearbyHelpSettings s) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: FirebaseFirestore.instance
          .collection('alerts')
          .where('status', isEqualTo: 'ACTIVE')
          .snapshots(),
      builder: (context, snap) {
        if (!snap.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final me = _me!;
        final items = <Map<String, dynamic>>[];
        for (final doc in snap.data!.docs) {
          final d = doc.data();
          if (d['deviceId'] == _deviceId) continue;
          if (d['companyId'] == _companyId) continue; // shown in your own group
          final type = (d['helpType'] ?? 'SOS').toString();
          if (!s.types.contains(helpCategoryFor(type))) continue;
          final lat = (d['lat'] is num) ? (d['lat'] as num).toDouble() : 0.0;
          final lng = (d['lng'] is num) ? (d['lng'] as num).toDouble() : 0.0;
          if (lat == 0 && lng == 0) continue;
          final km = distanceKm(me.latitude, me.longitude, lat, lng);
          if (km > s.radiusKm) continue;
          items.add({'id': doc.id, 'km': km, ...d});
        }
        items.sort((a, b) => (a['km'] as double).compareTo(b['km'] as double));

        if (items.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'No one within ${s.radiusKm} km needs help right now.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
            ),
          );
        }

        return ListView.separated(
          itemCount: items.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (context, i) {
            final a = items[i];
            final type = (a['helpType'] ?? 'SOS').toString();
            final responders = (a['responders'] as List?)?.length ?? 0;
            return ListTile(
              leading: CircleAvatar(
                backgroundColor: helpTypeColor(type),
                child: Icon(helpTypeIcon(type), color: Colors.white),
              ),
              title: Text(
                  '${_firstName((a['userName'] ?? '').toString())} - ${helpTypeLabel(type)}'),
              subtitle: Text(
                '${_kmText(a['km'] as double)} away · ${_agoText(a['createdAt'])}'
                '${responders > 0 ? ' · $responders responding' : ''}',
                style: const TextStyle(color: Colors.grey),
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (_) =>
                          NearbyAlertScreen(alertId: a['id'] as String))),
            );
          },
        );
      },
    );
  }
}

// ─────────────────────────────────────────────────────────────────
// ONE INCIDENT - "I'M COMING"
// ─────────────────────────────────────────────────────────────────

class NearbyAlertScreen extends StatefulWidget {
  final String alertId;
  const NearbyAlertScreen({super.key, required this.alertId});
  @override
  State<NearbyAlertScreen> createState() => _NearbyAlertScreenState();
}

class _NearbyAlertScreenState extends State<NearbyAlertScreen> {
  String _deviceId = '';
  Position? _me;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    getDeviceId().then((id) {
      if (mounted) setState(() => _deviceId = id);
    });
    _locate();
  }

  Future<void> _locate() async {
    Position? me;
    try {
      me = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 15));
    } catch (_) {
      me = await Geolocator.getLastKnownPosition();
    }
    if (mounted) setState(() => _me = me);
  }

  DocumentReference<Map<String, dynamic>> get _ref =>
      FirebaseFirestore.instance.collection('alerts').doc(widget.alertId);

  Future<void> _imComing(Map<String, dynamic> alert) async {
    setState(() => _busy = true);
    try {
      final profile = await FirebaseFirestore.instance
          .collection('profiles')
          .doc(_deviceId)
          .get();
      final myName = ((profile.data()?['name'] ?? '') as String).isNotEmpty
          ? profile.data()!['name'] as String
          : 'A nearby helper';
      final myCompany = await getSavedCompanyId() ?? '';

      final fresh = await _ref.get();
      final existing = (fresh.data()?['responders'] as List?)
              ?.whereType<Map>()
              .where((r) => r['deviceId'] != _deviceId)
              .toList() ??
          <Map>[];
      final me = _me;
      await _ref.update({
        'responders': [
          ...existing,
          {
            'deviceId': _deviceId,
            'name': myName,
            'respondingAt': DateTime.now().toIso8601String(),
            'nearbyHelper': true,
            'helperCompanyId': myCompany,
            if (me != null) 'lat': me.latitude,
            if (me != null) 'lng': me.longitude,
          },
        ],
        'respondingBy': myName,
        'respondingAt': FieldValue.serverTimestamp(),
      });
      await startLocationService(
          widget.alertId, (alert['companyId'] ?? '').toString(),
          mode: 'responder', deviceId: _deviceId);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: const Text(
              'Thank you. They can see you are on the way.'),
          backgroundColor: Colors.green[800],
        ));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Could not respond: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopResponding() async {
    setState(() => _busy = true);
    try {
      await stopLocationService();
      final fresh = await _ref.get();
      final remaining = (fresh.data()?['responders'] as List?)
              ?.whereType<Map>()
              .where((r) => r['deviceId'] != _deviceId)
              .toList() ??
          <Map>[];
      await _ref.update({
        'responders': remaining,
        'respondingBy': remaining.isNotEmpty
            ? (remaining.last['name'] ?? '').toString()
            : null,
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _navigate(double lat, double lng) async {
    final nav = Uri.parse('google.navigation:q=$lat,$lng');
    if (await canLaunchUrl(nav)) {
      await launchUrl(nav, mode: LaunchMode.externalApplication);
    } else {
      await launchUrl(
          Uri.parse(
              'https://www.google.com/maps/dir/?api=1&destination=$lat,$lng'),
          mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Someone nearby needs help')),
      body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: _ref.snapshots(),
        builder: (context, snap) {
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final a = snap.data!.data();
          if (a == null) {
            return const Center(child: Text('This alert no longer exists.'));
          }
          final type = (a['helpType'] ?? 'SOS').toString();
          final name = _firstName((a['userName'] ?? '').toString());
          final status = (a['status'] ?? '').toString();
          final lat = (a['lat'] is num) ? (a['lat'] as num).toDouble() : 0.0;
          final lng = (a['lng'] is num) ? (a['lng'] as num).toDouble() : 0.0;
          final responders =
              (a['responders'] as List?)?.whereType<Map>().toList() ?? <Map>[];
          final iAmComing = responders.any((r) => r['deviceId'] == _deviceId);
          final others =
              responders.where((r) => r['deviceId'] != _deviceId).length;
          final me = _me;
          final km = (me != null && (lat != 0 || lng != 0))
              ? distanceKm(me.latitude, me.longitude, lat, lng)
              : null;
          final phone = (a['mobilePhone'] ?? '').toString();
          final message = (a['customMessage'] ?? '').toString();

          return ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Row(children: [
                CircleAvatar(
                  radius: 28,
                  backgroundColor: helpTypeColor(type),
                  child: Icon(helpTypeIcon(type), color: Colors.white, size: 30),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(helpTypeLabel(type),
                          style: const TextStyle(
                              fontSize: 22, fontWeight: FontWeight.bold)),
                      Text('$name · ${_agoText(a['createdAt'])}',
                          style: const TextStyle(color: Colors.white70)),
                    ],
                  ),
                ),
              ]),
              const SizedBox(height: 20),
              if (km != null)
                Text('${_kmText(km)} from you',
                    style: const TextStyle(
                        fontSize: 28, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              Text(
                others == 0
                    ? 'No one is responding yet.'
                    : '$others ${others == 1 ? "person is" : "people are"} already responding.',
                style: TextStyle(
                    color: others == 0 ? Colors.orange : Colors.green,
                    fontSize: 15),
              ),
              const SizedBox(height: 24),
              if (status != 'ACTIVE') ...[
                const Text(
                  'This alert has ended. Thank you for being willing to help.',
                  style: TextStyle(fontSize: 16),
                ),
              ] else if (!iAmComing) ...[
                const Text(
                  'Tap "I\'m coming" to see the exact location and contact '
                  'details. Only go if it is safe for you. In a life-threatening '
                  'emergency, also call 112 or 10177.',
                  style: TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  height: 60,
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.directions_run, size: 28),
                    label: const Text("I'M COMING",
                        style: TextStyle(
                            fontSize: 20, fontWeight: FontWeight.bold)),
                    style:
                        ElevatedButton.styleFrom(backgroundColor: Colors.green),
                    onPressed: _busy || _deviceId.isEmpty
                        ? null
                        : () => _imComing(a),
                  ),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text("Can't help right now",
                      style: TextStyle(color: Colors.grey)),
                ),
              ] else ...[
                if (message.isNotEmpty) ...[
                  Text('"$message"',
                      style: const TextStyle(
                          fontStyle: FontStyle.italic, fontSize: 15)),
                  const SizedBox(height: 16),
                ],
                SizedBox(
                  height: 56,
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.navigation),
                    label: const Text('NAVIGATE',
                        style: TextStyle(
                            fontSize: 18, fontWeight: FontWeight.bold)),
                    style:
                        ElevatedButton.styleFrom(backgroundColor: Colors.blue),
                    onPressed: (lat == 0 && lng == 0)
                        ? null
                        : () => _navigate(lat, lng),
                  ),
                ),
                const SizedBox(height: 12),
                if (phone.isNotEmpty)
                  SizedBox(
                    height: 56,
                    child: ElevatedButton.icon(
                      icon: const Icon(Icons.call),
                      label: Text('CALL $name',
                          style: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.bold)),
                      style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.green),
                      onPressed: () => launchUrl(Uri.parse('tel:$phone')),
                    ),
                  ),
                const SizedBox(height: 12),
                const Text(
                  'Your location is being shared with them until the alert '
                  'ends or you stop responding.',
                  style: TextStyle(color: Colors.grey, fontSize: 12),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: _busy ? null : _stopResponding,
                  child: const Text('Stop responding',
                      style: TextStyle(color: Colors.orange)),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}
