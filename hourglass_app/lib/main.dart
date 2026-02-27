import 'dart:async';
import 'dart:math';
import 'dart:typed_data';



import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';



/// ====== Keys for persistence ======
const _kIsRunning = 'is_running';
const _kBankSpendable = 'bank_spendable';

const _kRatio = 'ratio'; // y per x; if phone down earns 1 sec, phone up spends (1/ratio) etc.
const _kStartGraceUntilMs = 'start_grace_until_ms';

/// ====== Notification channel ======
const _notifChannelId = 'hourglass_channel';
const _notifChannelName = 'Hourglass';
const _notifChannelDesc = 'Hourglass timer notifications';

final FlutterLocalNotificationsPlugin _notifications =
    FlutterLocalNotificationsPlugin();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await _initNotifications();
  await _initBackgroundService();

  runApp(const HourglassApp());
}

/// Initialize local notifications (Android).
Future<void> _initNotifications() async {
  const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
  const initSettings = InitializationSettings(android: androidInit);

  await _notifications.initialize(initSettings);

  const androidChannel = AndroidNotificationChannel(
    _notifChannelId,
    _notifChannelName,
    description: _notifChannelDesc,
    importance: Importance.high,
  );

  final androidPlugin =
      _notifications.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  await androidPlugin?.createNotificationChannel(androidChannel);
}

/// Initialize background service.
Future<void> _initBackgroundService() async {
  final service = FlutterBackgroundService();

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: _onServiceStart,
      isForegroundMode: true,
      autoStart: false,
      foregroundServiceNotificationId: 4242,
      initialNotificationTitle: 'Hourglass running',
      initialNotificationContent: 'Tracking orientation…',
    ),
    iosConfiguration: IosConfiguration(
      onForeground: _onServiceStart,
      onBackground: (_) async => false,
    ),
  );
}

/// Service entry point.
/// IMPORTANT: must be a top-level function.
@pragma('vm:entry-point')
void _onServiceStart(ServiceInstance service) async {
  // Make sure plugins are registered in background isolate.
  WidgetsFlutterBinding.ensureInitialized();

  // Load prefs
  final prefs = await SharedPreferences.getInstance();

  // Stream subscription for accelerometer
  StreamSubscription<AccelerometerEvent>? sub;

  // We’ll maintain a smoothed “isFacingDown” signal.
  // Pixel orientation: if screen faces down, Z acceleration tends to be ~ -9.8 (depends on axis),
  // but accelerometer includes gravity + motion. We'll use a simple threshold + smoothing.
  bool isFacingDown = false;
  double smoothedZ = 0;

  // Helper: update foreground notification text
  Future<void> updateForegroundText(String text) async {
    if (service is AndroidServiceInstance) {
      await service.setForegroundNotificationInfo(
        title: 'Hourglass running',
        content: text,
      );
    }
  }

  // Start listening
  sub = accelerometerEventStream().listen((e) {
    // Simple low-pass filter on Z
    smoothedZ = 0.9 * smoothedZ + 0.1 * e.z;

    // Heuristic:
    // If phone screen is DOWN on a table, z is usually negative (device axis depends),
    // but for many Android devices, z ~ 9.8 when screen faces up, and z ~ -9.8 when screen faces down.
    // We'll treat "down" as smoothedZ < -5.0.
    isFacingDown = smoothedZ < -5.0;
  });

  // Main loop: tick once per second
  Timer.periodic(const Duration(seconds: 1), (timer) async {
    final running = prefs.getBool(_kIsRunning) ?? false;
    if (!running) {
      // If user stopped, clean up and stop service
      await updateForegroundText('Stopped');
      timer.cancel();
      await sub?.cancel();
      service.stopSelf();
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final graceUntil = prefs.getInt(_kStartGraceUntilMs) ?? 0;
    if (nowMs < graceUntil) {
      // During grace: don't spend, don't earn
      await updateForegroundText('Get ready… ${((graceUntil - nowMs) / 1000).ceil()}s');
      return;
}


    double ratio = prefs.getDouble(_kRatio) ?? 1.0;
    ratio = ratio.clamp(0.25, 4.0);

    double bank = prefs.getDouble(_kBankSpendable)
      ?? (prefs.getInt('bank_seconds')?.toDouble() ?? 0.0);


    // Define:
    // - Face DOWN: earn +1 sec per tick
    // - Face UP: spend -ratio sec per tick  (so ratio>1 spends faster; ratio<1 spends slower)
    //
    // If you want the opposite meaning, swap this logic; but this matches “reward y for x”
    // by letting ratio scale the spending rate.
    if (isFacingDown) {
      bank += ratio;     // earn spendable time
    } else {
      bank -= 1.0;       // spend 1 spendable second per second
    }

    if (bank < 0) bank = 0;

    await prefs.setDouble(_kBankSpendable, bank);


    // Update foreground notification so you can see it running
    final shown = bank.floor();
    await updateForegroundText(
      '${isFacingDown ? "Down: +${ratio.toStringAsFixed(2)}" : "Up: -1"} | Left: ${shown}s',
    );


    // If empty => alert and stop
    if (bank <= 0 && !isFacingDown) {
      await _fireAlarm();

      await prefs.setBool(_kIsRunning, false);

      // Stop service
      timer.cancel();
      await sub?.cancel();
      service.stopSelf();
    }
  });

  // Allow UI to send commands
  service.on('stop').listen((_) async {
    await prefs.setBool(_kIsRunning, false);
  });
}

/// Alarm: notification + vibration pattern.
Future<void> _fireAlarm() async {
  final androidDetails = AndroidNotificationDetails(
  _notifChannelId,
  _notifChannelName,
  channelDescription: _notifChannelDesc,
  importance: Importance.max,
  priority: Priority.high,
  playSound: true,
  enableVibration: true,
  vibrationPattern: Int64List.fromList([0, 800, 300, 800, 300, 1200]),
);

final details = NotificationDetails(android: androidDetails);


  await _notifications.show(
    9001,
    'Hourglass empty',
    'Your face-up time is fully spent.',
    details,
  );
}

class HourglassApp extends StatelessWidget {
  const HourglassApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Hourglass',
      theme: ThemeData(useMaterial3: true),
      home: const HourglassHome(),
    );
  }
}

