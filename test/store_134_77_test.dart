// 1.3.4 (77): pre-ship review of 76 (MED-1, MED-2, LOW-3, strings) + UX review
// G4 (returned in the list), G8 (cancelled while picking), G11 (offline).
import 'dart:io';

import 'package:admin_fmart/core/api/api_client.dart';
import 'package:admin_fmart/core/services/connection_health.dart';
import 'package:admin_fmart/core/services/order_watcher.dart' show OpenOrderScreens;
import 'package:admin_fmart/core/services/returned_orders_sync.dart';
import 'package:admin_fmart/core/services/unreachable_alerts.dart';
import 'package:admin_fmart/core/storage/token_storage.dart';
import 'package:admin_fmart/core/widgets/offline_bar.dart';
import 'package:admin_fmart/features/delivery/presentation/delivery_section.dart';
import 'package:admin_fmart/features/orders/data/orders_repository.dart';
import 'package:admin_fmart/features/orders/models/canceled_while_picking.dart';
import 'package:admin_fmart/features/orders/models/order_models.dart';
import 'package:admin_fmart/features/orders/presentation/orders_list_page.dart'
    show ReturnedListCue, returnedListCueText;
import 'package:admin_fmart/features/orders/presentation/widgets/returned_to_store_card.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> orderJson(int id, String status,
        {String type = 'delivery', Map<String, dynamic>? returned}) =>
    {
      'id': id,
      'customer_id': 9,
      'status': status,
      'total_amount': '5000',
      'delivery_sum': '0',
      'store_id': 3,
      'store_name': 'F-Mart',
      'delivery_address': 'улица Фиркан, 12',
      'fulfillment_type': type,
      'customer_comment': '',
      'payment_method': 'card',
      'is_promo': false,
      if (returned != null) 'returned_to_store': returned,
    };

Map<String, dynamic> returnedBlock({bool noContact = true}) => {
      'at': '2026-11-30T09:45:00+05:00',
      'reason': noContact ? 'Нет связи с получателем' : null,
      'no_contact': noContact,
      'reminded': false,
      'can_switch_to_pickup': true,
    };

class FakeRepo extends OrdersRepository {
  FakeRepo()
      : super(
            api: ApiClient(
                baseUrl: 'http://localhost',
                tokenStorage: TokenStorage(),
                onUnauthorized: () {},
                health: ConnectionHealth()));

  List<Map<String, dynamic>> list = [];
  Map<int, Map<String, dynamic>> details = {};
  int listCalls = 0;
  int detailCalls = 0;
  bool failDetail = false;
  List<int>? askedStatusIds;

  @override
  Future<OrderStatusesResponse> getOrderStatuses() async => OrderStatusesResponse.fromJson({
        'items': [
          {'id': 11, 'status_name': 'paid'},
          {'id': 14, 'status_name': 'ready-for-delivery'},
          {'id': 15, 'status_name': 'delivering'},
        ]
      });

  @override
  Future<OrdersPage> getOrders({
    required int storeId,
    required int page,
    required int perPage,
    int? customerId,
    DateTime? dateFrom,
    DateTime? dateTo,
    List<int>? statusIds,
    String? paymentMethod,
    String? search,
  }) async {
    listCalls++;
    askedStatusIds = statusIds;
    return OrdersPage.fromJson({
      'pagination': {'page': 1, 'page_size': perPage, 'total': list.length, 'pages': 1},
      'items': list,
    });
  }

  @override
  Future<Order?> getOrderById({required int storeId, required int orderId}) async {
    detailCalls++;
    if (failDetail) throw DioException(requestOptions: RequestOptions(path: '/x'));
    final j = details[orderId];
    return j == null ? null : Order.fromJson(j);
  }
}

