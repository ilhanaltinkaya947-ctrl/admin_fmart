// Store app 1.3.8 (81): ready gate (4b), «Пакеты упакованы…», 409
// lines_not_picked, pick order by category, missing reason model (2a).
import 'package:admin_fmart/features/orders/data/orders_repository.dart';
import 'package:admin_fmart/features/orders/models/order_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'weight_page_harness.dart';

Map<String, dynamic> _line(int id, {bool picked = false, String? cat, int? catId, bool till = false}) => {
      'id': id,
      'product_id': 500 + id,
      'qty': 1,
      'price': '100.00',
      'total': '100.00',
      'product': {
        'name': 'Товар $id',
        'in_stock': true,
        if (cat != null) 'category_name': cat,
        if (catId != null) 'category_id': catId,
      },
      if (picked) 'picked_at': '2026-12-22T09:00:00Z',
      if (till) 'till_sold_recently': true,
    };

Map<String, dynamic> _order(List<Map<String, dynamic>> items,
        {String status = 'processing', String fulfillment = 'delivery', bool gate = false}) =>
    {
      ...weighedOrderJson(status: status, items: items),
      'fulfillment_type': fulfillment,
      'weight_settled': true,
      if (gate) 'ready_requires_picked': true,
    };

class _GateRepo extends FakeOrdersRepository {
  _GateRepo({required super.api, required super.detail});
  final List<String> statuses = [];
  OrdersApiException? statusError;
  int reads = 0;

  @override
  Future<Order?> getOrderById({required int storeId, required int orderId}) {
    reads++;
    return super.getOrderById(storeId: storeId, orderId: orderId);
  }

  @override
  Future<void> changeStatus({required int orderId, required String status, String reason = ''}) async {
    statuses.add(status);
    final e = statusError;
    if (e != null) throw e;
    detail['status'] = status;
  }
}

_GateRepo _repo(Map<String, dynamic> detail) {
  final base = fakeRepo(detail);
  return _GateRepo(api: base.api, detail: base.detail);
}