class HourglassHome extends StatefulWidget {
  const HourglassHome({super.key});

  @override
  State<HourglassHome> createState() => _HourglassHomeState();
}

class _HourglassHomeState extends State<HourglassHome> {
  late SharedPreferences _prefs;
  bool _loaded = false;

  bool _running = false;
  double _bank = 0.0;
  double _ratio = 1.0;

  Timer? _uiPoll;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    _prefs = await SharedPreferences.getInstance();

    // Request notification permission on Android 13+
    await Permission.notification.request();

    _running = _prefs.getBool(_kIsRunning) ?? false;
    _bank = _prefs.getDouble(_kBankSpendable)
        ?? (_prefs.getInt('bank_seconds')?.toDouble() ?? 0.0);
    _ratio = _prefs.getDouble(_kRatio) ?? 1.0;

    // UI poll to reflect background updates
    _uiPoll = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      await _prefs.reload(); // <-- IMPORTANT: refresh values written by background isolate
      final bank = _prefs.getDouble(_kBankSpendable)
        ?? (_prefs.getInt('bank_seconds')?.toDouble() ?? 0.0);

      final running = _prefs.getBool(_kIsRunning) ?? false;
      if (mounted) {
        setState(() {
          _bank = bank;
          _running = running;
        });
      }
    });


    setState(() => _loaded = true);
  }

  @override
  void dispose() {
    _uiPoll?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    await _prefs.setDouble(_kRatio, _ratio);
    await _prefs.setBool(_kIsRunning, true);
    await _prefs.setInt(_kStartGraceUntilMs, DateTime.now().millisecondsSinceEpoch + 3000);
    final service = FlutterBackgroundService();
    await service.startService();

    setState(() => _running = true);
  }

  Future<void> _stop() async {
    final service = FlutterBackgroundService();
    service.invoke('stop');

    await _prefs.setBool(_kIsRunning, false);
    setState(() => _running = false);
  }

  Future<void> _resetBank() async {
    await _prefs.setDouble(_kBankSpendable, 0.0);
    setState(() => _bank = 0.0);

  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final timeLeftSec = _bank.floor();
    final timeLeftMin = (timeLeftSec / 60).toStringAsFixed(1);

    return Scaffold(
      appBar: AppBar(title: const Text('Hourglass')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            // Hourglass visual (simple “gravity flip”)
            Expanded(
              child: Center(
                child: HourglassVisual(
                  running: _running,
                  
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'Time left: $timeLeftSec sec  (~$timeLeftMin min)',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Text('Spend ratio'),
                Expanded(
                  child: Slider(
                    value: _ratio,
                    min: 0.25,
                    max: 2.0,
                    divisions: 7, // gives steps of 0.25
                    label: _ratio.toStringAsFixed(2),
                    onChanged: _running
                        ? null
                        : (v) => setState(() => _ratio = v),
                  ),
                ),
                SizedBox(
                  width: 56,
                  child: Text(_ratio.toStringAsFixed(2)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton(
                    onPressed: _running ? null : _start,
                    child: const Text('Start'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    onPressed: _running ? _stop : null,
                    child: const Text('Stop'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _running ? null : _resetBank,
              child: const Text('Reset bank to 0'),
            ),
          ],
        ),
      ),
    );
  }
}

/// A lightweight hourglass animation:
/// - It “flips” based on accelerometer direction when app is open.
/// - When background running, we don’t animate continuously (UI just reflects bank).
class HourglassVisual extends StatefulWidget {
  final bool running;


  const HourglassVisual({
    super.key,
    required this.running,
    
  });

  @override
  State<HourglassVisual> createState() => _HourglassVisualState();
}

class _HourglassVisualState extends State<HourglassVisual> {
  StreamSubscription<AccelerometerEvent>? _sub;
  double _z = 0; // smoothed
  double _flip = 0; // 0 = upright, pi = upside down

  @override
  void initState() {
    super.initState();
    _sub = accelerometerEventStream().listen((e) {
      setState(() {
        _z = 0.9 * _z + 0.1 * e.z;
        final facingDown = _z < -5.0;
        _flip = facingDown ? pi : 0.0;
      });
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Map bankSeconds to “sand fill” 0..1
    // Use a soft cap so it still looks good when bank grows large


    return AnimatedRotation(
      turns: _flip / (2 * pi),
      duration: const Duration(milliseconds: 250),
      child: CustomPaint(
        size: const Size(220, 320),
        painter: _HourglassPainter(),
      ),
    );
  }
}

class _HourglassPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final framePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 10;

    final centerX = w / 2;
    final topY = 20.0;
    final bottomY = h - 20.0;
    final neckY = h / 2;

    // Hourglass outline path
    final path = Path()
      ..moveTo(40, topY)
      ..lineTo(w - 40, topY)
      ..lineTo(centerX + 18, neckY - 10)
      ..lineTo(w - 40, bottomY)
      ..lineTo(40, bottomY)
      ..lineTo(centerX - 18, neckY - 10)
      ..close();

    canvas.drawPath(path, framePaint);

    // Optional: draw a small "neck" line to emphasize orientation
    final neckPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6;

    canvas.drawLine(
      Offset(centerX - 10, neckY),
      Offset(centerX + 10, neckY),
      neckPaint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

