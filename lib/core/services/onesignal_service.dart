import 'package:flutter/foundation.dart';
import 'package:onesignal_flutter/onesignal_flutter.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import 'staff_push.dart';

class OneSignalService {
  Future<void> init() async {
    // слушаем уведомления в foreground
    OneSignal.Notifications.addForegroundWillDisplayListener((event) async {
      // Telemetry — when staff report "no sound on foreground push", this
      // breadcrumb (visible in Sentry on the next captured event) tells us
      // whether the listener actually fired at all. If it never appears,
      // the push isn't reaching the SDK (likely a binding/subscription
      // issue on OneSignal's side); if it appears but staff still hear
      // nothing, the gap is between this callback and the sound path.
      debugPrint('[OneSignal] foreground push received — id=${event.notification.notificationId}');
      Sentry.addBreadcrumb(Breadcrumb(
        category: 'onesignal',
        level: SentryLevel.info,
        message: 'foreground push received',
        data: {
          'notification_id': event.notification.notificationId,
          'title': event.notification.title ?? '',
          'has_additional_data': event.notification.additionalData != null,
        },
      ));

      final data = event.notification.additionalData ?? <String, dynamic>{};

      // не блокируем показ — пусть покажется системно, если хочешь
      event.preventDefault();
      // 07.11 (contract B): a push that is not a new order is NOT shown by
      // iOS in the foreground. The system banner would play the staff push
      // sound (the siren file) for «Клиент подтвердил заказ»; the app shows
      // its own quiet banner instead.
      if (shouldDisplayForegroundPush(data)) event.notification.display();

      // Title and body ride along for the quiet banner (contract B): a push
      // that is not a new order shows the server's own text, no siren.
      await onForegroundNotification?.call(
        data,
        title: event.notification.title,
        body: event.notification.body,
      );
    });

    // Notification TAP (open) handler. Fires when staff tap a push while the
    // app is backgrounded OR killed — the normal case on a store iPad that's
    // rarely in the foreground at the exact moment a push lands. Without this,
    // tapping a new-order push only opened the app to the last screen and
    // never routed to the order, defeating push-driven fulfilment.
    OneSignal.Notifications.addClickListener((event) async {
      final data = event.notification.additionalData ?? <String, dynamic>{};
      debugPrint('[OneSignal] push tapped — id=${event.notification.notificationId}');
      Sentry.addBreadcrumb(Breadcrumb(
        category: 'onesignal',
        level: SentryLevel.info,
        message: 'push tapped',
        data: {
          'notification_id': event.notification.notificationId,
          'has_additional_data': event.notification.additionalData != null,
        },
      ));
      // 1.3.4 (77): title and body ride along, so a tap that lands in the
      // amber bar (alarm ringing) shows the push's own words.
      await onNotificationClick?.call(
        data,
        title: event.notification.title,
        body: event.notification.body,
      );
    });
  }

  Future<String> getUserIdSafe() async {
    try {
      // В разных версиях SDK может быть по-разному.
      // Наша задача: безопасно получить строку или пустую.
      final id = OneSignal.User.pushSubscription.id;
      return id ?? '';
    } catch (e, st) {
      // Prior debug session burned hours chasing silent push failures —
      // root cause was this catch swallowing an SDK exception. Report
      // so the next regression shows up in Sentry instead of as
      // "managers say push doesn't work."
      Sentry.addBreadcrumb(Breadcrumb(
        category: 'onesignal',
        level: SentryLevel.warning,
        message: 'getUserIdSafe failed: $e',
      ));
      Sentry.captureException(e, stackTrace: st);
      return '';
    }
  }

  Future<void> setStoreTag(int storeId) async {
    try {
      // morning_check: informational only. Tags are USER-level in
      // onesignal_flutter 5, so another device of the same user carries it
      // too and it cannot tell builds apart. The real gate for the
      // «Утренняя проверка» push (26.10) is server-side: ops morning_push.py
      // sends it only to app versions in MORNING_CHECK_APP_VERSIONS, so an
      // older build never gets a push it would ring a siren for.
      OneSignal.User.addTags({"store": storeId.toString(), "morning_check": "1"});
    } catch (e, st) {
      Sentry.addBreadcrumb(Breadcrumb(
        category: 'onesignal',
        level: SentryLevel.warning,
        message: 'setStoreTag($storeId) failed: $e',
      ));
      Sentry.captureException(e, stackTrace: st);
    }
  }

  int? tryExtractOrderId(Map<String, dynamic> data) {
    final raw = data['order_id'] ?? data['orderId'] ?? data['id'];
    if (raw is int) return raw;
    if (raw is String) return int.tryParse(raw);
    return null;
  }

  Future<void> Function(
    Map<String, dynamic> data, {
    String? title,
    String? body,
  })? onForegroundNotification;
  Future<void> Function(
    Map<String, dynamic> data, {
    String? title,
    String? body,
  })? onNotificationClick;
}
