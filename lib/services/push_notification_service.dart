// FILE: services/push_notification_service.dart
// Firebase Cloud Messaging (push) + local notifications: permission, FCM token save, foreground/background/tap handling.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../firebase_options.dart';
import '../screens/auth/post_login_router.dart' show resolvePostAuthScreen;
import '../screens/chat_screen.dart';
import '../screens/booking_detail_screen.dart';
import '../screens/notification_detail_screen.dart';
import '../screens/help_center_screen.dart';
import '../screens/packages_screen.dart' show AddServiceFromNotificationScreen;
import '../models/notification/app_notification.dart' show isAddServiceNotificationType;
import '../utils/app_session.dart';
import '../utils/nav_key.dart';
import '../utils/notification_badge.dart';
import '../utils/service_locator.dart';

/// Firebase messaging background handler.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  } catch (e) {
    if (kDebugMode) debugPrint('[Push] Firebase.initializeApp in background isolate: $e');
  }

  if (kDebugMode) {
    debugPrint('[Push] background message: ${message.messageId} | ${message.data}');
  }

  if (!Platform.isAndroid) {
    return;
  }

  try {
    final localNotifications = FlutterLocalNotificationsPlugin();
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await localNotifications.initialize(const InitializationSettings(android: androidInit));

    const channel = AndroidNotificationChannel(
      'aira_notifications',
      'Sunndari Notifications',
      description: 'Booking, Chat And Account Updates From Sunndari',
      importance: Importance.max,
    );
    await localNotifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(channel);
    final title = message.notification?.title ??
        message.data['title']?.toString() ??
        'Sunndari';
    final body = message.notification?.body ??
        message.data['message']?.toString() ??
        message.data['body']?.toString() ??
        '';

    await localNotifications.show(
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          channel.id,
          channel.name,
          channelDescription: channel.description,
          importance: Importance.max,
          priority: Priority.high,
          visibility: NotificationVisibility.public,
        ),
      ),
      payload: jsonEncode(message.data),
    );
  } catch (e) {
    if (kDebugMode) debugPrint('[Push] failed to draw background notification: $e');
  }
}

/// Push Notification Service — API/data layer.
class PushNotificationService {
  PushNotificationService._();
  static final PushNotificationService instance = PushNotificationService._();

  static const _androidChannel = AndroidNotificationChannel(
    'aira_notifications',
    'Sunndari Notifications',
    description: 'Booking, Chat And Account Updates From Sunndari',
    importance: Importance.max,
  );

  final FlutterLocalNotificationsPlugin _localNotifications = FlutterLocalNotificationsPlugin();
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;

  bool _localNotificationsInitialized = false;
  bool _messagingInitialized = false;
  String? _subscribedTopic;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _badgeSub;
  StreamSubscription<RemoteMessage>? _onMessageSub;
  StreamSubscription<RemoteMessage>? _onOpenedSub;
  StreamSubscription<String>? _onTokenRefreshSub;

  /// Initialises local notifications.
  Future<void> initLocalNotifications() async {
    if (_localNotificationsInitialized) return;
    _localNotificationsInitialized = true;

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    await _localNotifications.initialize(
      const InitializationSettings(android: androidInit, iOS: iosInit),
      onDidReceiveNotificationResponse: (response) {
        _handleTapPayload(response.payload);
      },
    );

    final androidImpl = _localNotifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await androidImpl?.createNotificationChannel(_androidChannel);
    await androidImpl?.requestNotificationsPermission();
  }

  /// Initialises messaging.
  Future<void> initMessaging() async {
    if (_messagingInitialized) return;
    _messagingInitialized = true;

    final messaging = FirebaseMessaging.instance;

    try {
      await messaging.requestPermission(alert: true, badge: true, sound: true);
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] requestPermission failed: $e');
    }

