// 29.11 (nr29) «Клиент не ответил» (order 100573): the server's
// `returned_to_store` block, the card, and «Отменить» on a delivering order
// whose courier brought the goods back.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:admin_fmart/features/orders/models/order_models.dart';
import 'package:admin_fmart/features/orders/presentation/widgets/returned_to_store_card.dart';

Map<String, dynamic> _block({bool pickup = true, bool reminded = false, bool noContact = true}) => {
      'at': '2026-11-29T04:45:32+00:00',
      'reason': 'Нет связи с получателем',
      'no_contact': noContact,
      'reminded': reminded,
      'can_switch_to_pickup': pickup,
    };

Widget _wrap(Widget w) => MaterialApp(home: Scaffold(body: SingleChildScrollView(child: w)));

void main() {
  group('parse', () {
    test('absent / malformed = no card', () {
      expect(ReturnedToStore.tryParse(null), isNull);
      expect(ReturnedToStore.tryParse('x'), isNull);
      final empty = ReturnedToStore.tryParse(<String, dynamic>{})!;
      expect(empty.reason, isNull);
      expect(empty.noContact, isFalse);
    });
    test('fields', () {
      final r = ReturnedToStore.tryParse(_block())!;
      expect(r.reason, 'Нет связи с получателем');
      expect(r.canSwitchToPickup, isTrue);
      expect(r.reminded, isFalse);
      expect(r.at, isNotNull);
      expect(ReturnedToStore.tryParse({..._block(), 'can_switch_to_pickup': 'yes'})!.canSwitchToPickup,
          isFalse, reason: 'only a real true offers pickup');
    });
  });

  group('rules', () {
    final r = ReturnedToStore.tryParse(_block())!;
    test('card only while ready or delivering', () {
      expect(showReturnedCard('ready-for-delivery', r), isTrue);
      expect(showReturnedCard('Delivering', r), isTrue);
      for (final s in ['canceled', 'refunded', 'completed', 'processing', 'partially-refunded']) {
        expect(showReturnedCard(s, r), isFalse, reason: s);
      }
      expect(showReturnedCard('ready-for-delivery', null), isFalse);
    });
    test('cancel on delivering only with the server block', () {
      expect(returnedAllowsCancel('delivering', r), isTrue);
      expect(returnedAllowsCancel('delivering', null), isFalse);
      expect(returnedAllowsCancel('ready-for-delivery', r), isFalse,
          reason: 'ready already allows cancel by the old rule');
    });
    test('time label', () {
      final now = DateTime(2026, 11, 29, 12);
      expect(returnedAtLabel(DateTime(2026, 11, 29, 9, 45), now: now), '09:45');
      expect(returnedAtLabel(DateTime(2026, 11, 28, 21, 5), now: now), '28.11 21:05');
      expect(returnedAtLabel(null), '');
    });
  });

  test('Order carries the block through copyWith', () {
    final src = File('lib/features/orders/models/order_models.dart').readAsStringSync();
    expect(src.contains("returnedToStore: ReturnedToStore.tryParse(j['returned_to_store'])"), isTrue);
    expect(src.contains('returnedToStore: returnedToStore,'), isTrue);
  });

  test('details page: cancel rule and card are wired to the server block', () {
    final src = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
    expect(src.contains('returnedAllowsCancel(_order.status, _order.returnedToStore)'), isTrue);
    expect(src.contains('ReturnedToStoreCard('), isTrue);
    // critic H1: the recall runs in the page on the cubit (the delivery
    // section may be off screen and not built), with the same finished-claim
    // gate as «Заново вызвать курьера», on a freshly read order (M3).
    expect(src.contains('if (st is DeliveryReady && !isTerminalYandexStatus(st.status)) {'), isTrue);
    expect(src.contains('''      await cubit.initByOrder(_order.id);
      if (!mounted) return;
      final st = cubit.state;'''), isTrue, reason: "critic H1': the claim is always re-read before the gate");
    expect(src.contains('if (_actionLoading || _handingOver || _saving || _recalling) return;'), isTrue);
    expect(src.contains('if (_isPickup || !_showReturnedCard) {'), isTrue);
    expect(src.contains('recallRequest'), isFalse);
    final ds = File('lib/features/delivery/presentation/delivery_section.dart').readAsStringSync();
    expect(ds.contains('final dto = buildCreateClaimRequest('), isTrue,
        reason: 'one claim builder for the section and the page');
  });

  group('card', () {
    testWidgets('three actions, phone, reason; taps reach the callbacks', (t) async {
      var redeliver = 0, pickup = 0, cancel = 0;
      await t.pumpWidget(_wrap(ReturnedToStoreCard(
        info: ReturnedToStore.tryParse(_block(reminded: true))!,
        customerPhone: '+77001234567',
        busy: false,
        onRedeliver: () => redeliver++,
        onSwitchToPickup: () => pickup++,
        onCancel: () => cancel++,
      )));
      expect(find.text('Клиент не ответил'), findsOneWidget);
      expect(find.textContaining('Нет связи с получателем'), findsOneWidget);
      expect(find.text('+77001234567'), findsOneWidget);
      expect(find.byKey(const ValueKey('returned-card-reminded')), findsOneWidget);
      await t.tap(find.text('Доставить повторно'));
      await t.tap(find.text('Перевести в самовывоз'));
      await t.tap(find.text('Отменить и вернуть деньги'));
      expect([redeliver, pickup, cancel], [1, 1, 1]);
    });

    testWidgets('a refusal or no reason never says «Клиент не ответил»', (t) async {
      await t.pumpWidget(_wrap(ReturnedToStoreCard(
        info: ReturnedToStore.tryParse({..._block(noContact: false), 'reason': null})!,
        customerPhone: null,
        busy: false,
        onRedeliver: () {},
        onSwitchToPickup: null,
        onCancel: null,
      )));
      expect(find.text('Клиент не ответил'), findsNothing);
      expect(find.text('Курьер вернул заказ'), findsOneWidget);
      expect(find.textContaining('Яндекс не указал причину'), findsOneWidget);
    });

    testWidgets('no pickup / cancel when not offered; busy disables', (t) async {
      var redeliver = 0;
      await t.pumpWidget(_wrap(ReturnedToStoreCard(
        info: ReturnedToStore.tryParse(_block(pickup: false))!,
        customerPhone: null,
        busy: true,
        onRedeliver: () => redeliver++,
        onSwitchToPickup: null,
        onCancel: null,
      )));
      expect(find.text('Перевести в самовывоз'), findsNothing);
      expect(find.text('Отменить и вернуть деньги'), findsNothing);
      await t.tap(find.text('Доставить повторно'));
      expect(redeliver, 0);
    });

    test('copy has no dashes', () {
      final src = File('lib/features/orders/presentation/widgets/returned_to_store_card.dart')
          .readAsStringSync();
      final strings = RegExp(r"'([^']*)'").allMatches(src).map((m) => m.group(1)!).toList();
      for (final s in strings) {
        expect(s.contains('—') || s.contains('–'), isFalse, reason: s);
      }
    });
  });
}


// A page-level recall test with the real section off screen needs the whole
// order page harness; the source checks above pin the wiring instead.
