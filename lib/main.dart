// main.dart
//
// BINsight Flutter app (V3.0):
// - Home tab with grid overview of all bins
// - Individual tabs per channel (0–7)
// - Settings tab with debug scan
// - Inventory change tracking with "last checked" baseline
// - VS Code blue theme with neutral tones
// - Removed debug terminal from bin tabs
//
// pubspec.yaml deps (keep):
//   flutter_blue_plus: ^1.31.17
//   permission_handler: ^11.3.1
//   shared_preferences: ^2.3.2

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

const buildMarker = 'BUILD MARKER V3.0 12-1 2025'; // anything unique

void main() {
  debugPrint('>>> $buildMarker <<<'); // must appear once in console at startup
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BINsight',
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF007ACC), // VS Code blue
        brightness: Brightness.light,
        scaffoldBackgroundColor: const Color(0xFFF5F5F0), // Light beige
        cardTheme: CardThemeData(
          elevation: 2,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          color: Colors.white,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF007ACC),
          foregroundColor: Colors.white,
          elevation: 0,
        ),
        useMaterial3: true,
      ),
      home: const BleConnectPage(),
    );
  }
}

class BleConnectPage extends StatefulWidget {
  const BleConnectPage({super.key});
  @override
  State<BleConnectPage> createState() => _BleConnectPageState();
}

class BinStatus {
  final int channel;
  final int binNumber;
  final int count;
  final String name;
  final int lastCheckedCount; // for delta tracking

  BinStatus(this.channel, this.binNumber, this.count, this.name, {this.lastCheckedCount = 0});

  BinStatus copyWith({String? name, int? count, int? binNumber, int? lastCheckedCount}) => BinStatus(
        channel,
        binNumber ?? this.binNumber,
        count ?? this.count,
        name ?? this.name,
        lastCheckedCount: lastCheckedCount ?? this.lastCheckedCount,
      );

  int get delta => count - lastCheckedCount;
  bool get hasChanged => delta != 0;
}

class _BleConnectPageState extends State<BleConnectPage> {
  // BLE
  BluetoothDevice? device;
  BluetoothCharacteristic? rxChar; // write
  BluetoothCharacteristic? txChar; // notify
  StreamSubscription<List<int>>? txSub;

  // UI/state
  String connStatus = "Disconnected";
  String hubLog = ""; // kept for Settings tab only
  int selectedTab = 0;

  // Data
  final Map<int, BinStatus> bins = {};
  final Map<int, String> localNames = {};

  // UUIDs (must match ESP32)
  final Guid serviceUUID = Guid("12345678-1234-1234-1234-1234567890ab");
  final Guid rxCharUUID = Guid("12345678-1234-1234-1234-1234567890ac"); // write
  final Guid txCharUUID = Guid("12345678-1234-1234-1234-1234567890ad"); // notify

  // Debug Scan buffer
  final List<ScanResult> _seen = [];
  bool _isScanning = false;

  // ---------- Permissions & adapter ----------
  Future<bool> requestBluetoothPermissions() async {
    final statuses = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.location,
    ].request();

    // Check if all required permissions are granted
    bool allGranted = statuses[Permission.bluetoothScan]?.isGranted == true &&
        statuses[Permission.bluetoothConnect]?.isGranted == true;

    // Location permission is optional on newer Android versions with neverForLocation flag
    // but we still check it for older versions
    if (!allGranted) {
      setState(() => connStatus = "⚠️ Bluetooth permissions required. Please grant all permissions.");
      return false;
    }

