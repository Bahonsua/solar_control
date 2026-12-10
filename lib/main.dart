import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bluetooth_serial/flutter_bluetooth_serial.dart';
import 'package:permission_handler/permission_handler.dart';
import 'dart:async';
import 'dart:convert';

void main() {
  runApp(const BatteryMonitorApp());
}

class BatteryMonitorApp extends StatelessWidget {
  const BatteryMonitorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Smart Battery Monitor',
      theme: ThemeData(primarySwatch: Colors.blue, useMaterial3: true),
      home: const BatteryMonitorScreen(),
      debugShowCheckedModeBanner: false,
    );
  }
}

class BatteryMonitorScreen extends StatefulWidget {
  const BatteryMonitorScreen({super.key});

  @override
  State<BatteryMonitorScreen> createState() => _BatteryMonitorScreenState();
}

class _BatteryMonitorScreenState extends State<BatteryMonitorScreen>
    with TickerProviderStateMixin {
  static const MethodChannel _harvestStorageChannel = MethodChannel(
    'solar_control/harvest_storage',
  );

  BluetoothConnection? _connection;
  bool _isConnected = false;
  bool _isScanning = false;
  bool _isManualMode = false;

  // NEW: Alert thresholds
  static const double CRITICAL_VOLTAGE = 7.0; // Alert when below 7V
  bool _hasCriticalAlert = false;
  List<int> _criticalBatteries = [];
  Timer? _alertTimer;

  // 5 batteries data
  static const int _numBatteries = 5;
  static const int _numRelays = 10; // 2 relays per battery

  List<double> _batteryVoltages = List.filled(_numBatteries, 0.0);
  List<String> _batteryModes = List.filled(_numBatteries, "Disconnected🔌");
  List<bool> _batteryConnected = List.filled(_numBatteries, false);

  // Weekly harvest data
  List<double> _weeklyHarvestWh = List.filled(7, 0.0);
  final Map<String, double> _harvestRecords = {};
  bool _harvestFolderLinked = false;

  // Animation controllers for charging indicators
  late List<AnimationController> _chargingAnimations;

  // Manual mode relay states (10 relays)
  List<bool> _relayStates = List.generate(_numRelays, (index) => false);

  String _currentFilter = "ALL";
  String _status = "Disconnected";
  final List<String> _log = [];

  StreamSubscription<BluetoothDiscoveryResult>? _discoveryStreamSubscription;
  Timer? _pollingTimer;

  @override
  void initState() {
    super.initState();
    _initializeAnimations();
    _initializeBluetooth();
    _startAlertChecker();
    unawaited(_loadHarvestRecords());
  }

  void _initializeAnimations() {
    _chargingAnimations = List.generate(_numBatteries, (index) {
      return AnimationController(
        duration: const Duration(milliseconds: 3000),
        vsync: this,
      )..repeat();
    });
  }

  @override
  void dispose() {
    for (var animation in _chargingAnimations) {
      animation.dispose();
    }
    _cleanupResources();
    _alertTimer?.cancel();
    super.dispose();
  }

  // Voltage to Percentage conversion function
  double _voltageToPercentage(double voltage) {
    if (voltage <= 0) return 0.0;
    double percentage = (voltage / 13.0) * 100.0;
    return percentage.clamp(0.0, 100.0);
  }

  // Calculate time to full charge (in hours)
  String _calculateTimeToFullCharge(int batteryIndex) {
    double voltage = _batteryVoltages[batteryIndex];
    int percentage = _voltageToPercentage(voltage).round();

    if (percentage >= 100) {
      return "FULLY CHARGED";
    }

    if (percentage <= 0 || voltage <= 0) {
      return "CALCULATING...";
    }

    int remainingPercent = 100 - percentage;
    double hoursToFull = (remainingPercent * 2.0) / 100.0;

    if (hoursToFull < 0.1) {
      return "ALMOST FULL";
    }

    int hours = hoursToFull.floor();
    int minutes = ((hoursToFull - hours) * 60).round();

    if (hours > 0) {
      return "$hours hr ${minutes} min";
    } else {
      return "$minutes minutes";
    }
  }

  void _startAlertChecker() {
    _alertTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_isConnected && mounted) {
        _checkCriticalVoltage();
      }
    });
  }

  void _checkCriticalVoltage() {
    List<int> criticalBatteries = [];

    for (int i = 0; i < _numBatteries; i++) {
      if (_batteryConnected[i] &&
          _batteryVoltages[i] > 0 &&
          _batteryVoltages[i] < CRITICAL_VOLTAGE) {
        criticalBatteries.add(i + 1);
      }
    }

    setState(() {
      _criticalBatteries = criticalBatteries;
      _hasCriticalAlert = criticalBatteries.isNotEmpty;
    });

    if (criticalBatteries.isNotEmpty) {
      _addLog(
        "⚠️ CRITICAL: Batteries ${criticalBatteries.join(', ')} below ${CRITICAL_VOLTAGE}V!",
      );
    }
  }

  void _showCriticalAlertDialog() {
    if (_criticalBatteries.isEmpty) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return AlertDialog(
          title: Row(
            children: [
              Icon(Icons.warning_amber_rounded, color: Colors.red, size: 30),
              const SizedBox(width: 10),
              const Text(
                '⚠️ CRITICAL VOLTAGE ALERT!',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 10),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('The following batteries are below 7V:'),
              const SizedBox(height: 10),
              ..._criticalBatteries
                  .map(
                    (batteryNum) => Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          Icon(
                            Icons.battery_alert,
                            color: Colors.red,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            'Battery $batteryNum: ${_voltageToPercentage(_batteryVoltages[batteryNum - 1]).round()}%',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                  .toList(),
              const SizedBox(height: 10),
              const Text(
                'Please check connections/Charge immediately!',
                style: TextStyle(
                  color: Colors.red,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('DISMISS'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.of(context).pop();
                _sendCommand("STATUS");
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              child: const Text('CHECK NOW'),
            ),
          ],
        );
      },
    );
  }

  DateTime _weekStart(DateTime date) {
    final day = DateTime(date.year, date.month, date.day);
    return day.subtract(Duration(days: day.weekday - 1));
  }

  String _harvestDateKey(DateTime date) {
    final day = DateTime(date.year, date.month, date.day);
    return '${day.year.toString().padLeft(4, '0')}-'
        '${day.month.toString().padLeft(2, '0')}-'
        '${day.day.toString().padLeft(2, '0')}';
  }

  DateTime? _parseHarvestDate(String value) {
    final dateText = value.trim();
    final monthDayYear = RegExp(
      r'^(\d{1,2})/(\d{1,2})/(\d{4})$',
    ).firstMatch(dateText);
    if (monthDayYear != null) {
      final month = int.parse(monthDayYear.group(1)!);
      final day = int.parse(monthDayYear.group(2)!);
      final year = int.parse(monthDayYear.group(3)!);
      if (month < 1 || month > 12 || day < 1 || day > 31) return null;

      final date = DateTime(year, month, day);
      if (date.month != month || date.day != day) return null;
      return date;
    }

    return DateTime.tryParse(dateText);
  }

  Map<String, double> _parseHarvestCsv(String contents) {
    final records = <String, double>{};
    final lines = contents.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'));

    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (line.isEmpty ||
          (index == 0 &&
              line.replaceAll(RegExp(r'\s+'), '').toLowerCase() ==
                  'date,harvest_wh')) {
        continue;
      }

      final columns = line.split(',');
      if (columns.length != 2) {
        throw FormatException('Invalid CSV row ${index + 1}.');
      }

      final date = _parseHarvestDate(columns[0]);
      final harvest = double.tryParse(columns[1].trim());
      if (date == null || harvest == null || !harvest.isFinite || harvest < 0) {
        throw FormatException('Invalid CSV values on row ${index + 1}.');
      }

      records[_harvestDateKey(date)] = harvest;
    }

    return records;
  }

  String _serializeHarvestCsv() {
    final dates = _harvestRecords.keys.toList()..sort();
    return [
      'date,harvest_wh',
      for (final date in dates) '$date,${_harvestRecords[date]}',
    ].join('\n');
  }

  void _showHarvestStorageError(String message) {
    _addLog('Harvest storage error: $message');
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Harvest storage error: $message')));
  }

  Future<void> _loadHarvestRecords({bool createIfMissing = false}) async {
    try {
      final linked =
          await _harvestStorageChannel.invokeMethod<bool>('hasHarvestFolder') ??
          false;
      if (!linked) {
        if (mounted) setState(() => _harvestFolderLinked = false);
        return;
      }

      final contents = await _harvestStorageChannel.invokeMethod<String?>(
        'readHarvestFile',
      );
      final records = contents == null
          ? <String, double>{}
          : _parseHarvestCsv(contents);

      if (contents == null && createIfMissing) {
        final monday = _weekStart(DateTime.now());
        for (var index = 0; index < 7; index++) {
          records[_harvestDateKey(monday.add(Duration(days: index)))] =
              _weeklyHarvestWh[index];
        }
      }

      final monday = _weekStart(DateTime.now());
      final weeklyValues = List.generate(
        7,
        (index) =>
            records[_harvestDateKey(monday.add(Duration(days: index)))] ?? 0.0,
      );
      if (!mounted) return;

      setState(() {
        _harvestFolderLinked = true;
        _harvestRecords
          ..clear()
          ..addAll(records);
        _weeklyHarvestWh = weeklyValues;
      });

      if (contents == null && createIfMissing) {
        await _saveHarvestRecords();
      }
    } on PlatformException catch (error) {
      _showHarvestStorageError(error.message ?? error.code);
    } on FormatException catch (error) {
      _showHarvestStorageError(error.message);
    }
  }

  Future<bool> _selectHarvestFolder() async {
    try {
      final selected =
          await _harvestStorageChannel.invokeMethod<bool>(
            'selectHarvestFolder',
          ) ??
          false;
      if (selected && mounted) {
        setState(() => _harvestFolderLinked = true);
      }
      return selected;
    } on PlatformException catch (error) {
      _showHarvestStorageError(error.message ?? error.code);
      return false;
    }
  }

  Future<void> _saveHarvestRecords() async {
    if (!_harvestFolderLinked) return;

    try {
      await _harvestStorageChannel.invokeMethod<void>(
        'writeHarvestFile',
        _serializeHarvestCsv(),
      );
    } on PlatformException catch (error) {
      _showHarvestStorageError(error.message ?? error.code);
    }
  }

  Future<void> _chooseHarvestFolderAndRefresh(
    BuildContext dialogContext,
  ) async {
    Navigator.of(dialogContext).pop();
    final selected = await _selectHarvestFolder();
    if (selected) {
      await _loadHarvestRecords(createIfMissing: true);
    }
    if (mounted) await showHarvestDialog();
  }

  Future<void> showHarvestDialog() async {
    await _loadHarvestRecords();
    if (!mounted) return;

    final now = DateTime.now();
    final startOfWeek = now.subtract(Duration(days: now.weekday - 1));

    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (BuildContext dialogContext) {
        return Dialog(
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          child: Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxWidth: 520),
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.orange.shade50,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.solar_power,
                        color: Colors.orange,
                        size: 28,
                      ),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Weekly Solar Harvest',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 18,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () =>
                          _chooseHarvestFolderAndRefresh(dialogContext),
                      icon: const Icon(Icons.folder_open),
                      tooltip: _harvestFolderLinked
                          ? 'Change Harvest folder'
                          : 'Choose Harvest folder',
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'Week of ${startOfWeek.month}/${startOfWeek.day} - '
                  '${now.month}/${now.day}',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                ),
                const SizedBox(height: 16),
                Container(
                  height: 220,
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF7F9FC),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.blue.shade100),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.bolt, color: Colors.orange, size: 16),
                          SizedBox(width: 4),
                          Text(
                            'Harvest (Wh)',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: CustomPaint(
                          painter: _HarvestLineChartPainter(
                            values: List<double>.of(_weeklyHarvestWh),
                            startOfWeek: startOfWeek,
                          ),
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.info_outline, color: Colors.orange, size: 18),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'This graph displays the selected 7-day harvest period only.',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.orange,
                      foregroundColor: Colors.white,
                    ),
                    child: const Text('CLOSE'),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _cleanupResources() {
    _pollingTimer?.cancel();
    _discoveryStreamSubscription?.cancel();
    _disconnect();
  }

  Future<void> _initializeBluetooth() async {
    await _requestPermissions();
    _addLog("Bluetooth initialized");
  }

  Future<void> _requestPermissions() async {
    try {
      await [
        Permission.bluetooth,
        Permission.bluetoothConnect,
        Permission.bluetoothScan,
        Permission.locationWhenInUse,
      ].request();
      _addLog("Permissions granted");
    } catch (e) {
      _addLog("Permission error: $e");
    }
  }

  void _addLog(String message) {
    if (!mounted) return;
    setState(() {
      final time = DateTime.now()
          .toLocal()
          .toString()
          .split(' ')[1]
          .split('.')[0];
      _log.insert(0, "[$time] $message");
      if (_log.length > 20) _log.removeLast();
    });
  }

  Future<void> _startScanning() async {
    if (_isScanning) return;

    setState(() {
      _isScanning = true;
      _status = "Scanning...";
    });

    try {
      _discoveryStreamSubscription = FlutterBluetoothSerial.instance
          .startDiscovery()
          .listen((BluetoothDiscoveryResult result) {
            final deviceName = result.device.name ?? "";
            _addLog("Found: $deviceName");

            if (deviceName.contains("SMART_BATTERY_SYSTEM")) {
              _connectToDevice(result.device);
            }
          });

      Future.delayed(const Duration(seconds: 10), _stopScanning);
    } catch (e) {
      _addLog("Scan error: $e");
      setState(() {
        _isScanning = false;
        _status = "Scan Failed";
      });
    }
  }

  Future<void> _connectToDevice(BluetoothDevice device) async {
    await _stopScanning();

    setState(() {
      _status = "Connecting...";
    });

    try {
      _connection = await BluetoothConnection.toAddress(device.address);

      if (_connection != null && _connection!.isConnected) {
        setState(() {
          _isConnected = true;
          _isScanning = false;
          _status = "Connected";
        });

        _addLog("✅ Connected to ${device.name}");
        _setupDataListener();
      }
    } catch (e) {
      _addLog("❌ Connection failed: $e");
      setState(() {
        _isScanning = false;
        _status = "Connection Failed";
      });
    }
  }

  void _setupDataListener() {
    if (_connection == null) return;

    _addLog("🔄 Listening for data...");
    _startPolling();

    _connection!.input!.listen(
      (Uint8List data) {
        String receivedData = String.fromCharCodes(data).trim();
        if (receivedData.isNotEmpty) {
          _addLog("📥 Raw: '$receivedData'");
          _processReceivedData(receivedData);
        }
      },
      onDone: () {
        _addLog("Connection closed");
        _disconnect();
      },
      onError: (error) {
        _addLog("❌ Listen error: $error");
        _disconnect();
      },
    );
  }

  void _startPolling() {
    _pollingTimer?.cancel();

    _pollingTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (!_isConnected || _connection == null) {
        timer.cancel();
        return;
      }

      if (!_isManualMode) {
        _sendCommand("STATUS");
      }
    });
  }

  Future<void> _sendCommand(String command) async {
    if (_connection == null || !_connection!.isConnected) {
      _addLog("Not connected");
      return;
    }

    try {
      _connection!.output.add(utf8.encode("$command\n"));
      await _connection!.output.allSent;
      _addLog("📤 Sent: $command");
    } catch (e) {
      _addLog("Send error: $e");
    }
  }

  Future<void> _sendModeCommand(String mode) async {
    if (_connection == null || !_connection!.isConnected) return;
    try {
      _connection!.output.add(utf8.encode("MODE:$mode\n"));
      await _connection!.output.allSent;
      _addLog("📤 Sent: MODE:$mode");
    } catch (e) {
      _addLog("Send mode error: $e");
    }
  }

  Future<void> _sendRelayCommand(int relayNumber, bool state) async {
    if (_connection == null || !_connection!.isConnected) return;

    String command = "RELAY$relayNumber:${state ? 'ON' : 'OFF'}";
    try {
      _connection!.output.add(utf8.encode("$command\n"));
      await _connection!.output.allSent;
      _addLog("📤 Sent: $command");
    } catch (e) {
      _addLog("Send relay error: $e");
    }
  }

  void _processReceivedData(String data) {
    try {
      for (int i = 1; i <= _numBatteries; i++) {
        String pattern = "BATT$i:";
        if (data.contains(pattern)) {
          int startIdx = data.indexOf(pattern) + pattern.length;
          int endIdx = data.indexOf("V", startIdx);

          if (endIdx != -1) {
            String voltStr = data.substring(startIdx, endIdx).trim();
            double voltage = double.tryParse(voltStr) ?? 0.0;

            setState(() {
              _batteryVoltages[i - 1] = voltage;
              _batteryConnected[i - 1] = (voltage > 0 && voltage < 20);
            });
            _addLog("BATT$i: $voltStr V");
          }
        }
      }

      if (data.contains("MODES:")) {
        int modesIdx = data.indexOf("MODES:") + 6;
        String modesStr = data.substring(modesIdx);

        List<String> modes = modesStr.split(",");
        for (int i = 0; i < modes.length && i < _numBatteries; i++) {
          setState(() {
            _batteryModes[i] = modes[i];
            if (modes[i] == "CHARGING") {
              if (!_chargingAnimations[i].isAnimating) {
                _chargingAnimations[i].repeat();
              }
            } else {
              if (_chargingAnimations[i].isAnimating) {
                _chargingAnimations[i].stop();
                _chargingAnimations[i].value = 0;
              }
            }
          });
        }
        _addLog("Modes: ${modes.join(', ')}");
      }

      if (data.contains("HARVEST:")) {
        int harvestIdx = data.indexOf("HARVEST:") + 8;
        String harvestStr = data.substring(harvestIdx).trim();
        if (harvestStr.contains("\n")) {
          harvestStr = harvestStr.split("\n").first;
        }

        List<String> values = harvestStr.split(",");
        List<double> weeklyValues = List.generate(7, (index) {
          if (index >= values.length) return 0.0;
          return (double.tryParse(values[index].trim()) ?? 0.0).clamp(
            0.0,
            double.infinity,
          );
        });

        final monday = _weekStart(DateTime.now());
        for (var index = 0; index < weeklyValues.length; index++) {
          _harvestRecords[_harvestDateKey(monday.add(Duration(days: index)))] =
              weeklyValues[index];
        }

        setState(() {
          _weeklyHarvestWh = weeklyValues;
        });
        unawaited(_saveHarvestRecords());
        _addLog("Weekly harvest updated");
      }

      _checkCriticalVoltage();
    } catch (e) {
      _addLog("Parse error: $e");
    }
  }

  Future<void> _disconnect() async {
    _pollingTimer?.cancel();

    if (_connection != null) {
      try {
        await _connection!.close();
      } catch (e) {
        _addLog("Disconnect error: $e");
      }
    }

    if (mounted) {
      setState(() {
        _isConnected = false;
        _connection = null;
        _status = "Disconnected";
        _batteryVoltages = List.filled(_numBatteries, 0.0);
        _batteryModes = List.filled(_numBatteries, "Disconnected🔌");
        _batteryConnected = List.filled(_numBatteries, false);
        _currentFilter = "ALL";
        _isManualMode = false;
        _relayStates = List.generate(_numRelays, (index) => false);
        _hasCriticalAlert = false;
        _criticalBatteries.clear();
      });
    }
    _addLog("Disconnected");
  }

  Future<void> _stopScanning() async {
    _discoveryStreamSubscription?.cancel();
    setState(() => _isScanning = false);
  }

  void _toggleManualMode(bool value) {
    setState(() {
      _isManualMode = value;
    });

    if (value) {
      _sendModeCommand("MANUAL");
      _addLog("Manual mode enabled");
    } else {
      _sendModeCommand("AUTO");
      _addLog("Auto mode enabled");
    }
  }

  int _getChargingRelayIndex(int batteryIndex) {
    return batteryIndex;
  }

  int _getDischargingRelayIndex(int batteryIndex) {
    return batteryIndex + 5;
  }

  int _getDisplayRelayNumber(int relayIndex) {
    return relayIndex + 1;
  }

  void _toggleChargingRelay(int batteryIndex) {
    int relayIndex = _getChargingRelayIndex(batteryIndex);
    int displayNumber = _getDisplayRelayNumber(relayIndex);

    setState(() {
      _relayStates[relayIndex] = !_relayStates[relayIndex];
    });
    _sendRelayCommand(displayNumber, _relayStates[relayIndex]);
    _addLog(
      "Battery ${batteryIndex + 1} Charging: ${_relayStates[relayIndex] ? 'ON' : 'OFF'}",
    );
  }

  void _toggleDischargingRelay(int batteryIndex) {
    int relayIndex = _getDischargingRelayIndex(batteryIndex);
    int displayNumber = _getDisplayRelayNumber(relayIndex);

    setState(() {
      _relayStates[relayIndex] = !_relayStates[relayIndex];
    });
    _sendRelayCommand(displayNumber, _relayStates[relayIndex]);
    _addLog(
      "Battery ${batteryIndex + 1} Discharging: ${_relayStates[relayIndex] ? 'ON' : 'OFF'}",
    );
  }

  void _allRelaysOn() {
    setState(() {
      for (int i = 0; i < _relayStates.length; i++) {
        _relayStates[i] = true;
      }
    });

    for (int i = 1; i <= 10; i++) {
      _sendRelayCommand(i, true);
    }
    _addLog("All relays turned ON");
  }

  void _allRelaysOff() {
    setState(() {
      for (int i = 0; i < _relayStates.length; i++) {
        _relayStates[i] = false;
      }
    });

    for (int i = 1; i <= 10; i++) {
      _sendRelayCommand(i, false);
    }
    _addLog("All relays turned OFF");
  }

  List<int> _getFilteredBatteries() {
    if (_currentFilter == "ALL") {
      return List.generate(_numBatteries, (index) => index);
    }

    List<int> filteredIndices = [];
    for (int i = 0; i < _numBatteries; i++) {
      if (_batteryModes[i] == _currentFilter) {
        filteredIndices.add(i);
      }
    }
    return filteredIndices;
  }

  @override
  Widget build(BuildContext context) {
    final filteredBatteries = _getFilteredBatteries();

    return Scaffold(
      appBar: AppBar(
        title: null,
        backgroundColor: Colors.blue,
        foregroundColor: Colors.white,
        leading: Builder(
          builder: (BuildContext context) {
            return IconButton(
              icon: const Icon(Icons.menu),
              onPressed: () {
                Scaffold.of(context).openDrawer();
              },
              tooltip: 'Menu',
            );
          },
        ),
        actions: [
          if (_isConnected && !_isManualMode)
            Stack(
              clipBehavior: Clip.none,
              children: [
                IconButton(
                  icon: Icon(
                    _hasCriticalAlert
                        ? Icons.notifications_active
                        : Icons.notifications_none,
                    color: _hasCriticalAlert ? Colors.red : Colors.white,
                    size: 24,
                  ),
                  onPressed: _hasCriticalAlert
                      ? _showCriticalAlertDialog
                      : () => _sendCommand("STATUS"),
                ),
                if (_hasCriticalAlert && _criticalBatteries.isNotEmpty)
                  Positioned(
                    right: 0,
                    top: 0,
                    child: Container(
                      padding: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        color: Colors.red,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      constraints: const BoxConstraints(
                        minWidth: 18,
                        minHeight: 18,
                      ),
                      child: Text(
                        '${_criticalBatteries.length}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
              ],
            ),

          TextButton(
            onPressed: showHarvestDialog,
            child: _buildHarvestButton("HARVEST", Icons.solar_power),
          ),

          Row(
            children: [
              Text(
                _isManualMode ? "MANUAL" : "AUTO",
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  color: _isManualMode ? Colors.black : Colors.white,
                ),
              ),
              Switch(
                value: _isManualMode,
                onChanged: (value) {
                  if (!_isConnected) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('🤔 Please connect to Bluetooth first!'),
                        backgroundColor: Colors.red,
                        duration: Duration(seconds: 2),
                      ),
                    );
                    _addLog(
                      "🔌 Cannot switch mode: Not connected to Bluetooth",
                    );
                  } else {
                    _toggleManualMode(value);
                  }
                },
              ),
            ],
          ),
        ],
      ),
      drawer: Drawer(
        child: Container(
          color: Colors.white,
          child: ListView(
            padding: EdgeInsets.zero,
            children: [
              DrawerHeader(
                decoration: BoxDecoration(color: Colors.blue),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 85,
                      height: 85,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 3),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.2),
                            spreadRadius: 2,
                            blurRadius: 5,
                          ),
                        ],
                      ),
                      child: ClipOval(
                        child: Image.asset(
                          'assets/images/school_logo.png',
                          fit: BoxFit.cover,
                          errorBuilder: (context, error, stackTrace) {
                            return Container(
                              color: Colors.white,
                              child: const Icon(
                                Icons.school,
                                size: 50,
                                color: Colors.blue,
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Smart Solar Battery Switching And Monitoring',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const Text(
                      'System for Efficient Energy Utilization',
                      style: TextStyle(color: Colors.white, fontSize: 10),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(12.0),
                child: Column(
                  children: [
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 50,
                            height: 50,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.blue, width: 2),
                            ),
                            child: ClipOval(
                              child: Image.asset(
                                'assets/images/developer.jpg',
                                fit: BoxFit.cover,
                                errorBuilder: (context, error, stackTrace) {
                                  return Container(
                                    color: Colors.blue.shade100,
                                    child: const Icon(
                                      Icons.person,
                                      size: 30,
                                      color: Colors.blue,
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Job S. Bahonsua',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const Text(
                                  'BS - Computer Science',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.black,
                                  ),
                                ),
                                const Text(
                                  'Developer Kuno, Aray ko!!',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.blue,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 50,
                            height: 50,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.blue, width: 2),
                            ),
                            child: ClipOval(
                              child: Image.asset(
                                'assets/images/developer2.jpg',
                                fit: BoxFit.cover,
                                errorBuilder: (context, error, stackTrace) {
                                  return Container(
                                    color: Colors.blue.shade100,
                                    child: const Icon(
                                      Icons.person,
                                      size: 30,
                                      color: Colors.blue,
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Jason L. Napigkit',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const Text(
                                  'BS - Computer Science',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.black,
                                  ),
                                ),
                                const Text(
                                  'Document Specialist Malala,',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.blue,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 50,
                            height: 50,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.blue, width: 2),
                            ),
                            child: ClipOval(
                              child: Image.asset(
                                'assets/images/developer3.jpg',
                                fit: BoxFit.cover,
                                errorBuilder: (context, error, stackTrace) {
                                  return Container(
                                    color: Colors.blue.shade100,
                                    child: const Icon(
                                      Icons.person,
                                      size: 30,
                                      color: Colors.blue,
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Roniel P. Belotindos',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const Text(
                                  'BS - Computer Science',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.black,
                                  ),
                                ),
                                const Text(
                                  'Battery Charging Panday Specialist',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.blue,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'JOSEPH AURELIUS P. JACINTO, MSIT',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const Text(
                                  'ADVISER',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.black,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Card(
                      elevation: 2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: ListTile(
                        leading: const Icon(
                          Icons.info_outline,
                          color: Colors.blue,
                        ),
                        title: const Text('About'),
                        subtitle: const Text('App version 1.0.0'),
                        onTap: () {
                          Navigator.pop(context);
                          _addLog("Opened about section");
                          showDialog(
                            context: context,
                            builder: (BuildContext context) {
                              return AlertDialog(
                                title: const Text(
                                  'About Smart Battery Monitor',
                                ),
                                content: const Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      'A comprehensive battery monitoring solution',
                                    ),
                                    SizedBox(height: 10),
                                    Text('Features:'),
                                    SizedBox(height: 5),
                                    Text('• Real-time battery monitoring'),
                                    Text('• Bluetooth connectivity'),
                                    Text('• Manual/Auto modes'),
                                    Text('• Relay control'),
                                    Text('• Critical alerts'),
                                  ],
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(context),
                                    child: const Text('OK'),
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 10),
                    Card(
                      elevation: 2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: ListTile(
                        leading: const Icon(Icons.settings, color: Colors.blue),
                        title: const Text('Settings'),
                        subtitle: const Text('App preferences'),
                        onTap: () {
                          Navigator.pop(context);
                          _addLog("Settings clicked");
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Settings coming soon!'),
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 20),
                    Container(
                      padding: const EdgeInsets.all(8),
                      child: const Column(
                        children: [
                          Text(
                            '© 2025-2026 Thesis 2',
                            style: TextStyle(fontSize: 10, color: Colors.black),
                          ),
                          Text(
                            'Instructor: ARMANDO T. SAGUIN JR., MSIT',
                            style: TextStyle(fontSize: 10, color: Colors.black),
                          ),
                          Text(
                            'All Rights Reserved',
                            style: TextStyle(fontSize: 10, color: Colors.black),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      body: Container(
        decoration: BoxDecoration(
          image: DecorationImage(
            image: AssetImage('assets/images/logo1.jpg'),
            fit: BoxFit.cover,
            colorFilter: ColorFilter.mode(
              Colors.black.withOpacity(0.3),
              BlendMode.darken,
            ),
          ),
        ),
        child: SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(10.0),
              child: Column(
                children: [
                  _buildStatusCard(),
                  const SizedBox(height: 10),
                  if (_isManualMode && _isConnected)
                    _buildManualDashboard()
                  else
                    _buildAutoDashboard(filteredBatteries),
                  const SizedBox(height: 10),
                  if (_isConnected && !_isManualMode) _buildControlButtons(),
                  SizedBox(height: 160, child: _buildActivityLog()),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAutoDashboard(List<int> filteredBatteries) {
    return Column(
      children: [
        Card(
          elevation: 4,
          color: const Color.fromARGB(255, 145, 201, 246),
          child: Padding(
            padding: const EdgeInsets.all(8.0),
            child: Column(
              children: [
                Wrap(
                  spacing: 5,
                  children: [
                    _buildFilterButton("ALL", Icons.list, "ALL"),
                    _buildFilterButton(
                      "CHARGING",
                      Icons.electric_bolt,
                      "CHARGING",
                    ),
                    _buildFilterButton(
                      "DISCHARGING",
                      Icons.power,
                      "DISCHARGING",
                    ),
                    _buildFilterButton("STANDBY", Icons.pause, "STANDBY"),
                  ],
                ),
                Center(
                  child: TextButton(
                    onPressed: () {
                      setState(() => _currentFilter = "ALL");
                      _addLog("Showing all batteries");
                    },
                    child: Text(
                      "SHOW ALL (5 Batteries)",
                      style: TextStyle(
                        color: _currentFilter == "ALL"
                            ? Colors.purple
                            : Colors.blue,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),

        Column(
          children: [
            Text(
              "Showing ${filteredBatteries.length} of $_numBatteries batteries",
              style: const TextStyle(fontSize: 16, color: Colors.white),
            ),
            const SizedBox(height: 20),
            if (filteredBatteries.isEmpty)
              const Padding(
                padding: EdgeInsets.all(12.0),
                child: Center(child: Text("No batteries match filter")),
              )
            else
              ...filteredBatteries
                  .map((index) => _buildVoltageCard(index))
                  .toList(),
          ],
        ),
      ],
    );
  }

  Widget _buildManualDashboard() {
    return Column(
      children: [
        const Center(
          child: Text(
            "MANUAL CONTROL DASHBOARD",
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
        ),
        const SizedBox(height: 20),
        Column(
          children: [
            const SizedBox(height: 12),
            for (int i = 0; i < _numBatteries; i++) ...[
              _buildBatteryStatusRow(i),
              if (i < _numBatteries - 1) const SizedBox(height: 12),
            ],
          ],
        ),
        const SizedBox(height: 20),
        Card(
          color: const Color.fromARGB(255, 145, 201, 246),
          child: Padding(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              children: [
                const Text(
                  "RELAY CONTROL",
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 16),
                for (int i = 0; i < _numBatteries; i++) ...[
                  _buildBatteryRelayControl(i),
                  if (i < _numBatteries - 1) const Divider(height: 30),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBatteryRelayControl(int batteryIndex) {
    int chargingRelayIndex = _getChargingRelayIndex(batteryIndex);
    int dischargingRelayIndex = _getDischargingRelayIndex(batteryIndex);
    int chargingDisplayNumber = chargingRelayIndex + 1;
    int dischargingDisplayNumber = dischargingRelayIndex + 1;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          "BATTERY ${batteryIndex + 1}",
          style: const TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 18,
            color: Color.fromARGB(255, 239, 50, 242),
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    width: 60,
                    child: Text(
                      "RELAY $chargingDisplayNumber",
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text("Charging", style: TextStyle(color: Colors.green)),
                ],
              ),
              Row(
                children: [
                  Text(
                    _relayStates[chargingRelayIndex] ? "ON" : "OFF",
                    style: TextStyle(
                      color: _relayStates[chargingRelayIndex]
                          ? Colors.green
                          : Colors.grey,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: _relayStates[chargingRelayIndex],
                    onChanged: (value) => _toggleChargingRelay(batteryIndex),
                    activeColor: Colors.green,
                  ),
                ],
              ),
            ],
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    width: 60,
                    child: Text(
                      "RELAY $dischargingDisplayNumber",
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    "Discharging",
                    style: TextStyle(color: Colors.orange),
                  ),
                ],
              ),
              Row(
                children: [
                  Text(
                    _relayStates[dischargingRelayIndex] ? "ON" : "OFF",
                    style: TextStyle(
                      color: _relayStates[dischargingRelayIndex]
                          ? Colors.orange
                          : Colors.grey,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: _relayStates[dischargingRelayIndex],
                    onChanged: (value) => _toggleDischargingRelay(batteryIndex),
                    activeColor: Colors.orange,
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildBatteryStatusRow(int batteryIndex) {
    double voltage = _batteryVoltages[batteryIndex];
    int percentage = _voltageToPercentage(voltage).round();
    bool hasBatteryReading =
        _batteryConnected[batteryIndex] && voltage > 0;
    bool showMode =
        hasBatteryReading || _batteryModes[batteryIndex] != "STANDBY";
    bool isCritical =
        _batteryConnected[batteryIndex] &&
        voltage > 0 &&
        voltage < CRITICAL_VOLTAGE;
    bool isCharging = _batteryModes[batteryIndex] == "CHARGING";

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isCritical ? Colors.red : Colors.grey.shade300,
          width: isCritical ? 2 : 1,
        ),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        "BATTERY ${batteryIndex + 1}",
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      if (isCritical)
                        Padding(
                          padding: const EdgeInsets.only(left: 8),
                          child: Icon(
                            Icons.warning,
                            color: Colors.red,
                            size: 16,
                          ),
                        ),
                      if (isCharging &&
                          _chargingAnimations[batteryIndex].isAnimating)
                        _buildChargingBadge(batteryIndex, isCritical),
                    ],
                  ),
                  if (showMode)
                    Text(
                      _batteryModes[batteryIndex],
                      style: TextStyle(
                        color: _getModeColor(_batteryModes[batteryIndex]),
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                ],
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    hasBatteryReading
                        ? '$percentage%'
                        : '---%',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                      color: isCritical ? Colors.red : Colors.black,
                    ),
                  ),
                  Text(
                    _batteryConnected[batteryIndex]
                        ? "Connected"
                        : "Disconnected",
                    style: TextStyle(
                      color: _batteryConnected[batteryIndex]
                          ? (isCritical ? Colors.orange : Colors.green)
                          : Colors.red,
                      fontSize: 16,
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (isCharging && _chargingAnimations[batteryIndex].isAnimating)
            _buildChargingGifAnimation(batteryIndex, isCritical),
        ],
      ),
    );
  }

  Widget _buildChargingBadge(int index, bool isCritical) {
    return Container(
      margin: const EdgeInsets.only(left: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: (isCritical ? Colors.red : Colors.green).withOpacity(0.2),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.flash_on,
            color: isCritical ? Colors.red : Colors.green,
            size: 12,
          ),
          const SizedBox(width: 4),
          Text(
            "CHARGING",
            style: TextStyle(
              color: isCritical ? Colors.red : Colors.green,
              fontSize: 10,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChargingGifAnimation(int index, bool isCritical) {
    int percentage = _voltageToPercentage(_batteryVoltages[index]).round();
    String asset = 'assets/charging/charging.gif';

    if (percentage >= 100) {
      asset = 'assets/charging/fullCharge.gif';
    } else if (percentage >= 90) {
      asset = 'assets/charging/95%.gif';
    } else if (percentage >= 70) {
      asset = 'assets/charging/75%.gif';
    } else if (percentage >= 30) {
      asset = 'assets/charging/35%.gif';
    } else if (percentage >= 15) {
      asset = 'assets/charging/15%.gif';
    }

    String timeToFull = _calculateTimeToFullCharge(index);

    return Column(
      children: [
        const SizedBox(height: 12),
        AspectRatio(
          aspectRatio: 53 / 30,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: Image.asset(
              asset,
              width: double.infinity,
              height: double.infinity,
              fit: BoxFit.fill,
              gaplessPlayback: true,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: (isCritical ? Colors.red : Colors.green).withOpacity(0.1),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: (isCritical ? Colors.red : Colors.green).withOpacity(0.3),
              width: 1,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.timer,
                color: isCritical ? Colors.red : Colors.green,
                size: 14,
              ),
              const SizedBox(width: 8),
              Text(
                timeToFull,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  color: isCritical ? Colors.red : Colors.green,
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Icons.battery_charging_full,
                color: isCritical ? Colors.red : Colors.green,
                size: 14,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Color _getModeColor(String mode) {
    switch (mode) {
      case "CHARGING":
        return Colors.green;
      case "DISCHARGING":
        return Colors.orange;
      case "STANDBY":
        return Colors.blue;
      case "Disconnected🔌":
        return Colors.red;
      default:
        return Colors.grey;
    }
  }

  Widget _buildVoltageCard(int index) {
    double voltage = _batteryVoltages[index];
    int percentage = _voltageToPercentage(voltage).round();
    bool hasBatteryReading = _batteryConnected[index] && voltage > 0;
    bool showMode = hasBatteryReading || _batteryModes[index] != "STANDBY";
    bool isCritical =
        _batteryConnected[index] && voltage > 0 && voltage < CRITICAL_VOLTAGE;
    bool isCharging = _batteryModes[index] == "CHARGING";

    return Card(
      color: isCritical ? Colors.red.shade50 : Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          "BATTERY ${index + 1}",
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        if (isCritical)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: Icon(
                              Icons.warning,
                              color: Colors.red,
                              size: 14,
                            ),
                          ),
                        if (isCharging &&
                            _chargingAnimations[index].isAnimating)
                          _buildChargingBadge(index, isCritical),
                      ],
                    ),
                    if (showMode)
                      Text(
                        _batteryModes[index],
                        style: TextStyle(
                          color: _getModeColor(_batteryModes[index]),
                        ),
                      ),
                  ],
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      hasBatteryReading
                          ? '$percentage%'
                          : '---%',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: isCritical ? Colors.red : Colors.blue,
                      ),
                    ),
                    Text(
                      _batteryConnected[index] ? "Connected" : "Disconnected🔌",
                      style: TextStyle(
                        color: _batteryConnected[index]
                            ? (isCritical ? Colors.orange : Colors.green)
                            : Colors.red,
                        fontSize: 16,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            if (isCharging && _chargingAnimations[index].isAnimating)
              _buildChargingGifAnimation(index, isCritical),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterButton(String text, IconData icon, String filterValue) {
    bool isSelected = _currentFilter == filterValue;
    return ElevatedButton.icon(
      onPressed: () => setState(() => _currentFilter = filterValue),
      icon: Icon(icon, size: 16),
      label: Text(text),
      style: ElevatedButton.styleFrom(
        backgroundColor: isSelected ? Colors.blue : Colors.grey[300],
        foregroundColor: isSelected ? Colors.white : Colors.black,
        minimumSize: const Size(0, 30),
      ),
    );
  }

  Widget _buildHarvestButton(String text, IconData icon) {
    return ElevatedButton.icon(
      onPressed: showHarvestDialog,
      icon: Icon(icon, size: 16),
      label: Text(text),
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.orange.shade300,
        foregroundColor: Colors.white,
        minimumSize: const Size(0, 30),
      ),
    );
  }

  Widget _buildStatusCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(10.0),
        child: Row(
          children: [
            IconButton(
              icon: Icon(
                _isConnected
                    ? Icons.bluetooth_connected_rounded
                    : Icons.bluetooth_disabled_rounded,
                color: _isConnected ? Colors.green : Colors.red,
              ),
              onPressed: _isConnected ? _disconnect : _startScanning,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _status,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: _isConnected ? Colors.green : Colors.red,
                    ),
                  ),
                  Text(
                    _isManualMode
                        ? "Manual Mode"
                        : _isConnected
                        ? "Smart Battery Switching Auto Mode"
                        : "Tap to connect",
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                ],
              ),
            ),
            if (_isScanning) const CircularProgressIndicator(strokeWidth: 2),
          ],
        ),
      ),
    );
  }

  Widget _buildControlButtons() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(8.0),
        child: Wrap(
          spacing: 95,
          children: [
            ElevatedButton(
              onPressed: () => _sendCommand("STATUS"),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color.fromARGB(255, 70, 228, 107),
              ),
              child: const Text("Refresh"),
            ),
            ElevatedButton(
              onPressed: _disconnect,
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color.fromARGB(255, 246, 104, 246),
              ),
              child: const Text("Disconnect"),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActivityLog() {
    return Card(
      color: const Color.fromARGB(255, 145, 201, 246),
      child: Padding(
        padding: const EdgeInsets.all(8.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              "Activity Log",
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: const Color.fromARGB(255, 250, 250, 250),
                  borderRadius: BorderRadius.circular(4),
                ),
                padding: const EdgeInsets.all(4),
                child: _log.isEmpty
                    ? const Center(child: Text("No activity yet"))
                    : ListView.builder(
                        reverse: true,
                        itemCount: _log.length,
                        itemBuilder: (context, index) => Text(
                          _log[index],
                          style: const TextStyle(
                            fontSize: 8,
                            fontFamily: 'Monospace',
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HarvestLineChartPainter extends CustomPainter {
  const _HarvestLineChartPainter({
    required this.values,
    required this.startOfWeek,
  });

  final List<double> values;
  final DateTime startOfWeek;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty) return;

    const left = 38.0;
    const right = 8.0;
    const top = 12.0;
    const bottom = 32.0;
    final plotWidth = size.width - left - right;
    final plotHeight = size.height - top - bottom;
    if (plotWidth <= 0 || plotHeight <= 0) return;

    final maximum = values.reduce((a, b) => a > b ? a : b);
    final maxY = maximum <= 0 ? 1.0 : maximum * 1.15;
    final chartRect = Rect.fromLTWH(left, top, plotWidth, plotHeight);
    final gridPaint = Paint()
      ..color = Colors.blueGrey.shade100
      ..strokeWidth = 1;
    final linePaint = Paint()
      ..color = Colors.deepOrange
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    for (var tick = 0; tick <= 3; tick++) {
      final y = top + plotHeight * tick / 3;
      canvas.drawLine(Offset(left, y), Offset(left + plotWidth, y), gridPaint);

      final tickValue = maxY * (3 - tick) / 3;
      final label = TextPainter(
        text: TextSpan(
          text: tickValue >= 10
              ? tickValue.toStringAsFixed(0)
              : tickValue.toStringAsFixed(1),
          style: TextStyle(color: Colors.blueGrey.shade700, fontSize: 8),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(canvas, Offset(left - label.width - 5, y - label.height / 2));
    }

    final points = List<Offset>.generate(values.length, (index) {
      final x = values.length == 1
          ? left + plotWidth / 2
          : left + plotWidth * index / (values.length - 1);
      final y = top + plotHeight * (1 - values[index] / maxY);
      return Offset(x, y);
    });

    final areaPath = Path()
      ..moveTo(points.first.dx, top + plotHeight)
      ..lineTo(points.first.dx, points.first.dy);
    for (final point in points.skip(1)) {
      areaPath.lineTo(point.dx, point.dy);
    }
    areaPath
      ..lineTo(points.last.dx, top + plotHeight)
      ..close();
    canvas.drawPath(
      areaPath,
      Paint()..color = const Color.fromARGB(25, 255, 87, 34),
    );

    canvas.save();
    canvas.clipRect(chartRect);
    final linePath = Path()..moveTo(points.first.dx, points.first.dy);
    for (final point in points.skip(1)) {
      linePath.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(linePath, linePaint);

    for (var index = 0; index < points.length; index++) {
      final point = points[index];
      canvas.drawCircle(point, 4, Paint()..color = Colors.white);
      canvas.drawCircle(point, 3, Paint()..color = Colors.deepOrange);

      final value = values[index];
      final valueText = TextPainter(
        text: TextSpan(
          text: value == value.roundToDouble()
              ? value.toStringAsFixed(0)
              : value.toStringAsFixed(1),
          style: const TextStyle(
            color: Colors.deepOrange,
            fontSize: 8,
            fontWeight: FontWeight.bold,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final abovePoint = point.dy - valueText.height - 6;
      final labelY = abovePoint < top ? point.dy + 6 : abovePoint;
      valueText.paint(canvas, Offset(point.dx - valueText.width / 2, labelY));
    }
    canvas.restore();

    const weekdays = ['MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT', 'SUN'];
    for (var index = 0; index < values.length; index++) {
      final x = points[index].dx;
      final day = startOfWeek.add(Duration(days: index));
      final dayLabel = TextPainter(
        text: TextSpan(
          text: weekdays[index % weekdays.length],
          style: const TextStyle(
            color: Colors.black87,
            fontSize: 8,
            fontWeight: FontWeight.bold,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      dayLabel.paint(canvas, Offset(x - dayLabel.width / 2, size.height - 22));

      final dateLabel = TextPainter(
        text: TextSpan(
          text: '${day.month}/${day.day}',
          style: TextStyle(color: Colors.blueGrey.shade700, fontSize: 7),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      dateLabel.paint(
        canvas,
        Offset(x - dateLabel.width / 2, size.height - 11),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HarvestLineChartPainter oldDelegate) {
    if (oldDelegate.startOfWeek != startOfWeek ||
        oldDelegate.values.length != values.length) {
      return true;
    }
    for (var index = 0; index < values.length; index++) {
      if (oldDelegate.values[index] != values[index]) return true;
    }
    return false;
  }
}
