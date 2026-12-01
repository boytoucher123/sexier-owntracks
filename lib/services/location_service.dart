import 'dart:async';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../models/settings.dart';
import '../strings.dart';

enum LocationAccess {
  /// We haven't asked yet, or the user dismissed the prompt.
  notAsked,

  /// Only while the app is open. Friends won't see updates in the background.
  whileUsing,

  /// All the time. What we want.
  always,

  /// Blocked. Only fixable from system settings.
  denied,

  /// Location services are switched off for the whole phone.
  servicesOff,
}

/// A position plus the phone's battery, ready to publish.
class DeviceFix {
  DeviceFix(this.position, this.battery, this.charging, this.trigger);
  final Position position;
  final int? battery;
  final bool? charging;

  /// OwnTracks trigger: `p` ping, `u` user, `r` response to request, `t` timer.
  final String trigger;
}

/// Watches the phone's location in the foreground and background.
class LocationService {
  final _battery = Battery();
  StreamSubscription<Position>? _sub;
  Timer? _heartbeat;
  Timer? _watchdog;
  DateTime? _lastStreamAt;
  Position? _last;

  /// Where and when we last handed a fix to [onFix], for deciding whether a
  /// new one is worth sending.
  Position? _lastSent;
  DateTime? _lastSentAt;
  TrackingMode _mode = TrackingMode.balanced;

  final ValueNotifier<Position?> current = ValueNotifier(null);

  /// Called with every fix that should be published.
  void Function(DeviceFix fix)? onFix;

  Position? get last => _last;

