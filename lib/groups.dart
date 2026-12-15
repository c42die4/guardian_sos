// v1.23 MULTIPLE GROUPS
//
// A phone has ONE main group (its companyId, chosen at sign-up) and can
// join EXTRA groups as a member (e.g. a biker in a complex who also
// rides with Highway Devils).
//
//  - devices/{id}.extraCompanyIds : the extra groups
//  - alerts get companyIds: [main, ...chosen extras]; the Cloud
//    Function alerts every group in that list
//  - the "Alerting:" bar on the main screen lets the person choose which
//    extra groups hear their SOS. The main group is always alerted.
//  - officer dashboards show alerts from their own group AND alerts that
//    were sent to their group from people whose main group is elsewhere

import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'main.dart';

/// Bumped whenever groups are joined or left, so the Alerting bar refreshes.
final ValueNotifier<int> groupsChanged = ValueNotifier<int>(0);

class ExtraGroup {
  final String id;
  final String name;
  final String color; // hex like #E53935
  ExtraGroup(this.id, this.name, this.color);

  Map<String, String> toJson() => {'id': id, 'name': name, 'color': color};
  static ExtraGroup fromJson(Map<String, dynamic> j) => ExtraGroup(
      (j['id'] ?? '').toString(),
      (j['name'] ?? '').toString(),
      (j['color'] ?? '#888888').toString());
}

Color _hex(String h) {
  final s = h.replaceAll('#', '');
  final v = int.tryParse(s.length == 6 ? 'FF$s' : s, radix: 16);
  return v == null ? Colors.grey : Color(v);
}

// ─────────────────────────────────────────────────────────────────
// LOCAL STORAGE
// ─────────────────────────────────────────────────────────────────

Future<List<ExtraGroup>> loadExtraGroups() async {
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs.getString('extra_groups');
  if (raw == null || raw.isEmpty) return [];
  try {
    return (jsonDecode(raw) as List)
        .whereType<Map>()
        .map((m) => ExtraGroup.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  } catch (_) {
    return [];
  }
}

Future<void> _saveExtraGroups(List<ExtraGroup> groups) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
      'extra_groups', jsonEncode(groups.map((g) => g.toJson()).toList()));
}

/// Extra groups switched OFF in the Alerting bar.
Future<Set<String>> _loadMutedGroups() async {
  final prefs = await SharedPreferences.getInstance();
  return (prefs.getStringList('alert_muted_groups') ?? []).toSet();
}

Future<void> _saveMutedGroups(Set<String> ids) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setStringList('alert_muted_groups', ids.toList());
}

/// The groups an SOS from this phone goes to: the main group always,
/// plus every extra group that isn't switched off.
Future<List<String>> alertTargetCompanyIds(String mainCompanyId) async {
  final extras = await loadExtraGroups();
  final muted = await _loadMutedGroups();
  return [
    mainCompanyId,
    ...extras.map((g) => g.id).where((id) => id != mainCompanyId && !muted.contains(id)),
  ];
}