    return true;
  }

  Future<bool> _ensureAdapterReady() async {
    final state = await FlutterBluePlus.adapterState.first;
    if (state != BluetoothAdapterState.on) {
      setState(() => connStatus = "⚠️ Bluetooth adapter is ${state.name}. Turn Bluetooth ON.");
      return false;
    }
    final loc = await Permission.location.serviceStatus;
    if (!loc.isEnabled) {
      setState(() => connStatus = "⚠️ Location Services are OFF. Turn Location ON to scan BLE.");
      return false;
    }
    return true;
  }

  // ---------- Local name & last checked count cache ----------
  Future<void> _loadLocalData() async {
    final prefs = await SharedPreferences.getInstance();
    for (var ch = 0; ch < 8; ch++) {
      final name = prefs.getString('bin_name_ch_$ch');
      if (name != null && name.isNotEmpty) localNames[ch] = name;

      // Load last checked count
      final lastChecked = prefs.getInt('bin_last_checked_ch_$ch') ?? 0;
      if (bins.containsKey(ch)) {
        bins[ch] = bins[ch]!.copyWith(lastCheckedCount: lastChecked);
      }
    }
    setState(() {});
  }

  Future<void> _saveLocalName(int ch, String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('bin_name_ch_$ch', name);
    localNames[ch] = name;
    if (bins.containsKey(ch)) bins[ch] = bins[ch]!.copyWith(name: name);
    setState(() {});
  }

  Future<void> _saveLastCheckedCount(int ch, int count) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('bin_last_checked_ch_$ch', count);
    if (bins.containsKey(ch)) {
      bins[ch] = bins[ch]!.copyWith(lastCheckedCount: count);
    }
    setState(() {});
  }

  Future<void> _acknowledgeAllChanges() async {
    for (var ch = 0; ch < 8; ch++) {
      if (bins.containsKey(ch)) {
        await _saveLastCheckedCount(ch, bins[ch]!.count);
      }
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('All inventory changes acknowledged'), duration: Duration(seconds: 2)),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _loadLocalData();
  }

  @override
  void dispose() {
    txSub?.cancel();
    device?.disconnect();
    super.dispose();
  }

  // ---------- Robust scan & connect ----------
  Future<void> scanAndConnect() async {
    if (!await requestBluetoothPermissions()) return;
    if (!await _ensureAdapterReady()) return;

    setState(() => connStatus = "🔍 Scanning for BINsight_Hub...");

    final List<ScanResult> matches = [];
    StreamSubscription<List<ScanResult>>? sub;

    try {
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));

      sub = FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          final name = r.advertisementData.advName;
          final hasService = r.advertisementData.serviceUuids.contains(serviceUUID);
          if (name == "BINsight_Hub" || hasService) {
            if (!matches.any((m) => m.device.remoteId == r.device.remoteId)) {
              matches.add(r);
              setState(() => connStatus = "🔍 Found ${matches.length} candidate(s)...");
            }
          }
        }
      });

      await Future.delayed(const Duration(seconds: 10));
    } catch (e) {
      setState(() => connStatus = "❌ Scan error: $e");
      return;
    } finally {
      await FlutterBluePlus.stopScan();
      await sub?.cancel();
    }

    if (matches.isEmpty) {
      setState(() => connStatus =
          "⚠️ Hub not found.\n• Disconnect nRF Connect\n• Power-cycle ESP32\n• Wait 3–5s\n• Ensure Bluetooth & Location are ON");
      return;
    }

    ScanResult chosen = matches.first;
    if (matches.length > 1 && mounted) {
      final pick = await showDialog<ScanResult>(
        context: context,
        builder: (_) => SimpleDialog(
          title: const Text("Select BINsight Hub"),
          children: matches.map((r) {
            final n = r.advertisementData.advName.isNotEmpty
                ? r.advertisementData.advName
                : r.device.remoteId.str;
            return SimpleDialogOption(
              onPressed: () => Navigator.pop(context, r),
              child: Text(n),
            );
          }).toList(),
        ),
      );
      if (pick != null) chosen = pick;
    }

    device = chosen.device;
    final deviceName = chosen.advertisementData.advName.isNotEmpty
        ? chosen.advertisementData.advName
        : chosen.device.remoteId.str;

    setState(() => connStatus = "🔗 Connecting to $deviceName...");

    try {
      await device!.connect(timeout: const Duration(seconds: 10), autoConnect: false);
    } catch (_) {}

    try { await device!.requestMtu(185); } catch (_) {}

    setState(() => connStatus = "✅ Connected — discovering services...");
    await Future.delayed(const Duration(milliseconds: 300));

    final services = await device!.discoverServices();
    rxChar = null; txChar = null;

    for (final svc in services) {
      if (svc.uuid == serviceUUID) {
        for (final c in svc.characteristics) {
          if (c.uuid == txCharUUID && c.properties.notify) txChar = c;
          if (c.uuid == rxCharUUID && (c.properties.write || c.properties.writeWithoutResponse)) rxChar = c;
        }
      }
    }

    if (txChar == null || rxChar == null) {
      setState(() => connStatus = "⚠️ Missing RX/TX characteristic. Check UUIDs & hub firmware.");
      return;
    }

    await txChar!.setNotifyValue(true);
    txSub?.cancel();
    txSub = txChar!.onValueReceived.listen(_onHubMessage);

    setState(() => connStatus = "✅ Ready. Tap POLL ALL to refresh.");
    await _loadLocalData();
  }

  // ---------- Debug Scan ----------
  Future<void> debugScan() async {
    if (!await requestBluetoothPermissions()) return;
    if (!await _ensureAdapterReady()) return;
    _seen.clear();
    setState(() { _isScanning = true; connStatus = "🔍 Debug scanning..."; });

    StreamSubscription? sub;
    try {
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
      sub = FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          if (_seen.any((s) => s.device.remoteId == r.device.remoteId)) continue;
          _seen.add(r);
          final ad = r.advertisementData;
          debugPrint("FOUND name='${ad.advName}' id=${r.device.remoteId.str} "
              "RSSI=${r.rssi} uuids=${ad.serviceUuids.map((g)=>g.toString()).join(",")}");
          setState(() {});
        }
      });
      await Future.delayed(const Duration(seconds: 8));
    } finally {
      await FlutterBluePlus.stopScan();
      await sub?.cancel();
      setState(() { _isScanning = false; connStatus = "Debug scan complete"; });
    }
  }

  // ---------- Hub message handling ----------
  void _onHubMessage(List<int> data) {
    final msg = String.fromCharCodes(data);
    setState(() => hubLog = "${msg.trim()}\n$hubLog");
    for (final line in msg.split('\n')) {
      final s = line.trim();
      if (s.startsWith('STATUS')) _parseStatusLine(s);
    }
  }

  // STATUS ch=0 name="3/4\" pipe fittings" count=12 bin=3
  void _parseStatusLine(String line) {
    int ch = -1, count = -1, binNum = -1; String name = "";
    final rxCh = RegExp(r'ch=(\d+)');
    final rxCount = RegExp(r'count=(\d+)');
    final rxBin = RegExp(r'bin=(\d+)');
    final rxName = RegExp(r'name="(.*)"');
    final mch = rxCh.firstMatch(line);
    final mct = rxCount.firstMatch(line);
    final mbn = rxBin.firstMatch(line);
    final mnm = rxName.firstMatch(line);
    if (mch != null) ch = int.tryParse(mch.group(1)!) ?? -1;
    if (mct != null) count = int.tryParse(mct.group(1)!) ?? -1;
    if (mbn != null) binNum = int.tryParse(mbn.group(1)!) ?? -1;
    if (mnm != null) name = mnm.group(1) ?? "";
    if (ch >= 0) {
      final displayName = localNames[ch] ?? (name.isNotEmpty ? name : (binNum >= 0 ? "B$binNum" : "B?"));
      final prev = bins[ch];
      final updated = (prev == null)
          ? BinStatus(ch, binNum, count < 0 ? 0 : count, displayName)
          : prev.copyWith(
              name: displayName,
              count: count < 0 ? prev.count : count,
              binNumber: binNum < 0 ? prev.binNumber : binNum,
            );
      setState(() => bins[ch] = updated);
    }
  }

  // ---------- Send command ----------
  Future<void> sendCommand(String cmd) async {
    if (rxChar == null) { setState(() => connStatus = "⚠️ RX characteristic unavailable"); return; }
    try {
      await rxChar!.write(cmd.codeUnits, withoutResponse: true);
      setState(() => connStatus = "📤 Sent: $cmd");
    } catch (e) {
      setState(() => connStatus = "❌ Send failed: $cmd");
    }
  }

  Future<void> _send(String cmd) => sendCommand(cmd);

  // ---------- Rename dialog ----------
  Future<void> _renameBinDialog(int ch) async {
    final currentName = localNames[ch] ?? bins[ch]?.name ?? "B${bins[ch]?.binNumber ?? ch}";
    final ctrl = TextEditingController(text: currentName);
    final name = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text('Rename Bin (ch $ch)'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(labelText: 'New name', hintText: 'e.g., 3/4" pipe fittings'),
          autofocus: true,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, ctrl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (name != null && name.isNotEmpty) {
      await _send('NAME $ch $name');
      await _saveLocalName(ch, name);
      await _send('POLL $ch');
    }
  }

  // ---------- One-tap setup (no physical button) ----------
  Future<void> _oneTapSetup(int ch) async {
    try {
      await _send("RECAL $ch");
      setState(() => connStatus = "📤 RECAL $ch — entering setup...");
      await Future.delayed(const Duration(seconds: 1));

      await _send("VBTN $ch");
      setState(() => connStatus = "📤 VBTN (clear) — add 1 item...");
      await Future.delayed(const Duration(seconds: 2));

      await _send("VBTN $ch");
      setState(() => connStatus = "📤 VBTN (add item) — capturing reference...");

      await Future.delayed(const Duration(seconds: 2));
      await _send("POLL $ch");
    } catch (e) {
      setState(() => connStatus = "❌ One-tap setup failed: $e");
    }
  }

  // ---------- HOME TAB ----------
  Widget _buildHomeTab() {
    final connected = (device != null && rxChar != null && txChar != null);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Bin Overview',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: Color(0xFF2D3748)),
              ),
              ElevatedButton.icon(
                icon: const Icon(Icons.check_circle_outline),
                label: const Text('Acknowledge Changes'),
                onPressed: () => _acknowledgeAllChanges(),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF007ACC),
                  foregroundColor: Colors.white,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Real-time inventory status across all bins',
            style: TextStyle(fontSize: 14, color: Colors.grey[600]),
          ),
          const SizedBox(height: 20),

          // Grid of bins
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                childAspectRatio: 1.3,
                crossAxisSpacing: 16,
                mainAxisSpacing: 16,
              ),
              itemCount: 8,
              itemBuilder: (context, index) {
                final bin = bins[index];
                final name = localNames[index] ?? bin?.name ?? "Channel $index";
                final count = bin?.count ?? 0;
                final delta = bin?.delta ?? 0;
                final hasChanged = bin?.hasChanged ?? false;

                Color statusColor = Colors.grey[400]!;
                IconData statusIcon = Icons.circle;

                if (hasChanged) {
                  if (delta < 0) {
                    statusColor = Colors.red[400]!;
                    statusIcon = Icons.arrow_downward;
                  } else {
                    statusColor = Colors.green[400]!;
                    statusIcon = Icons.arrow_upward;
                  }
                }

                return Card(
                  child: InkWell(
                    onTap: () {
                      setState(() => selectedTab = index + 1); // +1 because Home is tab 0
                      DefaultTabController.of(context).animateTo(index + 1);
                    },
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Text(
                                  name,
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF2D3748),
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Icon(statusIcon, color: statusColor, size: 20),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              const Text(
                                'Count: ',
                                style: TextStyle(fontSize: 13, color: Color(0xFF718096)),
                              ),
                              Text(
                                '$count',
                                style: const TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF007ACC),
                                ),
                              ),
                            ],
                          ),
                          if (hasChanged) ...[
                            const SizedBox(height: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: statusColor.withOpacity(0.1),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: statusColor.withOpacity(0.3)),
                              ),
                              child: Text(
                                delta > 0 ? '+$delta' : '$delta',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: statusColor.withOpacity(0.9),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),

          // Quick actions
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ElevatedButton.icon(
                icon: const Icon(Icons.refresh),
                label: const Text("POLL ALL"),
                onPressed: connected ? () => _send("POLLALL") : null,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF007ACC),
                  foregroundColor: Colors.white,
                ),
              ),
              ElevatedButton.icon(
                icon: const Icon(Icons.bluetooth_searching),
                label: const Text("Connect"),
                onPressed: scanAndConnect,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4A5568),
                  foregroundColor: Colors.white,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------- BIN TAB (cleaned up - no hub log) ----------
  Widget _buildBinTab(int ch) {
    final connected = (device != null && rxChar != null && txChar != null);
    final b = bins[ch];

    final title = localNames[ch] ?? b?.name ?? "Channel $ch";
    final count = b?.count ?? 0;
    final binNum = b?.binNumber ?? -1;
    final delta = b?.delta ?? 0;
    final hasChanged = b?.hasChanged ?? false;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: ListView(
        children: [
          // Header Card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: const TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF2D3748),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Bin #$binNum',
                              style: TextStyle(fontSize: 14, color: Colors.grey[600]),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuButton<String>(
                        onSelected: (v) async {
                          switch (v) {
                            case 'rename':  await _renameBinDialog(ch); break;
                            case 'poll':    if (connected) await _send("POLL $ch"); break;
                            case 'led_r':   if (connected) await _send("LED $ch 1"); break;
                            case 'led_y':   if (connected) await _send("LED $ch 2"); break;
                            case 'led_g':   if (connected) await _send("LED $ch 4"); break;
                            case 'led_off': if (connected) await _send("LED $ch 0"); break;
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'rename', child: Text("Rename")),
                          PopupMenuItem(value: 'poll',   child: Text("Poll channel")),
                          PopupMenuDivider(),
                          PopupMenuItem(value: 'led_r',  child: Text("LED: Red")),
                          PopupMenuItem(value: 'led_y',  child: Text("LED: Yellow")),
                          PopupMenuItem(value: 'led_g',  child: Text("LED: Green")),
                          PopupMenuItem(value: 'led_off',child: Text("LED: Off")),
                        ],
                      ),
                    ],
                  ),
                  const Divider(height: 24),
                  Row(
                    children: [
                      Expanded(
                        child: _buildStatCard('Current Count', '$count', const Color(0xFF007ACC)),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _buildStatCard(
                          'Change',
                          delta > 0 ? '+$delta' : '$delta',
                          hasChanged
                              ? (delta < 0 ? Colors.red[400]! : Colors.green[400]!)
                              : Colors.grey[400]!,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 16),

          if (b == null) ...[
            // New bin: one-tap setup
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'New Bin Setup',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: Color(0xFF2D3748)),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      "This bin hasn't been initialized yet. Use the one-tap setup to configure it automatically.",
                      style: TextStyle(color: Color(0xFF718096)),
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        icon: const Icon(Icons.play_circle_fill),
                        label: const Text("Set up bin (one tap)"),
                        onPressed: connected ? () => _oneTapSetup(ch) : null,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF007ACC),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ] else ...[
            // Existing bin: actions
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Actions',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: Color(0xFF2D3748)),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        ElevatedButton.icon(
                          icon: const Icon(Icons.explore),
                          label: const Text("Calibrate (Wizard)"),
                          onPressed: connected
                              ? () => showDialog(
                                    context: context,
                                    builder: (_) => CalibrationWizard(send: _send, channel: ch),
                                  )
                              : null,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF007ACC),
                            foregroundColor: Colors.white,
                          ),
                        ),
                        ElevatedButton.icon(
                          icon: const Icon(Icons.restart_alt),
                          label: const Text("RESET"),
                          onPressed: connected ? () => _send("RESET $ch") : null,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF4A5568),
                            foregroundColor: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatCard(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withOpacity(0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withOpacity(0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 12, color: Colors.grey[700], fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: color),
          ),
        ],
      ),
    );
  }

  // ---------- SETTINGS TAB ----------
  Widget _buildSettingsTab() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: ListView(
        children: [
          const Text(
            'Settings & Debug',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: Color(0xFF2D3748)),
          ),
          const SizedBox(height: 20),

          // Debug Scan Section
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Bluetooth Debug',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: Color(0xFF2D3748)),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Scan for all nearby BLE devices to troubleshoot connection issues.',
                    style: TextStyle(color: Color(0xFF718096)),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      icon: const Icon(Icons.search),
                      label: Text(_isScanning ? "Scanning..." : "Debug Scan"),
                      onPressed: _isScanning ? null : debugScan,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF007ACC),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                    ),
                  ),
                  if (_seen.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const Divider(),
                    const SizedBox(height: 8),
                    const Text(
                      'Scan Results:',
                      style: TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF2D3748)),
                    ),
                    const SizedBox(height: 8),
                    ..._seen.map((r) {
                      final ad = r.advertisementData;
                      final name = ad.advName.isNotEmpty ? ad.advName : r.device.remoteId.str;
                      final uuids = ad.serviceUuids.map((g) => g.toString()).join(", ");
                      return ListTile(
                        dense: true,
                        title: Text(name, style: const TextStyle(fontWeight: FontWeight.w500)),
                        subtitle: Text(uuids.isEmpty ? "(no service UUIDs)" : uuids),
                        trailing: Text("${r.rssi} dBm", style: const TextStyle(fontSize: 12)),
                        onTap: () async {
                          // Connect to this device
                          await FlutterBluePlus.stopScan();
                          device = r.device;
                          setState(() => connStatus = "🔗 Connecting to $name...");
                          try {
                            await device!.connect(timeout: const Duration(seconds: 10), autoConnect: false);
                          } catch (_) {}
                          try { await device!.requestMtu(185); } catch (_) {}
                          await Future.delayed(const Duration(milliseconds: 300));
                          final svcs = await device!.discoverServices();
                          rxChar = null; txChar = null;
                          for (final svc in svcs) {
                            if (svc.uuid == serviceUUID) {
                              for (final c in svc.characteristics) {
                                if (c.uuid == txCharUUID && c.properties.notify) txChar = c;
                                if (c.uuid == rxCharUUID && (c.properties.write || c.properties.writeWithoutResponse)) rxChar = c;
                              }
                            }
                          }
                          if (txChar != null && rxChar != null) {
                            await txChar!.setNotifyValue(true);
                            txSub?.cancel();
                            txSub = txChar!.onValueReceived.listen(_onHubMessage);
                            setState(() => connStatus = "✅ Connected to $name");
                          } else {
                            setState(() => connStatus = "⚠️ Connected, but service/characteristics not found.");
                          }
                        },
                      );
                    }),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(height: 16),

          // Hub Log Section
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Hub Messages Log',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: Color(0xFF2D3748)),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E1E1E),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    constraints: const BoxConstraints(minHeight: 200, maxHeight: 400),
                    child: SingleChildScrollView(
                      reverse: true,
                      child: Text(
                        hubLog.isEmpty ? "— no messages yet —" : hubLog,
                        style: const TextStyle(
                          fontFamily: "monospace",
                          fontSize: 12,
                          color: Color(0xFF00FF00),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.clear),
                      label: const Text('Clear Log'),
                      onPressed: () => setState(() => hubLog = ""),
                    ),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 16),

          // App Info
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'App Information',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: Color(0xFF2D3748)),
                  ),
                  const SizedBox(height: 12),
                  _buildInfoRow('Version', '3.0.0'),
                  _buildInfoRow('Build', buildMarker),
                  _buildInfoRow('Connection', connStatus.split('\n').first),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 100,
            child: Text(
              '$label:',
              style: const TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF718096)),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(color: Color(0xFF2D3748)),
            ),
          ),
        ],
      ),
    );
  }

  // ---------- UI ----------
  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 10, // Home + 8 channels + Settings
      initialIndex: selectedTab.clamp(0, 9),
      child: Scaffold(
        appBar: AppBar(
          title: const Text("BINsight"),
          bottom: TabBar(
            isScrollable: true,
            indicatorColor: Colors.white,
            tabs: [
              const Tab(icon: Icon(Icons.home), text: "Home"),
              ...List.generate(8, (i) {
                final label = localNames[i] ?? bins[i]?.name ?? "Ch $i";
                return Tab(text: label.length > 10 ? "Ch $i" : label);
              }),
              const Tab(icon: Icon(Icons.settings), text: "Settings"),
            ],
            onTap: (i) => setState(() => selectedTab = i),
          ),
        ),
        body: Column(
          children: [
            // Connection status bar
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border(bottom: BorderSide(color: Colors.grey[300]!)),
              ),
              child: Text(
                connStatus,
                style: const TextStyle(fontSize: 14, color: Color(0xFF2D3748)),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),

            // Tab content
            Expanded(
              child: TabBarView(
                children: [
                  _buildHomeTab(),
                  ...List.generate(8, (i) => _buildBinTab(i)),
                  _buildSettingsTab(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------- Calibration Wizard ----------------
class CalibrationWizard extends StatefulWidget {
  final Future<void> Function(String cmd) send;
  final int channel;
  const CalibrationWizard({super.key, required this.send, required this.channel});
  @override
  State<CalibrationWizard> createState() => _CalibrationWizardState();
}

class _CalibrationWizardState extends State<CalibrationWizard> {
  int step = 0;
  String info = "";

  Future<void> _start() async {
    await widget.send("RECAL ${widget.channel}");
    setState(() { info = "Sent RECAL. Bin will reboot into setup."; step = 1; });
  }

  Future<void> _next() async {
    if (step == 1) {
      await widget.send("VBTN ${widget.channel}");
      setState(() { info = "Clear bin acknowledged. Now add one reference item."; step = 2; });
    } else if (step == 2) {
      await widget.send("VBTN ${widget.channel}");
      setState(() { info = "Reference captured. Calibration complete."; step = 3; });
    } else if (step == 3) {
      if (context.mounted) Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    String title, body, btnText; bool showBack = false;
    if (step == 0) {
      title = "Start Calibration (ch ${widget.channel})";
      body = "This will reset the bin and enter setup mode.\nYou'll confirm two prompts from the app.";
      btnText = "Start";
    } else if (step == 1) {
      title = "Step 1 — Clear Bin";
      body = "Remove all items from the bin.\nTap Next when empty.";
      btnText = "Next";
    } else if (step == 2) {
      title = "Step 2 — Add 1 Item";
      body = "Place exactly one reference item in the bin.\nTap Next when placed.";
      btnText = "Next";
      showBack = true;
    } else {
      title = "Done";
      body = "Calibration complete.\nYou can start using the bin.";
      btnText = "Close";
    }

    return AlertDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(body),
          if (info.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(info, style: const TextStyle(fontSize: 12, color: Colors.grey)),
          ],
        ],
      ),
      actions: [
        if (showBack && step == 2)
          TextButton(
            onPressed: () => setState(() => step = 1),
            child: const Text("Back"),
          ),
        TextButton(
          onPressed: () async {
            if (step == 0) {
              await _start();
            } else {
              await _next();
            }
          },
          child: Text(btnText),
        ),
      ],
    );
  }
}
