// 1.3.3 (76): UX review G1, G2, G6, G10, G14.
import 'dart:io';

import 'package:admin_fmart/core/services/order_watcher.dart' show alarmShowing;
import 'package:admin_fmart/core/services/staff_push.dart';
import 'package:admin_fmart/core/services/unreachable_alerts.dart';
import 'package:admin_fmart/core/widgets/unreachable_bar.dart';
import 'package:admin_fmart/features/delivery/presentation/delivery_section.dart';
import 'package:admin_fmart/features/orders/models/order_models.dart';
import 'package:admin_fmart/features/orders/models/returned_to_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Order pickup(String status, {String? alcohol}) => Order.fromJson({
      'id': 4312,
      'customer_id': 9,
      'status': status,
      'total_amount': '12620',
      'delivery_sum': '0',
      'store_id': 3,
      'store_name': 'F-Mart',
      'delivery_address': 'улица Фиркан, 12',
      'fulfillment_type': 'pickup',
      'customer_comment': '',
      'payment_method': 'card',
      'is_promo': false,
      if (alcohol != null) 'alcohol_class': alcohol,
    });

void main() {
  group('G1 «Клиент не отвечает»', () {
    test('iOS presents it in the foreground; other quiet kinds stay quiet', () {
      expect(shouldDisplayForegroundPush({'kind': 'customer_unreachable'}), isTrue);
      expect(shouldDisplayForegroundPush({'kind': ' Customer_Unreachable '}), isTrue);
      expect(isNewOrderPush({'kind': 'customer_unreachable'}), isFalse,
          reason: 'never the siren / new order dialog');
      for (final k in ['customer_confirmed', 'status_changed', 'refund', 'order_modified', 'substitution']) {
        expect(shouldDisplayForegroundPush({'kind': k}), isFalse, reason: k);
      }
    });

    test('fallback text when the push carries no title or body', () {
      expect(quietStaffPushText({'kind': 'customer_unreachable'}, orderId: 7),
          'Клиент не отвечает, заказ №7. Позвоните клиенту');
    });

    test('queue: oldest first, repeat keeps its place, dismiss and clear', () {
      final q = UnreachableAlerts();
      q.add(1, 'a');
      q.add(2, 'b');
      q.add(1, 'a2');
      expect(q.value.map((a) => a.orderId), [1, 2]);
      expect(q.value.first.text, 'a2');
      expect(unreachableBarText(q.value), 'a2 (ещё заказов: 1)');
      q.dismiss(1);
      expect(unreachableBarText(q.value), 'b');
      q.clear();
      expect(q.value, isEmpty);
    });

    testWidgets('bar stays until opened, opens the oldest, hides behind an alarm', (t) async {
      final q = UnreachableAlerts();
      final opened = <int>[];
      await t.pumpWidget(MaterialApp(
        builder: (c, child) => UnreachableBarFrame(alerts: q, onOpen: opened.add, child: child!),
        home: const Scaffold(body: Text('screen')),
      ));
      expect(find.byKey(const ValueKey('unreachable-bar')), findsNothing);
      q.add(100573, 'Клиент не отвечает. Позвоните клиенту');
      await t.pump();
      expect(find.text('Клиент не отвечает. Позвоните клиенту'), findsOneWidget);
      await t.pump(const Duration(seconds: 30));
      expect(find.byKey(const ValueKey('unreachable-bar')), findsOneWidget,
          reason: 'not a 4 s toast any more');
      alarmShowing.value = true;
      await t.pump();
      expect(find.byKey(const ValueKey('unreachable-bar')), findsNothing);
      alarmShowing.value = false;
      await t.pump();
      await t.tap(find.byKey(const ValueKey('unreachable-bar')));
      expect(opened, [100573]);
      q.dismiss(100573);
      await t.pump();
      expect(find.byKey(const ValueKey('unreachable-bar')), findsNothing);
      expect(find.text('screen'), findsOneWidget);
    });

    test('wiring: app adds, order screen dismisses, logout clears', () {
      final app = File('lib/app.dart').readAsStringSync();
      expect(app, contains('isCustomerUnreachablePush(data)'));
      expect(app, contains('UnreachableBarFrame('));
      expect(app, contains('unreachableAlerts.clear();'));
      // critic MED-1: the banner tap never opens a second copy or over an alarm
      expect(app, contains('if (isCustomerUnreachablePush(data)) {\n        if (openOrderScreens.contains(orderId)) {'));
      expect(app, contains('if (alarmShowing.value) {'));
      expect(app, contains('if (!_openingIds.add(orderId)) {'));
      // critic LOW-1: a gone order drops its bar
      expect(app, contains('unreachableAlerts.dismiss(orderId);\n        _barMessage(\'Заказ №\$orderId не найден'));
      expect(File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync(),
          contains('unreachableAlerts.dismiss(widget.order.id);'));
    });
  });

  group('G2 return not closed', () {
    test('says what to do now, no «пару минут», no dash', () {
      final a = returnNotClosedText('Возврат в магазин', canSwitchToPickup: true);
      expect(a, contains('Заберите пакет'));
      expect(a, contains('«Обновить статус»'));
      expect(a, contains('«Перевести в самовывоз»'));
      expect(a, contains('«Отменить и вернуть деньги»'));
      final b = returnNotClosedText('Возврат в магазин', canSwitchToPickup: false);
      expect(b, isNot(contains('самовывоз')));
      for (final s in [a, b]) {
        expect(s.contains('пару минут'), isFalse);
        expect(s.contains('—') || s.contains(' - ') || s.contains('–'), isFalse);
      }
      expect(File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync(),
          isNot(contains('попробуйте через пару минут')));
    });
  });

  group('G6 alcohol ID check on «Выдать заказ»', () {
    test('alcohol order: 21, confirm names the check', () {
      for (final cls in ['weak', 'strong']) {
        final s = pickupHandoverStep(pickup('ready-for-delivery', alcohol: cls))!;
        expect(s.label, 'Выдать заказ');
        expect(s.confirmBody, contains('Проверьте документ: покупателю должно быть не меньше 21 года'));
        expect(s.confirmBody, contains('алкоголь не выдавайте'));
        expect(s.confirmBody, contains('Отменить это действие нельзя.'));
        expect(s.hint, contains('21'));
        expect(s.confirmAction, 'Документ проверен, выдать');
      }
      expect(kAlcoholLegalAge, 21);
    });

    test('no alcohol: unchanged', () {
      final s = pickupHandoverStep(pickup('ready-for-delivery'))!;
      expect(s.confirmBody,
          'Покупатель получит уведомление, что заказ выдан. Отменить это действие нельзя.');
      expect(s.hint, 'Сверьте имя и последние 4 цифры телефона выше.');
      expect(s.confirmAction, 'Выдать');
      // 1.3.8 (4b): «Заказ собран» asks about the bags; no alcohol text there.
      expect(pickupHandoverStep(pickup('processing', alcohol: 'strong'))!.confirmTitle,
          'Пакеты упакованы и стоят на выдаче?');
    });
  });

  group('G10 «Принять» only where a manual accept still works', () {
    test('ready_for_approval only', () {
      expect(claimNeedsManualAccept('ready_for_approval'), isTrue);
      expect(claimNeedsManualAccept('READY_FOR_APPROVAL'), isTrue);
      for (final s in ['new', 'estimating', 'accepted', 'performer_lookup', 'performer_found',
        'pickup_arrived', 'pickuped', 'delivery_arrived', 'returning', 'return_arrived',
        'delivered', 'cancelled', 'failed']) {
        expect(claimNeedsManualAccept(s), isFalse, reason: s);
      }
    });
  });

  group('G14 formal вы', () {
    test('no «Выбери статус», no «Проверь телефон»', () {
      final page = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
      final login = File('lib/features/auth/presentation/login_page.dart').readAsStringSync();
      expect(page, contains("'Выберите статус'"));
      expect(page.contains("'Выбери статус'"), isFalse);
      expect(login, contains('Проверьте телефон и пароль.'));
      expect(login.contains('Проверь телефон'), isFalse);
    });
  });
}
