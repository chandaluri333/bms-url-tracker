import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

final FlutterLocalNotificationsPlugin notificationsPlugin =
    FlutterLocalNotificationsPlugin();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
  await notificationsPlugin.initialize(
    const InitializationSettings(android: androidInit),
  );

  // Request Android 13+ notification permission
  await notificationsPlugin
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.requestNotificationsPermission();

  runApp(const BmsUrlTrackerApp());
}

class BmsUrlTrackerApp extends StatelessWidget {
  const BmsUrlTrackerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BMS Ticket Tracker',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFF84464), // BookMyShow crimson
          brightness: Brightness.dark,
        ),
      ),
      home: const TrackerHomeScreen(),
    );
  }
}

class TrackedMovie {
  final String id; // e.g., ET00439706
  final String title; // e.g., Avengers: Doomsday
  final String city; // e.g., hyderabad
  final String slug; // e.g., avengers-doomsday
  final String originalUrl;
  final String targetDate; // YYYYMMDD, e.g., 20261217
  bool isTracking;
  bool ticketsLive;
  String statusMessage;
  String lastChecked;

  TrackedMovie({
    required this.id,
    required this.title,
    required this.city,
    required this.slug,
    required this.originalUrl,
    required this.targetDate,
    this.isTracking = true,
    this.ticketsLive = false,
    this.statusMessage = 'Waiting for first check...',
    this.lastChecked = 'Never',
  });

  /// Whole-city movie landing page (detects bookings opening for ANY date/theatre)
  String get moviePageUrl =>
      'https://in.bookmyshow.com/movies/$city/$slug/$id';

  /// Date-specific showtimes URL
  String get buyTicketsUrl =>
      'https://in.bookmyshow.com/movies/$city/$slug/buytickets/$id/$targetDate';

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'city': city,
        'slug': slug,
        'originalUrl': originalUrl,
        'targetDate': targetDate,
        'isTracking': isTracking,
        'ticketsLive': ticketsLive,
        'statusMessage': statusMessage,
        'lastChecked': lastChecked,
      };

  factory TrackedMovie.fromJson(Map<String, dynamic> json) => TrackedMovie(
        id: json['id'],
        title: json['title'],
        city: json['city'],
        slug: json['slug'],
        originalUrl: json['originalUrl'],
        targetDate: json['targetDate'],
        isTracking: json['isTracking'] ?? true,
        ticketsLive: json['ticketsLive'] ?? false,
        statusMessage: json['statusMessage'] ?? 'Ready',
        lastChecked: json['lastChecked'] ?? 'Never',
      );
}

class BmsUrlParser {
  static TrackedMovie? parse(String rawUrl, String targetDate) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !uri.host.contains('bookmyshow.com')) return null;

    final segments = uri.pathSegments;
    final etMatch = RegExp(r'(ET\d+)', caseSensitive: false).firstMatch(rawUrl);
    if (etMatch == null) return null;

    final movieId = etMatch.group(1)!.toUpperCase();
    String city = 'hyderabad';
    String slug = 'movie';

    final moviesIdx = segments.indexOf('movies');
    if (moviesIdx != -1 && segments.length > moviesIdx + 2) {
      city = segments[moviesIdx + 1].toLowerCase();
      slug = segments[moviesIdx + 2].toLowerCase();
    }

    final formattedTitle = slug
        .split('-')
        .map((w) => w.isEmpty ? '' : '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');

    return TrackedMovie(
      id: movieId,
      title: formattedTitle,
      city: city,
      slug: slug,
      originalUrl: rawUrl.trim(),
      targetDate: targetDate,
    );
  }
}

class TrackerHomeScreen extends StatefulWidget {
  const TrackerHomeScreen({super.key});

  @override
  State<TrackerHomeScreen> createState() => _TrackerHomeScreenState();
}

