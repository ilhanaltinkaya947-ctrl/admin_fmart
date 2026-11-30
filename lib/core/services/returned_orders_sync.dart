import 'package:flutter/foundation.dart';

import '../../features/orders/data/orders_repository.dart';
import '../../features/orders/models/order_models.dart';
import 'order_watcher.dart' show OpenOrderScreens, openOrderScreens;
import 'unreachable_alerts.dart';

/// 1.3.4 (77), pre-ship review MED-2 + UX review G4.
///
/// The amber «Клиент не отвечает» bar used to come ONLY from a push that
/// arrived while the app was open. A locked iPad, a push that never reached
/// the device (about a third of service pushes fail), or an app restart, and
/// nothing on screen said an order was back in the store waiting for a call.
///
/// The server already knows: order-service puts `returned_to_store` on the
/// admin order (GET /admin/orders/{id}) for a DELIVERY order whose courier
/// brought it back and that no new courier is on yet. The list endpoint does
/// not carry it, so this reads the list of the store's «Готов к доставке» and
/// «Доставляется» delivery orders, then each one's detail. No server change.
///
/// Runs on login, on every resume, and every few minutes while the app is in
/// front (App), never more often than [minGap]. Any failure leaves the bar and
/// the list cue as they were: never clears on a guess.

/// Orders waiting for a decision: order id -> the server's `no_contact`.
/// Drives the list row cue «Курьер вернул заказ. Позвоните клиенту.».
final ValueNotifier<Map<int, bool>> returnedOrders = ValueNotifier(const {});

/// The bar line for an order found by the sync (no push text to reuse).
String returnedBarText(int orderId, {required bool noContact}) => noContact
    ? 'Клиент не ответил, заказ №$orderId вернулся в магазин. Позвоните клиенту.'
    : 'Курьер вернул заказ №$orderId в магазин. Позвоните клиенту.';

/// Whether [o] is a returned order waiting for a decision (the card's rule).
bool isWaitingReturned(Order o) =>
    o.fulfillmentType.toLowerCase().trim() != 'pickup' &&
    showReturnedCard(o.status, o.returnedToStore);

class ReturnedOrdersSync {
  ReturnedOrdersSync({
    required this.repo,
    UnreachableAlerts? alerts,
    ValueNotifier<Map<int, bool>>? target,
    OpenOrderScreens? openScreens,
    this.minGap = const Duration(seconds: 60),
    this.maxDetails = 20,
    DateTime Function()? clock,
  })  : alerts = alerts ?? unreachableAlerts,
        target = target ?? returnedOrders,
        openScreens = openScreens ?? openOrderScreens,
        _now = clock ?? DateTime.now;

  final OrdersRepository repo;
  final UnreachableAlerts alerts;
  final ValueNotifier<Map<int, bool>> target;
  final OpenOrderScreens openScreens;
  final Duration minGap;
  final int maxDetails;
  final DateTime Function() _now;

  static const int _perPage = 50;

  Map<String, int>? _statusIds;
  DateTime? _lastRun;
  bool _running = false;
  // Bumped by reset(): a sync in flight at logout / store switch must not
  // paint the next user's (or store's) screen.
  int _generation = 0;

  /// One pass. [force] ignores [minGap] (login, store chosen).
  Future<void> sync({required int storeId, bool force = false}) async {
    if (_running) return;
    final now = _now();
    if (!force && _lastRun != null && now.difference(_lastRun!) < minGap) return;
    _running = true;
    _lastRun = now;
    final gen = _generation;
    try {
      final ids = _statusIds ??= await _loadStatusIds();
      final ready = ids['ready-for-delivery'];
      final delivering = ids['delivering'];
      if (ready == null || delivering == null) {
        _statusIds = null; // try the lookup again next time
        return;
      }
      final page = await repo.getOrders(
        storeId: storeId,
        page: 1,
        perPage: _perPage,
        statusIds: [ready, delivering],
      );
      if (gen != _generation) return;
      final inList = {for (final o in page.items) o.id};
      final candidates = [
        for (final o in page.items)
          if (o.storeId == storeId &&
              o.fulfillmentType.toLowerCase().trim() != 'pickup' &&
              kReturnedCardStatuses.contains(o.status.toLowerCase().trim()))
            o.id,
      ];
      final checked = candidates.take(maxDetails).toList();
      final found = <int, bool>{};
      final left = <int>{};
      for (final id in checked) {
        final o = await repo.getOrderById(storeId: storeId, orderId: id);
        if (gen != _generation) return;
        if (o == null || !kReturnedCardStatuses.contains(o.status.toLowerCase().trim())) {
          left.add(id);
          continue;
        }
        if (isWaitingReturned(o)) found[o.id] = o.returnedToStore!.noContact;
      }
      // The whole picture only when the list fit in one page and every
      // candidate was read; otherwise merge, never drop what was not checked.
      final complete = page.items.length < _perPage && checked.length == candidates.length;
      final next = <int, bool>{
        if (!complete)
          for (final e in target.value.entries)
            if (!checked.contains(e.key) && !left.contains(e.key)) e.key: e.value,
        ...found,
      };
      if (complete) {
        // An alerted order not in «Готов к доставке» / «Доставляется» any more
        // (done, cancelled, picked up) has nothing left to call about.
        for (final a in alerts.value) {
          if (!inList.contains(a.orderId)) left.add(a.orderId);
        }
      }
      if (!mapEquals(next, target.value)) target.value = Map.unmodifiable(next);
      alerts.retainFromServer(
        noLongerWaiting: {for (final id in checked) if (!found.containsKey(id)) id},
        left: left,
      );
      for (final e in found.entries) {
        // The order on screen right now: the cashier is looking at the card.
        if (openScreens.contains(e.key)) continue;
        alerts.addFromServer(e.key, returnedBarText(e.key, noContact: e.value));
      }
    } catch (e) {
      // Offline or a server hiccup: keep what is on screen, retry next time.
      debugPrint('[ReturnedOrdersSync] failed: $e');
      _lastRun = null;
    } finally {
      _running = false;
    }
  }

  /// The order screen read [o] fresh: keep the list cue in step at once (a
  /// decision taken here, or a new courier, removes it without waiting).
  void noteOrder(Order o) => noteReturnedOrder(o, target: target);

  /// Logout or a store switch.
  void reset() {
    _generation++;
    _lastRun = null;
    _running = false;
    if (target.value.isNotEmpty) target.value = const {};
  }

  Future<Map<String, int>> _loadStatusIds() async {
    final res = await repo.getOrderStatuses();
    return {for (final s in res.items) s.statusName.toLowerCase().trim(): s.id};
  }
}

/// The order screen read [o] fresh: keep the list cue in step at once (a
/// decision taken there, or a new courier, removes it without waiting for
/// the next sync). Only the list cue: the bar is the sync's and the push's.
void noteReturnedOrder(Order o, {ValueNotifier<Map<int, bool>>? target}) {
  final t = target ?? returnedOrders;
  final has = t.value.containsKey(o.id);
  if (isWaitingReturned(o)) {
    final nc = o.returnedToStore!.noContact;
    if (!has || t.value[o.id] != nc) {
      t.value = Map.unmodifiable({...t.value, o.id: nc});
    }
  } else if (has) {
    t.value = Map.unmodifiable({...t.value}..remove(o.id));
  }
}