    try {
      await messaging.setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] foreground options failed: $e');
    }

    // Listeners FIRST: on iOS the token/topic calls below can throw or wait for
    // the APNs token, and that must never stop messages from being handled.
    _onMessageSub?.cancel();
    _onOpenedSub?.cancel();
    _onTokenRefreshSub?.cancel();
    _onMessageSub = FirebaseMessaging.onMessage.listen(_onForegroundMessage);
    _onOpenedSub = FirebaseMessaging.onMessageOpenedApp.listen((message) => _navigateFor(message.data));
    _onTokenRefreshSub = messaging.onTokenRefresh.listen((token) {
      _saveToken(token);
      _subscribeToOwnTopic();
    });
    _listenForFirestoreBadge();

    try {
      await _subscribeToOwnTopic();
      await _saveToken();
      await _printTokenForTesting();
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] token/topic setup failed: $e');
    }

    final initialMessage = await messaging.getInitialMessage();
    if (initialMessage != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _navigateFor(initialMessage.data));
    }
  }

  /// iOS only: the FCM token (and topic subscription) does not work until Apple has
  /// handed the device its APNs token, which can take a few seconds after the permission
  /// prompt. Without waiting, getToken() throws / returns null and the iPhone never
  /// receives a push.
  Future<void> _waitForApnsToken() async {
    if (!Platform.isIOS) return;
    for (var i = 0; i < 20; i++) {
      try {
        final apns = await FirebaseMessaging.instance.getAPNSToken();
        if (apns != null) return;
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 500));
    }
    if (kDebugMode) debugPrint('[Push] APNs token still not available after 10s');
  }

  /// FCM token that never throws (null when it cannot be fetched yet).
  Future<String?> _safeFcmToken() async {
    await _waitForApnsToken();
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final t = await FirebaseMessaging.instance.getToken();
        if (t != null && t.isNotEmpty) return t;
      } catch (e) {
        if (kDebugMode) debugPrint('[Push] getToken attempt ${attempt + 1} failed: $e');
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    return null;
  }


  // ── Keep the push token fresh for long-lived logins ─────────────────────
  // A session can stay signed in for weeks while Firebase rotates / invalidates the device token, and
  // onTokenRefresh only fires while the app process is alive. So on every app start and every return to the
  // app we compare the real token with the one the server has, re-send it when it changed (or every 12 h),
  // and regenerate it from scratch (deleteToken -> getToken) once a week - the same effect as a re-login.
  static const _kSyncMs = 'fcm_last_sync_ms';
  static const _kSyncToken = 'fcm_last_synced_token';
  static const _kRotateMs = 'fcm_last_rotate_ms';
  bool _tokenSyncRunning = false;

  Future<void> syncTokenOnResume({bool forceRotate = false}) async {
    if (_tokenSyncRunning || AppSession.instance.userId == null) return;
    _tokenSyncRunning = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;

      final lastRotate = prefs.getInt(_kRotateMs) ?? 0;
      if (forceRotate || now - lastRotate > const Duration(days: 7).inMilliseconds) {
        try {
          await FirebaseMessaging.instance.deleteToken(); // next getToken() issues a brand-new one
          
          await prefs.setInt(_kRotateMs, now);
        } catch (e) {
          if (kDebugMode) debugPrint('[Push] could not regenerate the token: $e');
        }
      }

      final token = await _safeFcmToken();
      if (token == null || token.isEmpty) return;

      final lastToken = prefs.getString(_kSyncToken);
      final lastSync = prefs.getInt(_kSyncMs) ?? 0;
      final changed = token != lastToken;
      final stale = now - lastSync > const Duration(hours: 12).inMilliseconds;
      if (!changed && !stale) return;

      final ok = await _sendTokenEverywhere(token);
      if (ok) {
        await prefs.setString(_kSyncToken, token);
        await prefs.setInt(_kSyncMs, now);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] token sync failed: $e');
    } finally {
      _tokenSyncRunning = false;
    }
  }

  Future<bool> _sendTokenEverywhere(String token) async {
    var ok = false;
    try {
      await ServiceLocator.userService.updateFcmToken(token);
      ok = true;
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] failed to send token to backend: $e');
    }
    await _saveTokenToFirestore(token);
    return ok;
  }

  /// Saves token.
  Future<void> _saveToken([String? token]) async {
    final fcmToken = token ?? await _safeFcmToken();
    if (fcmToken == null) return;
    await Future.wait([
      _saveTokenToFirestore(fcmToken),
      _saveTokenToBackend(fcmToken),
    ]);
  }

  /// Saves token to firestore.
  Future<void> _saveTokenToFirestore([String? token]) async {
    final userId = AppSession.instance.userId;
    if (userId == null) return;
    try {
      final fcmToken = token ?? await _safeFcmToken();
      if (fcmToken == null) return;
      await _firestore.collection('fcm_tokens').doc(userId.toString()).set({
        'userId': userId,
        'fcmToken': fcmToken,
        'platform': Platform.isIOS ? 'ios' : 'android',
        'isActive': true,
      }, SetOptions(merge: true));
      if (kDebugMode) debugPrint('[Push] token saved to fcm_tokens/$userId');
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] failed to save token to Firestore: $e');
    }
  }

  /// Saves token to backend.
  /// API: userService.updateFcmToken
  Future<void> _saveTokenToBackend(String fcmToken) async {
    if (AppSession.instance.userId == null) return;
    try {
      await ServiceLocator.userService.updateFcmToken(fcmToken);
      if (kDebugMode) debugPrint('[Push] token sent to backend via profile update');
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] failed to send token via profile update: $e');
    }
  }

  /// Prints token for testing — switched off (commented out) so the FCM token no longer shows in the log.
  Future<void> _printTokenForTesting() async {
    // if (!kDebugMode) return;
    // try {
    //   final token = await FirebaseMessaging.instance.getToken();
    //   debugPrint('=================== FCM TOKEN ===================');
    //   debugPrint(token);
    //   debugPrint('==================================================');
    // } catch (e) {
    //   debugPrint('[Push] failed to fetch FCM token for testing: $e');
    // }
  }

  /// Subscribes to to own topic.
  Future<void> _subscribeToOwnTopic() async {
    final userId = AppSession.instance.userId;
    if (userId == null) return;
    final topic = 'user_$userId';
    try {
      await _waitForApnsToken();
      await FirebaseMessaging.instance.subscribeToTopic(topic);
      _subscribedTopic = topic;
      if (kDebugMode) debugPrint('[Push] subscribed to topic: $topic');
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] failed to subscribe to topic $topic: $e');
    }
  }

  /// Listens to for firestore badge.
  void _listenForFirestoreBadge() {
    final userId = AppSession.instance.userId;
    if (userId == null) return;
    _badgeSub?.cancel();
    _badgeSub = _firestore
        .collection('users')
        .doc(userId.toString())
        .collection('notifications')
        .where('isRead', isEqualTo: false)
        .snapshots()
        .listen(
          (snapshot) {
        if (snapshot.docs.isNotEmpty) NotificationBadge.instance.markUnread();
      },
      onError: (e) {
        if (kDebugMode) debugPrint('[Push] Firestore badge listener error: $e');
      },
    );
  }

  /// Resets for logout.
  Future<void> resetForLogout() async {
    await _badgeSub?.cancel();
    _badgeSub = null;
    await _onMessageSub?.cancel();
    await _onOpenedSub?.cancel();
    await _onTokenRefreshSub?.cancel();
    _onMessageSub = _onOpenedSub = _onTokenRefreshSub = null;
    // Forget what was synced so the next login registers its token from scratch.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kSyncToken);
      await prefs.remove(_kSyncMs);
    } catch (_) {}

    final userId = AppSession.instance.userId;
    if (userId != null) {
      try {
        await _firestore
            .collection('fcm_tokens')
            .doc(userId.toString())
            .set({'isActive': false}, SetOptions(merge: true));
      } catch (e) {
        if (kDebugMode) debugPrint('[Push] failed to deactivate token doc: $e');
      }
    }

    final topic = _subscribedTopic;
    if (topic != null) {
      try {
        await FirebaseMessaging.instance.unsubscribeFromTopic(topic);
      } catch (e) {
        if (kDebugMode) debugPrint('[Push] failed to unsubscribe from $topic: $e');
      }
      _subscribedTopic = null;
    }
    _messagingInitialized = false;
  }

  /// Callback when foreground message happens.
  Future<void> _onForegroundMessage(RemoteMessage message) async {
    if (kDebugMode) {
      debugPrint('[Push] foreground message: ${message.messageId} | data=${message.data} | notification.title=${message.notification?.title} | notification.body=${message.notification?.body}');
    }

    NotificationBadge.instance.markUnread();

    final notification = message.notification;
    final title = notification?.title ?? message.data['title'] as String? ?? 'Sunndari';
    final body = notification?.body ?? message.data['message'] as String? ?? '';

    if (!Platform.isAndroid) {
      return;
    }

    await _localNotifications.show(
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _androidChannel.id,
          _androidChannel.name,
          channelDescription: _androidChannel.description,
          importance: Importance.max,
          priority: Priority.high,
          visibility: NotificationVisibility.public,
        ),
      ),
      payload: jsonEncode(message.data),
    );
  }

  /// Handles tap payload.
  void _handleTapPayload(String? payload) {
    if (payload == null || payload.isEmpty) return;
    try {
      final data = jsonDecode(payload) as Map<String, dynamic>;
      _navigateFor(data.map((k, v) => MapEntry(k, v?.toString())));
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] bad tap payload: $payload ($e)');
    }
  }

  /// Shows help center reply.
  Future<void> showHelpCenterReply(String body) async {
    await initLocalNotifications();
    await _localNotifications.show(
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'Support Replied',
      body.isEmpty ? 'You Have A New Message From Support.' : body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _androidChannel.id,
          _androidChannel.name,
          channelDescription: _androidChannel.description,
          importance: Importance.max,
          priority: Priority.high,
          visibility: NotificationVisibility.public,
        ),
      ),
      payload: jsonEncode({'type': 'help_center'}),
    );
  }

  /// Navigates to for.
  void _navigateFor(Map<String, dynamic> data) {
    final nav = navigatorKey.currentState;
    if (nav == null) return;

    if (kDebugMode) debugPrint('[Push] tap payload: $data');

    final type = (data['type'] ?? data['notification_type'] ?? data['notificationType'] ?? '')
        .toString()
        .toLowerCase();
    final bookingId = int.tryParse(
        '${data['booking_id'] ?? data['bookingId'] ?? data['booking'] ?? ''}');
    final notificationId = int.tryParse(
        '${data['notification_id'] ?? data['notificationId'] ?? data['id'] ?? ''}');

    if (type.contains('help')) {
      nav.push(MaterialPageRoute(builder: (_) => const HelpCenterScreen()));
      return;
    }

    // Admin approved this artist (server push `artist_approved`): refresh the profile and open the right screen -
    // the registration-fee payment if the fee is still due, otherwise the page builder / the app.
    // `role` is the receiver's role; ignore a push meant for the customer app.
    final role = (data['role'] ?? '').toString().toLowerCase();
    if (type == 'artist_approved' && (role.isEmpty || role == 'artist')) {
      unawaited(_openAfterApproval());
      return;
    }

    // Admin's "add this special service" notification → straight to the Add Service screen.
    // (Only this type; every other notification below keeps its old navigation.)
    if (isAddServiceNotificationType(type)) {
      nav.push(MaterialPageRoute(
        builder: (_) => AddServiceFromNotificationScreen(
          subCategoryId: int.tryParse(
              '${data['referenceId'] ?? data['reference_id'] ?? data['sub_category_id'] ?? data['subCategoryId'] ?? ''}'),
          serviceName: (data['service_name'] ?? data['serviceName'])?.toString(),
        ),
      ));
      return;
    }

    final looksLikeChat =
        type.contains('chat') || type.contains('message');
    final looksLikeBooking = type.contains('book');

    if (looksLikeChat && bookingId != null) {
      final senderName = (data['sender_name'] ??
          data['senderName'] ??
          data['customer_name'] ??
          data['customerName'] ??
          data['artist_name'] ??
          data['artistName'])
          ?.toString();
      nav.push(MaterialPageRoute(
        builder: (_) => ChatScreen(
          bookingId: bookingId,
          title: (senderName != null && senderName.trim().isNotEmpty) ? senderName.trim() : 'Chat',
        ),
      ));
      return;
    }

    if (looksLikeBooking && bookingId != null) {
      nav.push(MaterialPageRoute(builder: (_) => BookingDetailScreen(bookingId: bookingId)));
      return;
    }

    if (notificationId != null) {
      nav.push(MaterialPageRoute(builder: (_) => NotificationDetailScreen(notificationId: notificationId)));
      return;
    }

    if (bookingId != null) {
      nav.push(MaterialPageRoute(builder: (_) => BookingDetailScreen(bookingId: bookingId)));
    }
  }

  /// After `artist_approved`: re-read the profile and replace the screen stack with the correct next screen.
  Future<void> _openAfterApproval() async {
    try {
      final screen = await resolvePostAuthScreen();
      final nav = navigatorKey.currentState;
      if (nav == null) return;
      nav.pushAndRemoveUntil(MaterialPageRoute(builder: (_) => screen), (route) => false);
    } catch (e) {
      if (kDebugMode) debugPrint('[Push] could not open the screen after approval: $e');
    }
  }
}