  Future<LocationAccess> access() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      return LocationAccess.servicesOff;
    }
    final p = await Geolocator.checkPermission();
    return _map(p);
  }

  /// Shows the system prompt. On Android 11+ and iOS, "always" has to be
  /// requested as a second step after "while using".
  Future<LocationAccess> request() async {
    final p = await Geolocator.requestPermission();
    return _map(p);
  }

  Future<void> openSettings() => Geolocator.openAppSettings();
  Future<void> openLocationSettings() => Geolocator.openLocationSettings();

  LocationAccess _map(LocationPermission p) {
    switch (p) {
      case LocationPermission.always:
        return LocationAccess.always;
      case LocationPermission.whileInUse:
        return LocationAccess.whileUsing;
      case LocationPermission.deniedForever:
        return LocationAccess.denied;
      case LocationPermission.denied:
      case LocationPermission.unableToDetermine:
        return LocationAccess.notAsked;
    }
  }

  Future<void> start(TrackingMode mode) async {
    await stop();
    final a = await access();
    if (a != LocationAccess.always && a != LocationAccess.whileUsing) return;

    _mode = mode;
    _listen();

    // The plugin silently drops the request if its background service
    // hasn't finished starting, and the system can also stop delivering.
    // If the stream goes quiet for too long, start it again.
    _watchdog = Timer.periodic(const Duration(minutes: 1), (_) {
      if (streamStalled(DateTime.now())) _listen();
    });

    // Even when nobody moves, send a check-in so friends can see the phone
    // is alive and the battery level stays fresh. On Android this timer
    // freezes while the phone sleeps, so the location stream (which the
    // system wakes us for) does the same check in [_onStream].
    _heartbeat = Timer.periodic(_heartbeatFor(mode), (_) {
      if (_checkInDue(DateTime.now())) reportNow('t');
    });

    // Publish where we are right away rather than waiting for movement.
    unawaited(reportNow('u'));
  }

  void _listen() {
    _sub?.cancel();
    _lastStreamAt = DateTime.now();
    _sub = Geolocator.getPositionStream(locationSettings: _settingsFor(_mode))
        .listen(_onStream, onError: (Object _) {});
  }

  /// No fix from the stream for three intervals (at least 2 minutes).
  /// Android only: there the stream reports even when standing still, while
  /// on iOS silence just means you haven't moved.
  bool streamStalled(DateTime now) {
    if (kIsWeb || !Platform.isAndroid) return false;
    final at = _lastStreamAt;
    if (_sub == null || at == null) return false;
    var limit = _intervalFor(_mode) * 3;
    if (limit < const Duration(minutes: 2)) limit = const Duration(minutes: 2);
    return now.difference(at) > limit;
  }

  /// Call when the app comes back to the front.
  void checkStream() {
    if (streamStalled(DateTime.now())) _listen();
  }

  Future<void> stop() async {
    _watchdog?.cancel();
    _watchdog = null;
    await _sub?.cancel();
    _sub = null;
    _lastStreamAt = null;
    _heartbeat?.cancel();
    _heartbeat = null;
  }

  /// Gets a fresh fix and publishes it. Used for "refresh", for the
  /// heartbeat, and when someone else asks for our location.
  Future<void> reportNow(String trigger) async {
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 20),
        ),
      );
      await _emit(pos, trigger);
    } on Object {
      final l = _last;
      if (l != null) await _emit(l, trigger);
    }
  }

  /// The stream delivers a fix every interval even when standing still (so
  /// the phone wakes up regularly). Send it if we moved far enough, or if a
  /// check-in is due.
  void _onStream(Position pos) {
    final now = DateTime.now();
    _lastStreamAt = now;
    final prev = _lastSent;
    final moved =
        prev == null ||
        Geolocator.distanceBetween(
              prev.latitude,
              prev.longitude,
              pos.latitude,
              pos.longitude,
            ) >=
            minMoveMeters(_mode);
    if (moved) {
      _emit(pos, 'p');
    } else if (_checkInDue(now)) {
      _emit(pos, 't');
    } else {
      _last = pos;
      current.value = pos;
    }
  }

  /// A check-in is due a little before the heartbeat period has passed, so
  /// a fix arriving slightly early still counts.
  bool _checkInDue(DateTime now) {
    final at = _lastSentAt;
    if (at == null) return true;
    return now.difference(at) >= _heartbeatFor(_mode) * 0.9;
  }

  /// How far you have to move before an update is sent straight away.
  static int minMoveMeters(TrackingMode m) => switch (m) {
    TrackingMode.batterySaver => 500,
    TrackingMode.balanced => 100,
    TrackingMode.precise => 15,
  };

  Future<void> _emit(Position pos, String trigger) async {
    if (!pos.latitude.isFinite || !pos.longitude.isFinite) return;
    _last = pos;
    _lastSent = pos;
    _lastSentAt = DateTime.now();
    current.value = pos;
    int? level;
    bool? charging;
    try {
      level = await _battery.batteryLevel;
      final st = await _battery.batteryState;
      charging = st == BatteryState.charging || st == BatteryState.full
          ? true
          : st == BatteryState.discharging ||
                st == BatteryState.connectedNotCharging
          ? false
          : null;
    } on Object {
      // battery info is optional
    }
    onFix?.call(DeviceFix(pos, level, charging, trigger));
  }

  Duration _heartbeatFor(TrackingMode m) => switch (m) {
    TrackingMode.batterySaver => const Duration(minutes: 30),
    TrackingMode.balanced => const Duration(minutes: 15),
    TrackingMode.precise => const Duration(minutes: 5),
  };

  static Duration _intervalFor(TrackingMode m) => switch (m) {
    TrackingMode.batterySaver => const Duration(minutes: 10),
    TrackingMode.balanced => const Duration(minutes: 2),
    TrackingMode.precise => const Duration(seconds: 20),
  };

  LocationSettings _settingsFor(TrackingMode m) {
    final distance = minMoveMeters(m);
    final interval = _intervalFor(m);
    final accuracy = switch (m) {
      TrackingMode.batterySaver => LocationAccuracy.low,
      TrackingMode.balanced => LocationAccuracy.medium,
      TrackingMode.precise => LocationAccuracy.high,
    };

    if (!kIsWeb && Platform.isAndroid) {
      // No distance filter: the system then wakes the app every [interval]
      // even when you haven't moved, which is what keeps check-ins going
      // while the phone sleeps. [_onStream] filters out the small moves.
      return AndroidSettings(
        accuracy: accuracy,
        distanceFilter: 0,
        intervalDuration: interval,
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: Txt.sharingYourLocation,
          notificationText: Txt.yourFriendsCanSeeWhere2,
          notificationChannelName: Txt.locationSharing,
          setOngoing: true,
          enableWakeLock: false,
        ),
      );
    }
    if (!kIsWeb && Platform.isIOS) {
      return AppleSettings(
        accuracy: accuracy,
        distanceFilter: distance,
        activityType: ActivityType.other,
        // Pausing means iOS stops waking the app once you sit still, and
        // nothing gets sent until you open it again.
        pauseLocationUpdatesAutomatically: false,
        showBackgroundLocationIndicator: false,
        allowBackgroundLocationUpdates: true,
      );
    }
    return LocationSettings(accuracy: accuracy, distanceFilter: distance);
  }
}