void main() {
  group('ready gate (pure)', () {
    test('unticked lines count only while processing', () {
      final o = Order.fromJson(_order([_line(1), _line(2, picked: true), _line(3)]));
      expect(unpickedLines(o), 2);
      expect(unpickedLines(Order.fromJson(_order([_line(1)], status: 'paid'))), 0);
      expect(unpickedLines(Order.fromJson(_order([_line(1)], status: 'ready-for-delivery'))), 0);
    });

    test('flag true: the reason names how many are left, only on the ready step', () {
      final o = Order.fromJson(_order([_line(1), _line(2, picked: true), _line(3)], gate: true));
      expect(o.readyRequiresPicked, isTrue);
      expect(readyGateReason(o, orderNextStep(o)), 'Отметьте все товары (осталось 2)');
      expect(readyProgressHint(o, orderNextStep(o)), isNull);
      final done = Order.fromJson(_order([_line(1, picked: true), _line(2, picked: true)], gate: true));
      expect(readyGateReason(done, orderNextStep(done)), isNull);
      final pickup = Order.fromJson(_order([_line(1)], fulfillment: 'pickup', gate: true));
      expect(readyGateReason(pickup, orderNextStep(pickup)), 'Отметьте все товары (осталось 1)');
      final paid = Order.fromJson(_order([_line(1)], status: 'paid', gate: true));
      expect(readyGateReason(paid, orderNextStep(paid)), isNull); // «Принять заказ»
    });

    test('flag absent (or not true): no block, a progress hint only', () {
      final o = Order.fromJson(_order([_line(1), _line(2, picked: true), _line(3)]));
      expect(o.readyRequiresPicked, isFalse);
      expect(readyGateReason(o, orderNextStep(o)), isNull);
      expect(readyProgressHint(o, orderNextStep(o)), 'Отмечено 1 из 3');
      final odd = Order.fromJson({..._order([_line(1)]), 'ready_requires_picked': 'true'});
      expect(odd.readyRequiresPicked, isFalse);
      final done = Order.fromJson(_order([_line(1, picked: true)]));
      expect(readyProgressHint(done, orderNextStep(done)), isNull);
      expect(o.copyWith(status: 'processing').readyRequiresPicked, isFalse);
      final g = Order.fromJson(_order([_line(1)], gate: true));
      expect(g.copyWith(status: 'processing').readyRequiresPicked, isTrue);
    });

    test('both ready steps ask «Пакеты упакованы и стоят на выдаче?»', () {
      for (final f in ['delivery', 'pickup']) {
        final s = orderNextStep(Order.fromJson(_order([_line(1)], fulfillment: f)))!;
        expect(s.confirmTitle, 'Пакеты упакованы и стоят на выдаче?');
        expect(s.confirmBody, isNot(contains('—')));
      }
    });

    test('409 code is read from the body', () {
      expect(apiErrorCode({'detail': 'Отметьте все товары', 'code': 'lines_not_picked'}), 'lines_not_picked');
      expect(apiErrorCode({'detail': {'code': 'lines_not_picked', 'message': 'x'}}), 'lines_not_picked');
      expect(apiErrorCode({'detail': 'x'}), isNull);
      expect(apiErrorCode('text'), isNull);
    });
  });

  group('pick order (pure)', () {
    List<int> ids(List<OrderItem> l) => [for (final i in l) i.id];

    test('no category anywhere: the server order unchanged', () {
      final o = Order.fromJson(_order([_line(3), _line(1), _line(2)]));
      expect(ids(pickOrder(o.items)), [3, 1, 2]);
    });

    test('by category, stable inside a category, no category last', () {
      final o = Order.fromJson(_order([
        _line(1, cat: 'Молочные'),
        _line(2),
        _line(3, cat: 'Бакалея'),
        _line(4, cat: 'Молочные'),
        _line(5, catId: 7),
        _line(6, cat: 'бакалея'),
      ]));
      expect(ids(pickOrder(o.items)), [3, 6, 1, 4, 5, 2]);
    });

    test('category parse is tolerant', () {
      final p = ProductInfo.fromJson({'name': 'x', 'category_id': '12', 'category_name': '  '});
      expect(p.categoryId, 12);
      expect(p.categoryName, isNull);
    });
  });

  group('missing reason (pure)', () {
    test('wire values', () {
      expect(MissingReason.shelfEmpty.wire, 'shelf_empty');
      expect(MissingReason.notFound.wire, 'not_found');
    });
    test('«Проверьте склад» only for «Не нашёл» on a till seller', () {
      final till = OrderItem.fromJson(_line(1, till: true));
      final plain = OrderItem.fromJson(_line(2));
      expect(till.tillSoldRecently, isTrue);
      expect(plain.tillSoldRecently, isFalse);
      expect(OrderItem.fromJson({..._line(3), 'till_sold_recently': 'yes'}).tillSoldRecently, isFalse);
      expect(shouldAskCheckElsewhere(MissingReason.notFound, till), isTrue);
      expect(shouldAskCheckElsewhere(MissingReason.shelfEmpty, till), isFalse);
      expect(shouldAskCheckElsewhere(MissingReason.notFound, plain), isFalse);
      expect(till.copyWith(qty: 2).tillSoldRecently, isTrue);
    });
  });

  group('on the order page', () {
    Finder readyButton() => find.ancestor(
          of: find.text('Заказ собран, вызвать курьера'),
          matching: find.byWidgetPredicate((w) => w is ElevatedButton),
        );

    testWidgets('flag true, unticked lines: button disabled with «осталось N»', (t) async {
      final repo = _repo(_order([_line(1), _line(2, picked: true)], gate: true));
      await pumpOrderPage(t, repo);
      expect(find.text('Отметьте все товары (осталось 1)'), findsOneWidget);
      expect(t.widget<ElevatedButton>(readyButton()).onPressed, isNull);
      await disposePage(t);
    });

    testWidgets('flag absent, unticked lines: NOT blocked, hint, bags question, courier', (t) async {
      final repo = _repo(_order([_line(1), _line(2, picked: true)]));
      await pumpOrderPage(t, repo);
      expect(find.byKey(const ValueKey('ready-gate-reason')), findsNothing);
      expect(find.textContaining('Отмечено 1 из 2'), findsOneWidget);
      expect(t.widget<ElevatedButton>(readyButton()).onPressed, isNotNull);
      await t.tap(readyButton());
      await settle(t);
      expect(find.text('Пакеты упакованы и стоят на выдаче?'), findsOneWidget);
      await t.tap(find.text('Да, вызвать курьера'));
      await settle(t);
      expect(repo.statuses, ['ready-for-delivery']);
      await t.pump(const Duration(seconds: 11));
      await disposePage(t);
    });

    testWidgets('flag true, all ticked: asks about the bags, then calls the courier', (t) async {
      final repo = _repo(_order([_line(1, picked: true), _line(2, picked: true)], gate: true));
      await pumpOrderPage(t, repo);
      expect(find.byKey(const ValueKey('ready-gate-reason')), findsNothing);
      final readsBefore = repo.reads;
      await t.tap(readyButton());
      await settle(t);
      expect(repo.reads, greaterThan(readsBefore)); // a fresh server read first
      expect(find.text('Пакеты упакованы и стоят на выдаче?'), findsOneWidget);
      await t.tap(find.text('Да, вызвать курьера'));
      await settle(t);
      expect(repo.statuses, ['ready-for-delivery']);
      await t.pump(const Duration(seconds: 11)); // the courier re-reads at 3 s and 10 s
      await disposePage(t);
    });

    testWidgets('flag true, the fresh read finds an unticked line: stops, says how many', (t) async {
      final repo = _repo(_order([_line(1, picked: true), _line(2, picked: true)], gate: true));
      await pumpOrderPage(t, repo);
      // Another iPad unticked line 2 since the last poll.
      ((repo.detail['items'] as List)[1] as Map).remove('picked_at');
      await t.tap(readyButton());
      await settle(t);
      expect(find.text('Пакеты упакованы и стоят на выдаче?'), findsNothing);
      expect(find.text('Отметьте все товары (осталось 1)'), findsWidgets);
      expect(repo.statuses, isEmpty);
      await disposePage(t);
    });

    testWidgets('server 409 lines_not_picked: its message, no retry, re-read', (t) async {
      final repo = _repo(_order([_line(1, picked: true)], gate: true))
        ..statusError = OrdersApiException('Отметьте все товары в заказе (осталось 1)',
            statusCode: 409, code: 'lines_not_picked');
      await pumpOrderPage(t, repo);
      await t.tap(readyButton());
      await settle(t);
      await t.tap(find.text('Да, вызвать курьера'));
      await settle(t);
      expect(find.text('Отметьте все товары в заказе (осталось 1)'), findsOneWidget);
      expect(find.text('Повторить'), findsNothing);
      expect(repo.statuses, ['ready-for-delivery']);
      await disposePage(t);
    });

    testWidgets('lines sorted by category with a section label; added block intact', (t) async {
      final repo = _repo(_order([
        _line(1, cat: 'Молочные'),
        {..._line(2, cat: 'Бакалея'), 'added_qty': 1},
        _line(3, cat: 'Молочные'),
      ]));
      await pumpOrderPage(t, repo);
      final y1 = t.getTopLeft(find.byKey(const ValueKey(1))).dy;
      final y2 = t.getTopLeft(find.byKey(const ValueKey(2))).dy;
      final y3 = t.getTopLeft(find.byKey(const ValueKey(3))).dy;
      expect(y2 < y1 && y1 < y3, isTrue);
      expect(find.text('Бакалея'), findsOneWidget);
      expect(find.text('Молочные'), findsOneWidget);
      expect(find.text('Добавлено клиентом'), findsOneWidget);
      await disposePage(t);
    });
  });
}