void main() {
  group('MED-1 estimating_failed is a finished claim', () {
    test('terminal, Russian label, a new courier may be called', () {
      expect(isTerminalYandexStatus('estimating_failed'), isTrue);
      expect(isTerminalYandexStatus('ESTIMATING_FAILED'), isTrue);
      expect(yandexStatusRu('estimating_failed'), 'Яндекс не смог рассчитать доставку');
      // still live
      expect(isTerminalYandexStatus('estimating'), isFalse);
      expect(isTerminalYandexStatus('return_arrived'), isFalse);
    });

    test('the order page names it after a new call', () {
      final src = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
      expect(src, contains("after.status.toLowerCase() == 'estimating_failed'"));
      expect(src, contains('Яндекс не смог рассчитать доставку. Попробуйте ещё раз через минуту.'));
    });
  });

  group('strings', () {
    test('no map point: who to call', () {
      expect(kNoMapAddressText, 'Нет адреса на карте. Позвоните Ильхану.');
      for (final f in [
        'lib/features/orders/presentation/order_details_page.dart',
        'lib/features/delivery/presentation/delivery_section.dart',
      ]) {
        expect(File(f).readAsStringSync(), isNot(contains('Нет координат для доставки/магазина')), reason: f);
      }
    });

    test('courier call errors: known refusals in plain words, unknown = one line', () {
      expect(courierCallErrorText('Заказ не оплачен. Курьера вызывать нельзя.'),
          'Заказ не оплачен. Курьера вызвать нельзя.');
      expect(courierCallErrorText('Заказ уже завершён. Курьер на него не вызывается.'),
          'Заказ уже завершён. Курьера вызвать нельзя.');
      expect(courierCallErrorText('Заказ возвращён полностью. Курьер на него не вызывается.'),
          'По заказу сделан полный возврат. Курьера вызвать нельзя.');
      expect(courierCallErrorText('Заказ отменён. Курьер на него не вызывается.'),
          'Заказ отменён. Курьера вызвать нельзя.');
      expect(courierCallErrorText('Заказ отложен. Сначала снимите его с ожидания, потом вызывайте курьера.'),
          'Заказ отложен. Сначала выпустите его, потом вызывайте курьера.');
      expect(courierCallErrorText('Нельзя вызвать курьера: заказ не готов к доставке'),
          'Заказ ещё не готов к доставке. Проверьте его статус.');
      for (final raw in [null, '', 'Не удалось создать заявку', 'Failed to create delivery claim', 'Ошибка подключения к delivery: [Errno -2]']) {
        expect(courierCallErrorText(raw), 'Не удалось вызвать курьера. Попробуйте ещё раз через минуту.', reason: '$raw');
      }
      final src = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
      expect(src, isNot(contains(r"'Не удалось вызвать курьера: ${after.message}'")));
    });

    test('alcohol: «не меньше 21 года»', () {
      final o = Order.fromJson({...orderJson(1, 'ready-for-delivery', type: 'pickup'), 'alcohol_class': 'strong'});
      final s = pickupHandoverStep(o)!;
      expect(s.confirmBody, contains('покупателю должно быть не меньше 21 года'));
      expect(s.hint, contains('покупателю должно быть не меньше 21 года'));
      expect(alcoholIdCheckText(), isNot(contains('есть 21 год')));
    });

    test('no dashes in the new copy', () {
      final lines = [
        kNoMapAddressText,
        kCourierCallFailedText,
        courierCallErrorText('Заказ отложен'),
        alcoholIdCheckText(),
        offlineBarText(DateTime(2026, 11, 30, 14, 32)),
        returnedBarText(1, noContact: true),
        returnedBarText(1, noContact: false),
        returnedListCueText(noContact: true),
        returnedListCueText(noContact: false),
        canceledWhilePickingText(5),
      ];
      for (final l in lines) {
        expect(l.contains('—') || l.contains('–') || l.contains(' - '), isFalse, reason: l);
      }
    });

    testWidgets('reminder line: 14 px bold', (t) async {
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ReturnedToStoreCard(
              info: const ReturnedToStore(
                  at: null, reason: null, noContact: true, reminded: true, canSwitchToPickup: false),
              customerPhone: null,
              busy: false,
              onRedeliver: () {},
              onSwitchToPickup: null,
              onCancel: null,
            ),
          ),
        ),
      ));
      final txt = t.widget<Text>(find.byKey(const ValueKey('returned-card-reminded')));
      expect(txt.style!.fontSize, 14);
      expect(txt.style!.fontWeight, FontWeight.w700);
    });
  });

  group('LOW-3 push tap during an alarm keeps the push text', () {
    test('click handler gets title and body and uses them', () {
      final svc = File('lib/core/services/onesignal_service.dart').readAsStringSync();
      expect(svc, contains('await onNotificationClick?.call(\n        data,\n        title: event.notification.title,'));
      final app = File('lib/app.dart').readAsStringSync();
      expect(app, contains('onNotificationClick = (data, {title, body}) async {'));
      expect(app, contains('quietStaffPushText(data, title: title, body: body, orderId: orderId)'));
      expect(app, isNot(contains('quietStaffPushText(data, orderId: orderId)')));
    });
  });

  group('MED-2 the bar from server state', () {
    late FakeRepo repo;
    late UnreachableAlerts alerts;
    late ValueNotifier<Map<int, bool>> target;
    late OpenOrderScreens open;
    late DateTime now;
    late ReturnedOrdersSync sync;

    setUp(() {
      repo = FakeRepo();
      alerts = UnreachableAlerts();
      target = ValueNotifier(const {});
      open = OpenOrderScreens();
      now = DateTime(2026, 11, 30, 10);
      sync = ReturnedOrdersSync(
          repo: repo, alerts: alerts, target: target, openScreens: open, clock: () => now);
    });

    test('a returned order waiting for a decision shows on the bar and in the list', () async {
      repo.list = [
        orderJson(100573, 'delivering'),
        orderJson(100574, 'ready-for-delivery'),
        orderJson(100575, 'ready-for-delivery', type: 'pickup'),
      ];
      repo.details = {
        100573: orderJson(100573, 'delivering', returned: returnedBlock()),
        100574: orderJson(100574, 'ready-for-delivery'), // waits for a courier
      };
      await sync.sync(storeId: 3);
      expect(repo.askedStatusIds, [14, 15]);
      expect(repo.detailCalls, 2, reason: 'pickup orders are never read');
      expect(target.value, {100573: true});
      expect(alerts.value.single.orderId, 100573);
      expect(alerts.value.single.fromServer, isTrue);
      expect(alerts.value.single.text,
          'Клиент не ответил, заказ №100573 вернулся в магазин. Позвоните клиенту.');
    });

    test('a push text already up is not replaced; an open order gets no bar', () async {
      alerts.add(1, 'Клиент не отвечает. Заказ #1: курьер везёт заказ обратно');
      open.add(2);
      repo.list = [orderJson(1, 'ready-for-delivery'), orderJson(2, 'ready-for-delivery')];
      repo.details = {
        1: orderJson(1, 'ready-for-delivery', returned: returnedBlock()),
        2: orderJson(2, 'ready-for-delivery', returned: returnedBlock(noContact: false)),
      };
      await sync.sync(storeId: 3);
      expect(alerts.value.map((a) => a.text), ['Клиент не отвечает. Заказ #1: курьер везёт заказ обратно']);
      expect(target.value, {1: true, 2: false}, reason: 'the list cue still shows for the open one');
    });

    test('decision taken elsewhere: its server alert and cue go; a push alert for a courier still on his way stays', () async {
      repo.list = [orderJson(1, 'ready-for-delivery'), orderJson(2, 'delivering')];
      repo.details = {
        1: orderJson(1, 'ready-for-delivery', returned: returnedBlock()),
        2: orderJson(2, 'delivering'),
      };
      alerts.add(2, 'Клиент не отвечает'); // push: courier turning back, no block yet
      await sync.sync(storeId: 3);
      expect(alerts.value.map((a) => a.orderId).toSet(), {1, 2});
      // another iPad called a new courier for 1
      repo.details[1] = orderJson(1, 'ready-for-delivery');
      now = now.add(const Duration(minutes: 3));
      await sync.sync(storeId: 3);
      expect(target.value, isEmpty);
      expect(alerts.value.map((a) => a.orderId), [2]);
    });

    test('an order that left the statuses drops any alert, push or server', () async {
      alerts.add(7, 'Клиент не отвечает');
      repo.list = [];
      await sync.sync(storeId: 3);
      expect(alerts.value, isEmpty);
    });

    test('a failure keeps the bar and the cue as they are, and retries next time', () async {
      repo.list = [orderJson(1, 'ready-for-delivery')];
      repo.details = {1: orderJson(1, 'ready-for-delivery', returned: returnedBlock())};
      await sync.sync(storeId: 3);
      repo.failDetail = true;
      now = now.add(const Duration(minutes: 3));
      await sync.sync(storeId: 3);
      expect(target.value, {1: true});
      expect(alerts.value.single.orderId, 1);
      repo.failDetail = false;
      repo.details[1] = orderJson(1, 'ready-for-delivery');
      now = now.add(const Duration(seconds: 1));
      await sync.sync(storeId: 3);
      expect(target.value, isEmpty, reason: 'a failed pass does not start the 60 s gap');
    });

    test('critic MED-2: opened here = no server re-add for 15 min; a push still shows', () async {
      var t = DateTime(2026, 11, 30, 10);
      final q = UnreachableAlerts(clock: () => t);
      final s2 = ReturnedOrdersSync(repo: repo, alerts: q, target: target, openScreens: open, clock: () => now);
      repo.list = [orderJson(1, 'ready-for-delivery')];
      repo.details = {1: orderJson(1, 'ready-for-delivery', returned: returnedBlock())};
      await s2.sync(storeId: 3);
      expect(q.value.single.orderId, 1);
      q.dismiss(1); // the order screen opened
      t = t.add(const Duration(minutes: 5));
      now = now.add(const Duration(minutes: 5));
      await s2.sync(storeId: 3);
      expect(q.value, isEmpty);
      expect(target.value, {1: true}, reason: 'the list cue stays');
      q.add(1, 'Заказ ждёт решения'); // reminder push
      expect(q.value.single.text, 'Заказ ждёт решения');
      q.dismiss(1);
      t = t.add(const Duration(minutes: 16));
      now = now.add(const Duration(minutes: 16));
      await s2.sync(storeId: 3);
      expect(q.value.single.fromServer, isTrue);
    });

    test('at most once a minute unless forced', () async {
      repo.list = [];
      await sync.sync(storeId: 3);
      await sync.sync(storeId: 3);
      expect(repo.listCalls, 1);
      await sync.sync(storeId: 3, force: true);
      expect(repo.listCalls, 2);
      now = now.add(const Duration(seconds: 61));
      await sync.sync(storeId: 3);
      expect(repo.listCalls, 3);
    });

    test('older server or switch off (no key): nothing shows', () async {
      repo.list = [orderJson(1, 'ready-for-delivery')];
      repo.details = {1: orderJson(1, 'ready-for-delivery')};
      await sync.sync(storeId: 3);
      expect(target.value, isEmpty);
      expect(alerts.value, isEmpty);
    });

    test('reset (logout, store switch) clears the cue', () async {
      repo.list = [orderJson(1, 'ready-for-delivery')];
      repo.details = {1: orderJson(1, 'ready-for-delivery', returned: returnedBlock())};
      await sync.sync(storeId: 3);
      sync.reset();
      expect(target.value, isEmpty);
    });

    test('the order screen keeps the list cue in step', () {
      final t = ValueNotifier<Map<int, bool>>(const {});
      noteReturnedOrder(Order.fromJson(orderJson(1, 'ready-for-delivery', returned: returnedBlock())), target: t);
      expect(t.value, {1: true});
      noteReturnedOrder(Order.fromJson(orderJson(1, 'canceled', returned: returnedBlock())), target: t);
      expect(t.value, isEmpty);
    });

    test('wiring: login, resume, every 3 min, store switch and logout reset', () {
      final app = File('lib/app.dart').readAsStringSync();
      // critic LOW-2: picking a store restarts watcher + sync; leaving one drops its alerts
      expect(app, contains('child: BlocListener<StoreCubit, StoreState>('));
      expect(app, contains('if (authed && st.storeId != _watcherStoreId) {'));
      expect(app, contains('_startReturnedSync(storeId, force: true);'));
      expect(app, contains('_startReturnedSync(storeId);'));
      expect(app, contains('static const Duration _returnedEvery = Duration(minutes: 3);'));
      expect(app, contains('_returnedSync.reset();'));
      final page = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
      expect('noteReturnedOrder(fresh);'.allMatches(page).length, 3);
    });
  });

  group('G4 returned order in the list', () {
    testWidgets('red line, two wordings', (t) async {
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: ReturnedListCue(noContact: false))));
      expect(find.text('Курьер вернул заказ. Позвоните клиенту.'), findsOneWidget);
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: ReturnedListCue(noContact: true))));
      expect(find.text('Клиент не ответил, заказ вернулся. Позвоните клиенту.'), findsOneWidget);
    });

    test('list row reads the sync, only for delivery orders in the card statuses', () {
      final src = File('lib/features/orders/presentation/orders_list_page.dart').readAsStringSync();
      expect(src, contains('valueListenable: returnedOrders,'));
      expect(src, contains("o.fulfillmentType.toLowerCase().trim() != 'pickup' &&\n              kReturnedCardStatuses.contains("));
    });
  });

  group('G8 cancelled while picking', () {
    test('rule', () {
      for (final from in ['paid', 'processing', 'ready-for-delivery', 'partially-refunded', ' Processing ']) {
        expect(canceledWhilePicking(from, 'canceled'), isTrue, reason: from);
        expect(canceledWhilePicking(from, 'refunded'), isTrue, reason: from);
      }
      expect(canceledWhilePicking('delivering', 'canceled'), isFalse);
      expect(canceledWhilePicking('pending-payment', 'canceled'), isFalse);
      expect(canceledWhilePicking('processing', 'ready-for-delivery'), isFalse);
      expect(canceledWhilePickingText(100600),
          'Заказ №100600 отменён. Не собирайте его, верните товары на полку.');
    });

    test('every path that applies a fresh order checks it (critic MED-1); own cancel/refund never (LOW-1)', () {
      final page = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
      expect('final canceledNow = _g8(fresh);'.allMatches(page).length, 3);
      expect('_applyG8(canceledNow, fresh);'.allMatches(page).length, 3);
      expect('_ownTerminalAt = DateTime.now(); // 77 critic LOW-1'.allMatches(page).length, 2);
      // round 2: a refused cancel or refund clears the mark at once
      expect(page, contains("_ownTerminalAt = null; // 77 critic round 2: refused, nothing of ours to hide"));
      expect(page, contains("if (!res.success) _ownTerminalAt = null; // 77 critic round 2"));
      expect(page, contains("if (e.statusCode != null) _ownTerminalAt = null;"));
      expect(page, contains('_CanceledWhilePickingBanner(orderId: _order.id)'));
    });
  });

  group('G11 offline', () {
    test('two failures 15 s apart turn it on, one answer turns it off', () {
      final h = ConnectionHealth();
      final t0 = DateTime(2026, 11, 30, 14, 32);
      h.ok(t0);
      h.failed(t0.add(const Duration(seconds: 1)));
      h.failed(t0.add(const Duration(seconds: 2)));
      expect(h.value.offline, isFalse, reason: 'a burst of parallel calls is one blip');
      h.failed(t0.add(const Duration(seconds: 20)));
      expect(h.value.offline, isTrue);
      expect(h.value.lastOkAt, t0);
      expect(offlineBarText(h.value.lastOkAt),
          'Нет связи с сервером. Данные на 14:32. Проверьте интернет.');
      h.ok(t0.add(const Duration(seconds: 30)));
      expect(h.value.offline, isFalse);
      h.failed(t0.add(const Duration(seconds: 40)));
      expect(h.value.offline, isFalse, reason: 'the count starts again');
      h.reset();
      expect(offlineBarText(null), 'Нет связи с сервером. Проверьте интернет.');
    });

    test('critic LOW-3/LOW-4: unlock forgets old failures; a 5xx says the server, not the router', () {
      final h = ConnectionHealth();
      final t0 = DateTime(2026, 11, 30, 9, 59);
      h.ok(t0);
      h.failed(t0.add(const Duration(seconds: 5)));
      h.forgetFailures(); // resume
      h.failed(t0.add(const Duration(minutes: 30)));
      expect(h.value.offline, isFalse);
      h.failed(t0.add(const Duration(minutes: 31)), true);
      expect(h.value.offline, isTrue);
      expect(h.value.serverDown, isTrue);
      expect(offlineBarText(h.value.lastOkAt, serverDown: true),
          'Сервер не отвечает. Данные на 09:59. Подождите пару минут.');
      expect(File('lib/app.dart').readAsStringSync(), contains('connectionHealth.forgetFailures();'));
    });

    test('what counts as no link', () {
      final ro = RequestOptions(path: '/x');
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.connectionError)), isTrue);
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.receiveTimeout)), isTrue);
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.unknown)), isTrue);
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.cancel)), isFalse);
      Response r(int c) => Response(requestOptions: ro, statusCode: c);
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.badResponse, response: r(504))), isTrue);
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.badResponse, response: r(409))), isFalse);
      expect(isNoLinkError(DioException(requestOptions: ro, type: DioExceptionType.badResponse, response: r(500))), isFalse);
    });

    testWidgets('bar above every screen while offline', (t) async {
      final h = ConnectionHealth(minSpan: Duration.zero);
      await t.pumpWidget(MaterialApp(
        builder: (c, child) => OfflineBarFrame(health: h, child: child!),
        home: const Scaffold(body: Text('screen')),
      ));
      expect(find.byKey(const ValueKey('offline-bar')), findsNothing);
      h.failed();
      h.failed();
      await t.pump();
      expect(find.byKey(const ValueKey('offline-bar')), findsOneWidget);
      expect(find.text('Нет связи с сервером. Проверьте интернет.'), findsOneWidget);
      h.ok();
      await t.pump();
      expect(find.byKey(const ValueKey('offline-bar')), findsNothing);
      expect(find.text('screen'), findsOneWidget);
    });

    test('wiring: ApiClient reports, the frame wraps the app, logout resets', () {
      final api = File('lib/core/api/api_client.dart').readAsStringSync();
      expect(api, contains('onResponse: (resp, handler) {'));
      expect(api, contains('if (isNoLinkError(e)) {'));
      final app = File('lib/app.dart').readAsStringSync();
      expect(app, contains('builder: (context, child) => OfflineBarFrame(child: UnacceptedBarFrame('));
      expect(app, contains('connectionHealth.reset();'));
    });
  });
}