/// After a reinstall the phone's local list is empty; rebuild it from
/// the device record so extra groups survive.
Future<void> syncExtraGroupsFromServer() async {
  try {
    final deviceId = await getDeviceId();
    final doc = await FirebaseFirestore.instance
        .collection('devices')
        .doc(deviceId)
        .get();
    final ids = ((doc.data()?['extraCompanyIds'] as List?) ?? [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList();
    final groups = <ExtraGroup>[];
    for (final id in ids) {
      final c = await FirebaseFirestore.instance
          .collection('companies')
          .doc(id)
          .get();
      if (!c.exists) continue;
      final d = c.data()!;
      groups.add(ExtraGroup(id, (d['name'] ?? id).toString(),
          (d['primaryColor'] ?? '#888888').toString()));
    }
    await _saveExtraGroups(groups);
  } catch (e) {
    debugPrint('Extra groups sync error: $e');
  }
}

// ─────────────────────────────────────────────────────────────────
// ALERTS FOR AN OFFICER'S GROUP (own group + sent to it from elsewhere)
// ─────────────────────────────────────────────────────────────────

/// Active alerts an officer of [companyId] should see, oldest first:
/// alerts from the group's own members, plus alerts that members of
/// OTHER main groups sent to this group as an extra group.
Stream<List<QueryDocumentSnapshot>> activeAlertsForGroup(String companyId) {
  final db = FirebaseFirestore.instance.collection('alerts');
  late StreamController<List<QueryDocumentSnapshot>> ctrl;
  StreamSubscription? a;
  StreamSubscription? b;
  List<QueryDocumentSnapshot> own = [];
  List<QueryDocumentSnapshot> shared = [];

  void emit() {
    final byId = <String, QueryDocumentSnapshot>{};
    for (final d in [...own, ...shared]) {
      byId[d.id] = d;
    }
    final list = byId.values.toList();
    int ts(QueryDocumentSnapshot d) {
      final t = (d.data() as Map<String, dynamic>)['timestamp'];
      return t is Timestamp ? t.millisecondsSinceEpoch : 0;
    }
    list.sort((x, y) => ts(x).compareTo(ts(y)));
    if (!ctrl.isClosed) ctrl.add(list);
  }

  ctrl = StreamController<List<QueryDocumentSnapshot>>(
    onListen: () {
      a = db
          .where('status', isEqualTo: 'ACTIVE')
          .where('companyId', isEqualTo: companyId)
          .snapshots()
          .listen((s) {
        own = s.docs;
        emit();
      }, onError: (e) => debugPrint('Own alerts error: $e'));
      b = db
          .where('companyIds', arrayContains: companyId)
          .snapshots()
          .listen((s) {
        shared = s.docs.where((d) {
          final m = d.data() as Map<String, dynamic>;
          return m['status'] == 'ACTIVE' && m['companyId'] != companyId;
        }).toList();
        emit();
      }, onError: (e) => debugPrint('Shared alerts error: $e'));
    },
    onCancel: () async {
      await a?.cancel();
      await b?.cancel();
    },
  );
  return ctrl.stream;
}

// ─────────────────────────────────────────────────────────────────
// "ALERTING:" BAR - only shown when the phone has extra groups
// ─────────────────────────────────────────────────────────────────

class AlertingBar extends StatefulWidget {
  final String mainCompanyId;
  final String mainCompanyName;
  const AlertingBar(
      {super.key, required this.mainCompanyId, required this.mainCompanyName});
  @override
  State<AlertingBar> createState() => _AlertingBarState();
}

class _AlertingBarState extends State<AlertingBar> {
  List<ExtraGroup> _extras = [];
  Set<String> _muted = {};

  @override
  void initState() {
    super.initState();
    groupsChanged.addListener(_load);
    _load();
    syncExtraGroupsFromServer().then((_) => _load());
  }

  @override
  void dispose() {
    groupsChanged.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final e = await loadExtraGroups();
    final m = await _loadMutedGroups();
    if (mounted) {
      setState(() {
        _extras = e.where((g) => g.id != widget.mainCompanyId).toList();
        _muted = m;
      });
    }
  }

  Future<void> _choose() async {
    final muted = {..._muted};
    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          backgroundColor: Colors.grey[900],
          title: const Text('Which groups should hear your SOS?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CheckboxListTile(
                value: true,
                onChanged: null,
                title: Text(widget.mainCompanyName),
                subtitle: const Text('Your main group, always alerted',
                    style: TextStyle(color: Colors.grey, fontSize: 12)),
              ),
              ..._extras.map((g) => CheckboxListTile(
                    value: !muted.contains(g.id),
                    activeColor: _hex(g.color),
                    title: Text(g.name),
                    onChanged: (v) => setD(() {
                      if (v == true) {
                        muted.remove(g.id);
                      } else {
                        muted.add(g.id);
                      }
                    }),
                  )),
            ],
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.green),
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
    await _saveMutedGroups(muted);
    if (mounted) setState(() => _muted = muted);
  }

  @override
  Widget build(BuildContext context) {
    if (_extras.isEmpty) return const SizedBox.shrink();
    final names = [
      widget.mainCompanyName,
      ..._extras.where((g) => !_muted.contains(g.id)).map((g) => g.name),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: _choose,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.white10,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white24),
          ),
          child: Row(
            children: [
              const Icon(Icons.campaign, color: Colors.orange),
              const SizedBox(width: 10),
              Expanded(
                child: Text('Alerting: ${names.join(' + ')}',
                    style: const TextStyle(fontSize: 14)),
              ),
              const Text('Change',
                  style: TextStyle(
                      color: Colors.orange, fontWeight: FontWeight.bold)),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────
// MY GROUPS SCREEN
// ─────────────────────────────────────────────────────────────────

class MyGroupsScreen extends StatefulWidget {
  const MyGroupsScreen({super.key});
  @override
  State<MyGroupsScreen> createState() => _MyGroupsScreenState();
}

class _MyGroupsScreenState extends State<MyGroupsScreen> {
  List<ExtraGroup> _extras = [];
  bool _busy = false;
  String _mainId = '';
  String _mainName = '';

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    _mainId = await getSavedCompanyId() ?? '';
    _mainName = prefs.getString('company_name') ?? 'Your group';
    await _load();
    await syncExtraGroupsFromServer();
    await _load();
  }

  Future<void> _load() async {
    final e = await loadExtraGroups();
    if (mounted) {
      setState(() => _extras = e.where((g) => g.id != _mainId).toList());
    }
  }

  Future<void> _join() async {
    final ctrl = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Join another group'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Enter the member code you were given by the club, complex '
              'or group. Its responders will receive your SOS alerts, with '
              'your name, location and medical details.',
              style: TextStyle(color: Colors.white70, fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                  labelText: 'Member code', border: OutlineInputBorder()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.green),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('Join'),
          ),
        ],
      ),
    );
    if (code == null || code.isEmpty) return;

    setState(() => _busy = true);
    try {
      final snap = await FirebaseFirestore.instance
          .collection('companies')
          .where('clientCode', isEqualTo: code.toUpperCase())
          .limit(1)
          .get();
      if (snap.docs.isEmpty) {
        _toast('That code was not found. Check it and try again.');
        return;
      }
      final c = snap.docs.first;
      if (c.id == _mainId ||
          _extras.any((g) => g.id == c.id)) {
        _toast('You are already in that group.');
        return;
      }
      if (c.data()['isActive'] == false) {
        _toast('That group is not active.');
        return;
      }
      final deviceId = await getDeviceId();
      await FirebaseFirestore.instance
          .collection('devices')
          .doc(deviceId)
          .update({
        'extraCompanyIds': FieldValue.arrayUnion([c.id])
      });
      final g = ExtraGroup(c.id, (c.data()['name'] ?? c.id).toString(),
          (c.data()['primaryColor'] ?? '#888888').toString());
      await _saveExtraGroups([..._extras, g]);
      await _load();
      groupsChanged.value++;
      _toast('You joined ${g.name}.', ok: true);
    } catch (e) {
      _toast('Could not join: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _leave(ExtraGroup g) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: Text('Leave ${g.name}?'),
        content: const Text(
            'They will no longer receive your SOS alerts. You can join '
            'again later with their code.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final deviceId = await getDeviceId();
      await FirebaseFirestore.instance
          .collection('devices')
          .doc(deviceId)
          .update({
        'extraCompanyIds': FieldValue.arrayRemove([g.id])
      });
      await _saveExtraGroups(_extras.where((x) => x.id != g.id).toList());
      await _load();
      groupsChanged.value++;
      _toast('You left ${g.name}.', ok: true);
    } catch (e) {
      _toast('Could not leave: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String msg, {bool ok = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: ok ? Colors.green[800] : null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('My groups')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'Your SOS goes to your main group, and to any other groups you '
            'join here. Choose which ones to alert with the "Alerting" bar '
            'on the main screen.',
            style: TextStyle(color: Colors.white70, fontSize: 13),
          ),
          const SizedBox(height: 16),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.home, color: Colors.orange),
            title: Text(_mainName,
                style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: const Text('Main group',
                style: TextStyle(color: Colors.grey)),
          ),
          const Divider(),
          if (_extras.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('No other groups yet.',
                  style: TextStyle(color: Colors.grey)),
            ),
          ..._extras.map((g) => ListTile(
                contentPadding: EdgeInsets.zero,
                leading: CircleAvatar(backgroundColor: _hex(g.color), radius: 10),
                title: Text(g.name),
                subtitle: const Text('Member',
                    style: TextStyle(color: Colors.grey)),
                trailing: TextButton(
                  onPressed: _busy ? null : () => _leave(g),
                  child: const Text('Leave',
                      style: TextStyle(color: Colors.redAccent)),
                ),
              )),
          const SizedBox(height: 20),
          SizedBox(
            height: 50,
            child: ElevatedButton.icon(
              icon: const Icon(Icons.group_add),
              label: const Text('JOIN ANOTHER GROUP',
                  style: TextStyle(fontSize: 16)),
              style: ElevatedButton.styleFrom(backgroundColor: Colors.green),
              onPressed: _busy ? null : _join,
            ),
          ),
        ],
      ),
    );
  }
}