class _TrackerHomeScreenState extends State<TrackerHomeScreen> {
  final TextEditingController _urlController = TextEditingController(
    text: 'https://in.bookmyshow.com/movies/hyderabad/avengers-doomsday/ET00439706',
  );
  final TextEditingController _dateController = TextEditingController(
    text: '20261217',
  );

  List<TrackedMovie> _watchlist = [];
  Timer? _pollingTimer;
  bool _isChecking = false;
  bool _fastMode = true; // true = 15s + jitter, false = 60s + jitter

  @override
  void initState() {
    super.initState();
    _loadWatchlist();
    _startSequentialMonitor();
  }

  @override
  void dispose() {
    _pollingTimer?.cancel();
    _urlController.dispose();
    _dateController.dispose();
    super.dispose();
  }

  Future<void> _loadWatchlist() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('bms_watchlist');
    if (raw != null) {
      final List decoded = jsonDecode(raw);
      setState(() {
        _watchlist = decoded.map((e) => TrackedMovie.fromJson(e)).toList();
      });
    }
  }

  Future<void> _saveWatchlist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'bms_watchlist',
      jsonEncode(_watchlist.map((e) => e.toJson()).toList()),
    );
  }

  /// Sequential monitor: waits for check completion, then adds 2-5s random jitter
  void _startSequentialMonitor({int? cooldownSeconds}) {
    _pollingTimer?.cancel();
    final baseSeconds = cooldownSeconds ?? (_fastMode ? 15 : 60);
    final jitterSeconds = 2 + Random().nextInt(4); // Random 2 to 5 seconds

    _pollingTimer = Timer(Duration(seconds: baseSeconds + jitterSeconds), () async {
      await _checkAllActiveMovies();
      if (mounted) {
        _startSequentialMonitor();
      }
    });
  }

  void _addMovieFromUrl() {
    final movie = BmsUrlParser.parse(
      _urlController.text,
      _dateController.text.trim(),
    );

    if (movie == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Invalid BookMyShow movie URL. Must contain an ET code.'),
        ),
      );
      return;
    }

    setState(() {
      _watchlist.removeWhere((m) => m.id == movie.id);
      _watchlist.insert(0, movie);
      _urlController.clear();
    });
    _saveWatchlist();
    _checkSingleMovie(movie);
  }

  Future<void> _checkAllActiveMovies() async {
    if (_isChecking) return;
    setState(() => _isChecking = true);

    for (final movie in _watchlist.where((m) => m.isTracking)) {
      await _checkSingleMovie(movie);
    }

    if (mounted) setState(() => _isChecking = false);
  }

  Future<void> _checkSingleMovie(TrackedMovie movie) async {
    final nowStr = DateFormat('hh:mm:ss a').format(DateTime.now());
    final headers = {
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36',
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
      'Accept-Language': 'en-IN,en;q=0.9',
    };

    try {
      // 1. Check whole-city movie page (catches bookings opening for ANY date)
      final cityResponse = await http
          .get(Uri.parse(movie.moviePageUrl), headers: headers)
          .timeout(const Duration(seconds: 15));

      if (cityResponse.statusCode == 403 || cityResponse.statusCode == 429) {
        setState(() {
          movie.lastChecked = nowStr;
          movie.statusMessage =
              'Rate-limited (${cityResponse.statusCode}) - pausing 5 min';
        });
        _startSequentialMonitor(cooldownSeconds: 300);
        await _saveWatchlist();
        return;
      }

      final cityBody = cityResponse.body;
      final cityBookingsOpen =
          cityBody.contains('/buytickets/${movie.id}') ||
          cityBody.contains('"Book tickets"') ||
          cityBody.contains('>Book tickets<');

      // 2. Also check the specific target date showtimes endpoint
      final dateResponse = await http
          .get(Uri.parse(movie.buyTicketsUrl), headers: headers)
          .timeout(const Duration(seconds: 15));

      final finalPath = dateResponse.request?.url.path ?? '';
      final stayedOnBuyTickets = finalPath.contains('/buytickets/');
      final hasShowtimeMarkers = dateResponse.body.contains('data-online="Y"') ||
          dateResponse.body.contains('"isAvailable":true') ||
          dateResponse.body.contains('showtimes-list');

      final isLive = cityBookingsOpen || (stayedOnBuyTickets && hasShowtimeMarkers);

      setState(() {
        movie.lastChecked = nowStr;
        if (isLive) {
          final wasAlreadyLive = movie.ticketsLive;
          movie.ticketsLive = true;
          movie.statusMessage = 'TICKETS LIVE in ${movie.city.toUpperCase()}!';
          if (!wasAlreadyLive) {
            _sendNotification(movie);
          }
        } else {
          movie.ticketsLive = false;
          movie.statusMessage =
              'Not open yet (${_fastMode ? "15s+jitter" : "60s+jitter"})';
        }
      });
    } catch (e) {
      setState(() {
        movie.lastChecked = nowStr;
        movie.statusMessage = 'Network error: ${e.runtimeType}';
      });
    }
    await _saveWatchlist();
  }

  Future<void> _sendNotification(TrackedMovie movie) async {
    const androidDetails = AndroidNotificationDetails(
      'bms_ticket_alerts',
      'Ticket Availability Alerts',
      channelDescription: 'Notifies when BookMyShow tickets open',
      importance: Importance.max,
      priority: Priority.max,
      playSound: true,
      enableVibration: true,
    );

    await notificationsPlugin.show(
      movie.id.hashCode,
      'Tickets Available: ${movie.title}',
      'Shows are now live in ${movie.city.toUpperCase()} (${movie.id})!',
      const NotificationDetails(android: androidDetails),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('BMS URL Ticket Tracker'),
        actions: [
          Row(
            children: [
              Text(
                _fastMode ? '15s' : '60s',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              Switch(
                value: _fastMode,
                onChanged: (val) {
                  setState(() => _fastMode = val);
                  _startSequentialMonitor();
                },
              ),
            ],
          ),
          IconButton(
            icon: _isChecking
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            tooltip: 'Check Now',
            onPressed: _checkAllActiveMovies,
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            TextField(
              controller: _urlController,
              decoration: const InputDecoration(
                labelText: 'Paste BookMyShow Movie URL',
                hintText: 'https://in.bookmyshow.com/movies/hyderabad/.../ET...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _dateController,
                    decoration: const InputDecoration(
                      labelText: 'Target Date (YYYYMMDD)',
                      border: OutlineInputBorder(),
                    ),
                    keyboardType: TextInputType.number,
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.icon(
                  onPressed: _addMovieFromUrl,
                  icon: const Icon(Icons.add_alert),
                  label: const Text('Track URL'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Expanded(
              child: _watchlist.isEmpty
                  ? const Center(
                      child: Text('Paste a BookMyShow movie URL above to start.'),
                    )
                  : ListView.builder(
                      itemCount: _watchlist.length,
                      itemBuilder: (context, index) {
                        final item = _watchlist[index];
                        return Card(
                          color: item.ticketsLive
                              ? Colors.green.withOpacity(0.2)
                              : null,
                          child: ListTile(
                            title: Text(
                              '${item.title} (${item.id})',
                              style: const TextStyle(fontWeight: FontWeight.bold),
                            ),
                            subtitle: Text(
                              'City: ${item.city.toUpperCase()} · Date: ${item.targetDate}\n'
                              'Status: ${item.statusMessage}\n'
                              'Last checked: ${item.lastChecked}',
                            ),
                            isThreeLine: true,
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Switch(
                                  value: item.isTracking,
                                  onChanged: (val) {
                                    setState(() => item.isTracking = val);
                                    _saveWatchlist();
                                  },
                                ),
                                IconButton(
                                  icon: const Icon(Icons.delete_outline),
                                  onPressed: () {
                                    setState(() => _watchlist.removeAt(index));
                                    _saveWatchlist();
                                  },
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
