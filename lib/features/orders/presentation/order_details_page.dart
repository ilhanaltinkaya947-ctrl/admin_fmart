import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../../../core/api/api_errors.dart';
import '../../../core/feature_flags.dart';
import '../../../core/format/address.dart';
import '../../../core/format/money.dart';
import '../../delivery/models/delivery_models.dart';
import '../data/orders_repository.dart';
import '../models/payment_method_label.dart';
import '../models/refundable.dart';
import '../models/refund_state.dart';
import 'missing_item_choice_banner.dart';
import 'substitution_sheets.dart';
import '_sub_tokens.dart';
import '../models/order_models.dart';
import 'added_by_customer.dart';
import 'missing_reason.dart';
import '../../stores/state/store_cubit.dart';
import '../../delivery/presentation/delivery_section.dart';
import 'weight_format.dart';
import 'widgets/order_item_card.dart';
import 'widgets/order_timeline_section.dart';
import '../../auth/state/auth_cubit.dart';
import '../models/refund_button.dart';
import '../models/refund_summary.dart';
import 'widgets/refund_summary_block.dart';
import 'widgets/returned_to_store_card.dart';
import '../models/cancel_reasons.dart';
import 'widgets/order_flag_chip.dart';
import '../../../core/services/order_watcher.dart' show unacceptedOrders;
import '../../../core/services/order_watcher.dart' show openOrderScreens;
import '../../../core/services/unreachable_alerts.dart' show unreachableAlerts;
import '../../../core/services/returned_orders_sync.dart' show noteReturnedOrder;
import '../models/canceled_while_picking.dart';
import '../../delivery/state/delivery_cubit.dart';

class OrderDetailsPage extends StatefulWidget {
  final Order order;
  const OrderDetailsPage({super.key, required this.order});

  @override
  State<OrderDetailsPage> createState() => _OrderDetailsPageState();
}

class _OrderDetailsPageState extends State<OrderDetailsPage>
    with WidgetsBindingObserver {
  late Order _order;

  final _reasonCtrl = TextEditingController();

  bool _saving = false;
  bool _actionLoading = false;
  bool _refundSheetOpen = false;
  // 1.3.1: the order is being re-read before the refund sheet opens.
  bool _refundSheetLoading = false;
  String? _error;

  List<OrderStatusDto> _statuses = [];
  bool _statusesLoading = false;
  String? _selectedStatus;

  CustomerInfo? _customer;
  bool _customerLoading = false;
  bool _customerLoadFailed = false;

  final Set<int> _itemBusy = <int>{};

  // Tracks which items have an in-flight mark-picked toggle so the
  // checkbox spins instead of double-firing on a second tap.
  final Set<int> _pickBusy = <int>{};

  // Lines with a «Проверьте наличие ▾» answer in flight (26.10).
  final Set<int> _stockBusy = <int>{};

  // ── Weight steps (part A) ─────────────────────────────────────────────
  //
  // Which weight lines have a PUT in flight, so the «Факт, г» field locks.
  final Set<int> _weightBusy = <int>{};

  // The server's refund estimate per line, keyed by item id, as it came back
  // on the weight PUT. Held here rather than on OrderItem because it is a
  // transient hint, not part of the order's stored state.
  final Map<int, double> _weightPreview = <int, double>{};

  // The last weight failure per line, so the reason stays visible beside the
  // field instead of scrolling away in a snackbar.
  final Map<int, String> _weightError = <int, String>{};

  // True while the settle POST is in flight: «Сборка завершена» moves money,
  // so it must not be double-tappable.
  bool _settleBusy = false;

  // What a completed settlement returned, to show once.
  WeightSettleResult? _settleResult;

  /// When a local mutation last COMMITTED.
  ///
  /// The busy-flag guards only cover a poll that returns while the write is
  /// still in flight. The common race is the other one: a GET issued a moment
  /// BEFORE the tap returns a moment AFTER the write committed, by which point
  /// every busy flag has already been cleared, so the guards wave through a
  /// pre-write snapshot. The picker watches the box they just ticked untick
  /// itself, and eight seconds later it heals.
  ///
  /// Any poll that STARTED before this stamp is stale by definition and must
  /// not be applied. Covers picks, quantity changes and item removal in one
  /// rule rather than one flag per action.
  DateTime? _lastLocalWriteAt;

  final _timelineKey = GlobalKey<OrderTimelineSectionState>();

  // Refund history — populated only when the order has ever been refunded.
  // Refetched after every refund the admin applies via _openRefundSheet.
  List<RefundHistoryEntry> _refunds = const [];
  bool _refundsLoading = false;

  // Contract C (07.11): after the manager taps a refund (or a cancel that
  // refunds), «Возврат в обработке» stays until the server reports on THAT
  // refund. The baseline is the refund_state_updated_at seen before the first
  // attempt of each refund key, so a retry of the same refund keeps it.
  bool _refundAwaiting = false;
  DateTime? _refundAwaitingSince;
  // True once this page has seen the server send refund_state. A refund
  // tapped during a short payment-service outage (field left out) still waits.
  bool _refundStateSeen = false;
  // The refund ledger must be re-read AFTER the tap before the wait may end:
  // its newest row is part of the baseline (see refundWaitBaseline).
  int _refundsLoadSeq = 0;
  int _refundWaitLedgerSeq = 0;
  bool _refundLedgerFresh = true;

  DateTime? get _refundBaselineNow => refundWaitBaseline(
        _refundAwaitingSince,
        _refunds.map((r) => r.createdAt),
      );
  final Map<String, DateTime?> _refundBaselines = {};

  /// Remember the server's refund timestamp before this refund's first
  /// attempt. Call BEFORE the network call.
  void _noteRefundBaseline(String key) =>
      _refundBaselines.putIfAbsent(key, () => _order.refundStateUpdatedAt);

  /// The server accepted a refund. Start waiting for the bank's answer. A
  /// no-op when the server does not send refund_state (today's behaviour).
  void _startRefundWait(String key) {
    _refundStateSeen |= _order.refundStateSupported;
    if (!_refundStateSeen) return;
    _refundLedgerFresh = false;
    _refundWaitLedgerSeq = _refundsLoadSeq + 1;
    _refundAwaiting = true;
    _refundAwaitingSince = _refundBaselines[key];
  }

  /// Stop waiting once the server gave a final word on the new refund.
  void _reconcileRefundWait() {
    if (!_refundAwaiting || !_refundLedgerFresh) return;
    if (refundWaitSettled(
      state: _order.refundState,
      updatedAt: _order.refundStateUpdatedAt,
      awaitingSince: _refundBaselineNow,
    )) {
      _refundAwaiting = false;
      _refundAwaitingSince = null;
    }
  }

  RefundStateView? get _refundStateView => _refundAwaiting &&
          !_refundLedgerFresh
      ? const RefundStateView(kRefundPendingText, RefundStateTone.pending)
      : refundStateViewAfterTap(
        state: _order.refundState,
        updatedAt: _order.refundStateUpdatedAt,
        awaiting: _refundAwaiting,
        awaitingSince: _refundBaselineNow,
      );

  // Live polling of the order while the detail page is open. Picks up
  // server-side status changes (courier flips to "delivering", payment
  // webhook resolves, etc.) so the admin doesn't see stale state and
  // call support thinking the order is stuck. Cancelled in dispose().
  Timer? _pollTimer;
  static const _pollInterval = Duration(seconds: 8);

  bool get _orderEverRefunded {
    final s = _order.status.toLowerCase();
    return s == 'refunded' || s == 'partially-refunded';
  }

  // Cancel makes sense pre-fulfillment only. Hide on terminal states +
  // post-pickup states (delivering, completed, refunded, canceled,
  // payment-failed). 'pending-payment' allows cancel (admin cancels
  // unpaid hold); 'paid'/'processing'/'ready-for-delivery' allow cancel.
  bool get _canCancel {
    return const {'pending-payment', 'paid', 'processing', 'ready-for-delivery'}
            .contains(_order.status.toLowerCase()) ||
        // 29.11 (nr29, order 100573): «Доставляется», but the server says the
        // courier brought the goods back. order-service accepts this cancel
        // (it refunds what is left); only the button was missing.
        returnedAllowsCancel(_order.status, _order.returnedToStore);
  }

  // 1.3.4 (77) G8: a poll saw the order cancelled while it was being picked.
  bool _canceledWhilePicking = false;
  // Critic LOW-1: this iPad started a cancel or a refund in the last 2 min; a
  // terminal status seen then is its own, never «отменён у вас за спиной».
  DateTime? _ownTerminalAt;

  /// One G8 rule for every path that applies a fresh order (critic MED-1:
  /// a quiet refetch that lands the cancel first would hide it from the poll).
  bool _g8(Order fresh) =>
      (_ownTerminalAt == null ||
          DateTime.now().difference(_ownTerminalAt!) > const Duration(minutes: 2)) &&
      fresh.status != _order.status &&
      canceledWhilePicking(_order.status, fresh.status);

  void _applyG8(bool canceledNow, Order fresh) {
    if (canceledNow) _canceledWhilePicking = true;
    if (fresh.status != _order.status &&
        !kCanceledStatuses.contains(fresh.status.trim().toLowerCase())) {
      _canceledWhilePicking = false;
    }
  }

  // 29.11 (nr29): «Клиент не ответил» card.
  bool _switchingPickup = false;
  bool _recalling = false;

  bool get _showReturnedCard =>
      !_isPickup && showReturnedCard(_order.status, _order.returnedToStore);

  /// «Доставить повторно» (nr29). Runs HERE, on the DeliveryCubit, not
  /// through the delivery section: that section sits far down a ListView and
  /// is not built while off screen (critic H1). Same gate as its own
  /// «Заново вызвать курьера»: no claim, or the last claim is finished.
  Future<void> _confirmRedeliver() async {
    if (_confirmOpen || _switchingPickup || _recalling || _actionLoading) return;
    _confirmOpen = true;
    final bool? ok;
    try {
      ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text('Доставить заказ №${_order.id} повторно?'),
          content: const Text(
              'Вызовем нового курьера Яндекса. Сначала позвоните клиенту и убедитесь, что он дома.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Назад')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Вызвать курьера')),
          ],
        ),
      );
    } finally {
      _confirmOpen = false;
    }
    if (ok != true || !mounted) return;
    setState(() => _recalling = true);
    final messenger = ScaffoldMessenger.of(context);
    void say(String m) => messenger.showSnackBar(SnackBar(content: Text(m)));
    try {
      // Another iPad may have switched it to pickup or cancelled it meanwhile
      // (critic M3): decide on a fresh order, not on the one the dialog showed.
      await _refetchOrderNow();
      if (!mounted) return;
      if (_isPickup || !_showReturnedCard) {
        say('Заказ уже изменили на другом устройстве. Проверьте его статус.');
        return;
      }
      final storeState = context.read<StoreCubit>().state;
      if (storeState is! StoreSelected) {
        say('Выберите магазин, потом вызовите курьера');
        return;
      }
      final phone = (_customer?.phone ?? '').trim();
      if (phone.isEmpty) {
        say('Нужен телефон клиента');
        return;
      }
      if (!hasClaimCoordinates(storeState.coordinates, _order.shippingLat, _order.shippingLng)) {
        say(kNoMapAddressText);
        return;
      }
      final cubit = context.read<DeliveryCubit>();
      bool ours(DeliveryState st) =>
          (st is DeliveryReady && st.orderId == _order.id) ||
          (st is DeliveryNoClaim && st.orderId == _order.id);
      // ALWAYS read this order's claim fresh (critic M1, M2, H1'): a cached
      // state with our id can still say return_arrived minutes after Yandex
      // moved to returned, and the gate below would refuse forever.
      await cubit.initByOrder(_order.id);
      if (!mounted) return;
      final st = cubit.state;
      if (!ours(st)) {
        say('Не удалось загрузить доставку. Проверьте соединение и попробуйте ещё раз.');
        return;
      }
      if (st is DeliveryReady && !isTerminalYandexStatus(st.status)) {
        // G2 (76): what to do now, long enough to read (10 s).
        messenger.showSnackBar(SnackBar(
          duration: const Duration(seconds: 10),
          content: Text(returnNotClosedText(
            yandexStatusRu(st.status),
            canSwitchToPickup: _order.returnedToStore?.canSwitchToPickup == true,
          )),
        ));
        return;
      }
      final dto = buildCreateClaimRequest(
        orderId: _order.id,
        storeId: _order.storeId,
        totalAmount: _parseMoney(_order.totalAmount),
        requestId: '${cubit.newRequestId()}',
        tariffCode: 'yandex_price',
        items: _order.items
            .map((it) => CargoItemDto(productId: it.productId, qty: it.qty))
            .toList(),
        storeCoordinates: storeState.coordinates,
        storeAddress: storeState.storeAddress,
        shippingLat: _order.shippingLat,
        shippingLng: _order.shippingLng,
        shippingAddress: cleanDeliveryAddress(_order.deliveryAddress),
        phone: phone,
        contactName: (_customer == null || _customer!.fullName == '—') ? null : _customer!.fullName,
      );
      await cubit.create(dto);
      if (!mounted) return;
      final after = cubit.state;
      if (after is DeliveryReady && !isTerminalYandexStatus(after.status)) {
        say('Новый курьер вызван');
      } else if (after is DeliveryReady && after.status.toLowerCase() == 'estimating_failed') {
        // 77: the new claim itself could not be priced.
        say('Яндекс не смог рассчитать доставку. Попробуйте ещё раз через минуту. '
            'Если снова не получится, позвоните Ильхану.');
      } else if (after is DeliveryError) {
        say(after.fromCreate ? courierCallErrorText(after.message) : kCourierCallFailedText);
      } else {
        say('Курьер не вызван. Нажмите «Обновить статус» в блоке Яндекс.Доставки.');
      }
    } finally {
      if (mounted) setState(() => _recalling = false);
    }
    await _refetchOrderNow();
  }

  Future<void> _switchToPickup() async {
    if (_confirmOpen || _switchingPickup || _recalling || _actionLoading) return;
    _confirmOpen = true;
    final bool? ok;
    try {
      ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text('Перевести заказ №${_order.id} в самовывоз?'),
          content: const Text(
              'Клиент заберёт заказ в магазине сам. Ему придёт уведомление, что заказ готов к выдаче. '
              'Деньги за доставку этим не возвращаются: если договорились вернуть, сделайте «Возврат».'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Назад')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Перевести')),
          ],
        ),
      );
    } finally {
      _confirmOpen = false;
    }
    if (ok != true || !mounted) return;
    setState(() => _switchingPickup = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await context.read<OrdersRepository>().switchToPickup(_order.id);
      // A poll that started before the POST must not bring the delivery view
      // back for 8 s (critic L2).
      _lastLocalWriteAt = DateTime.now();
      if (!mounted) return;
      messenger.showSnackBar(const SnackBar(content: Text('Заказ переведён в самовывоз')));
    } on OrdersApiException catch (e) {
      if (mounted) messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(
            const SnackBar(content: Text('Не удалось перевести заказ в самовывоз')));
      }
    } finally {
      if (mounted) setState(() => _switchingPickup = false);
    }
    await _refetchOrderNow();
  }

  // Refund needs money to refund: only after payment landed and before
  // fully refunded. partially-refunded still allows further refund up
  // to the remaining amount (backend will reject over-refund).
  //
  // A COMPLETED order is admin-only (Кирилл 2026-10-07: «закрыть доступы к
  // возвратам на закрытом заказе у сотрудников, оставить только у админов»).
  // This hides the button from managers; order-service enforces the same rule
  // with a 403, which is the gate that actually counts — a hidden button is
  // cosmetic, and the two must agree or a manager sees a control that fails.
  bool get _canRefund => canRefund(
        status: _order.status,
        isAdmin: _isAdmin,
        closed: _order.closed,
      );

  /// «Возврат» is hidden from THIS user only because the order is closed and
  /// closed-order refunds are the admin's (Кирилл 07.10). Then a muted line
  /// stands where the button was, so a manager on the phone with an upset
  /// customer knows whom to ask (UX review B10). Derived from the same
  /// canRefund rule, so the two can never disagree.
  bool get _refundIsAdminOnly =>
      !_canRefund &&
      canRefund(status: _order.status, isAdmin: true, closed: _order.closed);

  /// The signed-in user's role. Defaults to NOT admin, so a state we cannot
  /// read (still loading, unauthenticated) hides the restricted control rather
  /// than showing one that the server would refuse.
  bool get _isAdmin {
    final auth = context.read<AuthCubit>().state;
    return auth is Authenticated && auth.user.isAdmin;
  }

  /// Statuses in which order-service accepts «Сборка завершена»
  /// (`_WEIGHT_SETTLE_STATUSES`, order_service.py). Wider than the weighing
  /// window: a manager who moved the order on before settling must still be
  /// able to return the buffer.
  static const Set<String> _weightSettleStatuses = {
    'paid',
    'processing',
    'ready-for-delivery',
    'delivering',
    'completed',
    'partially-refunded',
  };

  bool get _inWeightSettleStatus =>
      _weightSettleStatuses.contains(_order.status.toLowerCase());

  /// The order was ever completed. Settling it is then ADMIN ONLY: the server
  /// answers a manager with 403 «Возврат по закрытому заказу доступен только
  /// администратору.»
  bool get _everCompleted =>
      _order.closed || _order.status.toLowerCase() == 'completed';

  /// Whether THIS user may press «Сборка завершена» now.
  bool get _mayPressSettle =>
      _inWeightSettleStatus && (!_everCompleted || _isAdmin);

  bool get _itemsEditable {
    final s = _order.status.toLowerCase();
    return s == 'paid' || s == 'processing';
  }

  // Dispatching / re-dispatching a Yandex courier makes no sense once the
  // order is money-dead — a canceled/refunded/payment-failed/timed-out order
  // has no delivery to make. Hide the create + "Заново вызвать курьера"
  // controls (a manager could otherwise pay for a courier to deliver a
  // canceled order). partially-refunded stays deliverable (remaining items).
  bool get _isPickup => _order.fulfillmentType == 'pickup';

  /// The one-tap handover step available right now, or null.
  /// Pure decision lives in order_models.dart so it can be tested without
  /// building this 2,000-line widget.
  // 1.3.0 S1: the next step for EVERY order (pickup keeps its own steps).
  PickupHandoverStep? get _pickupNextStep => orderNextStep(_order);

  bool get _deliveryUnavailable {
    // САМОВЫВОЗ has no courier by definition — the customer is coming to
    // collect. Showing "вызвать курьера" here would let a manager dispatch,
    // and pay for, a Yandex courier to deliver an order nobody asked to have
    // delivered. order-service already refuses to auto-dispatch a pickup
    // order; this closes the MANUAL path a human could still take.
    if (_isPickup) return true;

    return const {'canceled', 'refunded', 'payment-failed', 'payment-timeout'}
        .contains(_order.status.toLowerCase());
  }

  // In-flight cancel-substitution toggles, keyed by order_item id.
  final Set<int> _subBusy = <int>{};

  // True while the substitute picker sheet is open — pauses the 8s poll so
  // _order (and the price the sheet shows a refund against) can't shift out
  // from under the manager mid-compose.
  bool _substituteSheetOpen = false;

  /// Force-refetch the order now (after a substitution propose/cancel) so the
  /// item chips reflect the new state without waiting for the 8s poll.
  /// A server preview belongs to the reading it was computed for. When a
  /// reload brings a different `actual_g` for a line (another iPad weighed
  /// it), that preview is stale and is dropped, so the hint and the settle
  /// estimate fall back to the new reading (review M3).
  void _dropStalePreviews(Order fresh) {
    final before = {for (final it in _order.items) it.id: it.actualG};
    for (final it in fresh.items) {
      if (before.containsKey(it.id) && before[it.id] != it.actualG) {
        _weightPreview.remove(it.id);
      }
    }
  }

  Future<void> _refetchOrderNow() async {
    if (!mounted) return;
    try {
      final repo = context.read<OrdersRepository>();
      final fresh = await repo.getOrderById(
          storeId: _order.storeId, orderId: _order.id);
      if (fresh != null && mounted) {
        final canceledNow = _g8(fresh);
        setState(() {
          _applyG8(canceledNow, fresh);
          _dropStalePreviews(fresh);
          _order = fresh;
        });
        noteReturnedOrder(fresh); // 77: list cue in step
        if (canceledNow) HapticFeedback.heavyImpact();
      }
    } catch (_) {/* the 8s poll will catch up */}
  }

  /// [outOfStock]: opened from the line's «Нет в наличии» (26.10 dropdown),
  /// so a removal chosen inside the sheet is also an out-of-stock removal.
  Future<void> _openSubstitutePicker(OrderItem it, {bool outOfStock = false}) async {
    final repo = context.read<OrdersRepository>();
    _substituteSheetOpen = true;
    final outcome = await showSubstitutePickerSheet(
        context, repo: repo, order: _order, item: it);
    _substituteSheetOpen = false;
    if (!mounted) return;
    if (outcome == SubstituteSheetOutcome.proposed ||
        outcome == SubstituteSheetOutcome.applied) {
      final applied = outcome == SubstituteSheetOutcome.applied;
      await _refetchOrderNow();
      if (mounted) {
        // Branded confirmation — a green check-disc + white copy on ST.green,
        // consistent with the retoned studio (not the bare grey default).
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          backgroundColor: ST.green,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(ST.rMd)),
          content: Row(
            children: [
              const Icon(Icons.check_circle, color: Colors.white, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  applied
                      ? 'Замена применена — покупатель получит уведомление'
                      : 'Замена предложена — покупатель получит уведомление',
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ));
      }
    } else if (outcome == SubstituteSheetOutcome.removeItemRequested) {
      if (outOfStock) {
        await _removeOutOfStock(it);
      } else {
        await _removeItem(it);
      }
    }
  }

  Future<void> _cancelSubstitution(int subId, int itemId) async {
    if (_subBusy.contains(itemId)) return;
    // Retracting a live customer-facing proposal is irreversible — confirm.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Отменить замену?'),
        content: const Text(
            'Покупатель больше не увидит это предложение. Товар останется в заказе.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(c).pop(false),
              child: const Text('Назад')),
          TextButton(
              onPressed: () => Navigator.of(c).pop(true),
              child: const Text('Отменить замену')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _subBusy.add(itemId));
    try {
      final repo = context.read<OrdersRepository>();
      await repo.cancelSubstitution(orderId: _order.id, subId: subId);
      await _refetchOrderNow();
    } on OrdersApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Не удалось отменить замену')));
      }
    } finally {
      if (mounted) setState(() => _subBusy.remove(itemId));
    }
  }

  @override
  void initState() {
    super.initState();
    openOrderScreens.add(widget.order.id); // UX review L8
    unreachableAlerts.dismiss(widget.order.id); // G1 (76): opened = seen
    _order = widget.order;
    // Start with nothing selected — the order's CURRENT status is never a
    // valid transition target (the backend rejects self-loops), so the
    // admin must explicitly pick a real next status.
    _selectedStatus = null;
    _loadStatuses();
    _loadCustomer();
    if (_orderEverRefunded) _loadRefunds();
    WidgetsBinding.instance.addObserver(this);
    // Rebuild when feature flags land so the gated «Заменить» (substitution)
    // action appears as soon as the async /features fetch resolves, even if
    // this page was opened before it returned. Also keeps the action reactive
    // for the no-rebuild backend env flip that opens substitution to all
    // managers. (The button itself is gated inside substitution_sheets.dart;
    // rebuilding this page re-evaluates that child.)
    AdminFeatureFlags.instance.flags.addListener(_onFlagsChanged);
    _startPolling();
    // Fetch immediately, do not wait for the first tick.
    //
    // This page is seeded from a LIST row, and the list endpoint does not
    // populate substitutions: order-service `list_orders_for_store` calls
    // `order_to_dict` without them, so `hasOpenSubstitution` is FALSE on the
    // seed regardless of the truth. Until the first poll ~8s later, every
    // guard that reads it is a no-op — including the one that hides the
    // one-tap «Заказ собран», which has no confirmation dialog to slow the
    // manager down. A manager who proposes a replacement, goes back to the
    // list and taps straight back in can complete the order while the
    // customer is still being asked to accept a substitution.
    _pollOrder();
  }

  void _onFlagsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Background-firing every 8s while the iPad is locked drains
    // battery + cellular for no benefit (the operator can't see the
    // screen). Pause polling on background, resume + one-shot refresh
    // on foreground so the screen catches up instantly.
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _pollTimer?.cancel();
      _pollTimer = null;
    } else if (state == AppLifecycleState.resumed) {
      if (_pollTimer == null && mounted) {
        _startPolling();
        // Immediate catch-up so the operator doesn't stare at stale
        // state for up to 8s after unlocking.
        _pollOrder();
      }
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _pollOrder());
  }

  /// Re-fetch the order from the server and merge any server-truth
  /// fields. Best-effort: any failure is swallowed so a flaky network
  /// never breaks the UI. Skipped while the operator is mid-mutation
  /// (status save, cancel, refund, item edit) so we don't fight their
  /// in-flight change.
  Future<void> _pollOrder() async {
    if (!mounted) return;
    if (_saving || _actionLoading || _itemBusy.isNotEmpty || _pickBusy.isNotEmpty) return;
    // An optimistic stock answer: a GET served now can predate it.
    if (_stockBusy.isNotEmpty) return;
    // A weight PUT or a settle in flight: a GET served now can predate it and
    // would put the old reading back in the field (review M1).
    if (_weightBusy.isNotEmpty || _settleBusy) return;
    // _handingOver: a GET already in flight when the POST commits returns the
    // PRE-write snapshot, so `_order = fresh` rolls the status back seconds
    // after the green success toast and the button flips to its previous label.
    // The manager, reasonably, taps it again.
    //
    // NOT `_releasing`. That is the scheduled-order release flag, used by
    // DELIVERY orders, and adding it here would change the delivery path — the
    // one thing this work promised not to do. The same race exists there and is
    // pre-existing; it deserves its own change, not a silent ride-along.
    if (_handingOver) return;
    if (_switchingPickup || _recalling) return; // nr29 card action in flight
    if (_substituteSheetOpen) return; // don't shift _order under an open sheet
    // Same reason for the confirm dialog: it names the order and the action,
    // and `toStatus` was captured from the order as it was when the dialog
    // opened. Swapping _order underneath makes the dialog describe one thing
    // and do another.
    if (_confirmOpen) return;

    final storeState = context.read<StoreCubit>().state;
    if (storeState is! StoreSelected) return;

    try {
      final repo = context.read<OrdersRepository>();
      final pollStartedAt = DateTime.now();
      final fresh = await repo.getOrderById(
        storeId: storeState.storeId,
        orderId: _order.id,
      );
      if (fresh == null || !mounted) return;

      // Stale-response guard. See _lastLocalWriteAt: a write that committed
      // after this GET went out means this snapshot predates it, and applying
      // it would undo work the operator watched succeed.
      final lastWrite = _lastLocalWriteAt;
      if (lastWrite != null && lastWrite.isAfter(pollStartedAt)) return;
      // Re-checked AFTER the await, not only before it. The entry guard at the
      // top runs when this tick STARTS; a poll that was already sitting in this
      // GET when the manager tapped «Выдать» would otherwise apply its
      // pre-write snapshot on top of the optimistic update the manager just
      // watched succeed — rolling the badge back with the green toast still on
      // screen. Guarding entry alone does not close a race that spans an await.
      // The post-await guard must MIRROR the entry guard, not be a subset of
      // it. It previously checked only two of the five flags, so a GET that
      // outlived an item edit, a cancel or a refund stamped its pre-write
      // snapshot over the result: the manager watches a quantity drop 2 -> 1,
      // then watches it climb back to 2 a second later, and taps «−» again.
      //
      // This was survivable while the first poll landed at t=8s. Adding the
      // immediate fetch in initState put a guaranteed in-flight GET across the
      // most interaction-dense seconds of every page open, on the DELIVERY
      // path too — so the narrow guard had to be widened in the same change
      // that made it reachable.
      if (_handingOver ||
          _saving ||
          _actionLoading ||
          _itemBusy.isNotEmpty ||
          _pickBusy.isNotEmpty ||
          _stockBusy.isNotEmpty ||
          _weightBusy.isNotEmpty ||
          _settleBusy ||
          _switchingPickup ||
          _recalling ||
          _substituteSheetOpen ||
          _confirmOpen) {
        return;
      }

      final statusChanged = fresh.status != _order.status;
      // 77 G8: changed here = changed elsewhere (see canceled_while_picking.dart).
      final canceledNow = _g8(fresh);
      setState(() {
        _applyG8(canceledNow, fresh);
        _dropStalePreviews(fresh);
        _order = fresh;
        _refundStateSeen |= fresh.refundStateSupported;
        _reconcileRefundWait();
        if (statusChanged) {
          // The status changed under us (e.g. a consumer-driven transition
          // landed during a poll). If the operator's pending dropdown
          // selection is no longer a valid transition from the NEW status,
          // clear it — otherwise DropdownButtonFormField(value: …) holds a
          // value absent from its items and asserts/renders blank.
          final allowed = adminAllowedTransitionsFor(fresh);
          if (_selectedStatus != null && !allowed.contains(_selectedStatus)) {
            _selectedStatus = null;
          }
        }
      });
      noteReturnedOrder(fresh); // 77: list cue in step
      if (canceledNow) HapticFeedback.heavyImpact();
      // Waiting on a refund and the ledger was not re-read since the tap
      // (the load right after it was skipped or failed): read it now.
      if (_refundAwaiting && !_refundLedgerFresh) unawaited(_loadRefunds());
      if (statusChanged) {
        // Refresh the timeline so the new transition appears below. The
        // status badge at the top already reflects server truth.
        _timelineKey.currentState?.refresh();
      }
    } catch (_) {
      // Polling is best-effort. Operator can still pull-to-refresh
      // (badge) or back-out / re-enter to force a reload.
    }
  }

  /// One fresh GET of the order, applied like a poll tick (1.3.1: before the
  /// refund sheet opens and right after a refund, so refund_summary is
  /// current). Best effort: a failure keeps the order on screen as it was.
  Future<void> _refetchOrder({Duration? timeout}) async {
    final storeState = context.read<StoreCubit>().state;
    if (storeState is! StoreSelected) return;
    try {
      final repo = context.read<OrdersRepository>();
      var call = repo.getOrderById(
        storeId: storeState.storeId,
        orderId: _order.id,
      );
      if (timeout != null) call = call.timeout(timeout);
      final fresh = await call;
      if (fresh == null || !mounted) return;
      // Never under an edit in flight: same rule as the poll.
      if (_handingOver ||
          _saving ||
          _itemBusy.isNotEmpty ||
          _pickBusy.isNotEmpty ||
          _stockBusy.isNotEmpty ||
          _weightBusy.isNotEmpty ||
          _settleBusy ||
          _switchingPickup ||
          _recalling ||
          _substituteSheetOpen ||
          _confirmOpen) {
        return;
      }
      final canceledNow = _g8(fresh);
      setState(() {
        _applyG8(canceledNow, fresh);
        _dropStalePreviews(fresh);
        _order = fresh;
        _refundStateSeen |= fresh.refundStateSupported;
        _reconcileRefundWait();
        final allowed = adminAllowedTransitionsFor(fresh);
        if (_selectedStatus != null && !allowed.contains(_selectedStatus)) {
          _selectedStatus = null;
        }
      });
      noteReturnedOrder(fresh); // 77: list cue in step
      if (canceledNow) HapticFeedback.heavyImpact();
    } catch (_) {
      // Keep what is on screen.
    }
  }

  Future<void> _loadRefunds() async {
    if (_refundsLoading) return;
    final seq = ++_refundsLoadSeq;
    setState(() => _refundsLoading = true);
    try {
      final repo = context.read<OrdersRepository>();
      final list = await repo.getRefundHistory(orderId: _order.id);
      if (!mounted) return;
      setState(() {
        _refunds = list;
        // A load that STARTED after the refund went out holds its ledger row.
        if (seq >= _refundWaitLedgerSeq) _refundLedgerFresh = true;
        _reconcileRefundWait();
      });
    } catch (_) {
      // Non-blocking — admin can still issue another refund; we just
      // skip showing history if the GET fails.
    } finally {
      if (mounted) setState(() => _refundsLoading = false);
    }
  }

  @override
  void dispose() {
    openOrderScreens.remove(widget.order.id);
    WidgetsBinding.instance.removeObserver(this);
    AdminFeatureFlags.instance.flags.removeListener(_onFlagsChanged);
    _pollTimer?.cancel();
    _pollTimer = null;
    _reasonCtrl.dispose();
    super.dispose();
  }

  double _parseMoney(String v) => double.tryParse(v.replaceAll(',', '.')) ?? 0.0;

  /// Copy [value] to the clipboard and toast the operator. No-op + toast
  /// when the value is empty so a long-press on '—' doesn't silently
  /// "succeed" with empty clipboard contents.
  void _copyToClipboard(String value, {required String label}) {
    final v = value.trim();
    if (v.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$label пуст — нечего копировать')),
      );
      return;
    }
    Clipboard.setData(ClipboardData(text: v));
    HapticFeedback.selectionClick();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$label скопирован')),
    );
  }

  Future<void> _loadCustomer() async {
    final cid = _order.customerId;
    if (cid <= 0) return;

    setState(() {
      _customerLoading = true;
      _customerLoadFailed = false;
    });
    try {
      final repo = context.read<OrdersRepository>();
      final info = await repo.getCustomerInfo(customerId: cid);

      if (!mounted) return;
      setState(() => _customer = info);
    } catch (_) {
      if (mounted) setState(() => _customerLoadFailed = true);
    } finally {
      if (mounted) setState(() => _customerLoading = false);
    }
  }

  Future<void> _loadStatuses() async {
    setState(() {
      _statusesLoading = true;
      _error = null;
    });

    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.getOrderStatuses();
      // Slow-network back-nav: the manager can dispose this page during the
      // await (Shymkent 3G, 1-3s). Guard before setState — matches every other
      // post-await handler in this file; without it this throws
      // "setState after dispose" (Sentry noise). (audit 2026-07-27)
      if (!mounted) return;

      final items = [...res.items]..sort((a, b) => a.id.compareTo(b.id));

      setState(() {
        _statuses = items;
        // Don't force-select anything — the dropdown filters to valid
        // transitions from the current order status, and the admin
        // picks one explicitly. If the previously-picked target is no
        // longer valid (status changed under us), clear it.
        final allowed = adminAllowedTransitionsFor(_order);
        if (_selectedStatus != null &&
            !allowed.contains(_selectedStatus)) {
          _selectedStatus = null;
        }
      });
    } catch (_) {
      // Same slow-network back-nav guard as the success branch above — the
      // catch fires on a timeout/lost-response after the page is disposed;
      // without this it throws "setState after dispose". (audit 2026-07-27)
      if (!mounted) return;
      setState(() => _error = 'Не удалось загрузить список статусов');
    } finally {
      if (mounted) setState(() => _statusesLoading = false);
    }
  }


  bool _addedCheckBusy = false;

  /// 1.3.6: before «Собран». Decided on the SERVER's order (critic MED-1: an
  /// add-on applied since the last poll must not slip past), then asks while
  /// an added line is unticked. false = stop (asked «назад», a second tap
  /// while the first check runs, or the page left).
  ///
  /// 1.3.8 (4b) ready gate (only for `ready_requires_picked`), on the same fresh read: while any line is not
  /// ticked «Собрано» (removed / out-of-stock lines are gone, so they count as
  /// done) it stops with «Отметьте все товары (осталось N)». [askPacked]: the
  /// dropdown path also asks «Пакеты упакованы и стоят на выдаче?» (the big
  /// button asks it in its own confirmation).
  Future<bool> _addedLinesOk({bool askPacked = false}) async {
    if (_addedCheckBusy) return false;
    _addedCheckBusy = true;
    try {
      await _refetchOrder(timeout: const Duration(seconds: 3));
      if (!mounted) return false;
      final unpicked = _order.readyRequiresPicked ? unpickedLines(_order) : 0;
      if (unpicked > 0) {
        _showError(readyGateText(unpicked));
        return false;
      }
      if (addedUnpicked(_order.items).isNotEmpty) {
        _confirmOpen = true;
        try {
          if (!await confirmAddedBeforePacked(context, _order.items)) return false;
        } finally {
          _confirmOpen = false;
        }
        if (!mounted) return false;
      }
      if (!askPacked) return true;
      _confirmOpen = true;
      try {
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            key: const ValueKey('packed-dialog'),
            title: const Text(kPackedQuestion),
            content: Text('Заказ №${_order.id}.'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.of(c).pop(false),
                  child: const Text('Назад')),
              ElevatedButton(
                  onPressed: () => Navigator.of(c).pop(true),
                  child: const Text('Да, на выдаче')),
            ],
          ),
        );
        return ok == true;
      } finally {
        _confirmOpen = false;
      }
    } finally {
      _addedCheckBusy = false;
    }
  }

  /// 1.3.8 (4b): the server refused «Готов» because lines are not ticked
  /// (409 `lines_not_picked`). Not a failure to retry: show its own words and
  /// re-read the order so the ticks on screen are the server's.
  bool _handledLinesNotPicked(OrdersApiException e) {
    if (e.statusCode != 409 || e.code != kLinesNotPickedCode) return false;
    final msg = e.message.trim();
    _showError(msg.isNotEmpty ? msg : readyGateText(unpickedLines(_order)));
    unawaited(_refetchOrderNow());
    return true;
  }

  Future<void> _changeStatus() async {
    // Entry guard, not just a disabled button. A disabled button is a
    // rendering fact; this is the invariant. Re-entry here races a handover
    // and can fire two transitions from the same starting status.
    if (_saving || _handingOver) return;
    final status = (_selectedStatus ?? '').trim();
    if (status.isEmpty) {
      setState(() => _error = 'Выберите статус');
      return;
    }
    // 07.11 (HIGH-1): the dropdown offers only allowed moves, but the order
    // can change under it (poll, push). Check again against the CURRENT
    // status, so an unpaid order can never be sent to «Оплачен» from here.
    if (!isAdminTransitionAllowed(_order.status, status,
            fulfillmentType: _order.fulfillmentType) ||
        !adminAllowedTransitionsFor(_order).contains(status)) {
      setState(() {
        _selectedStatus = null;
        _error = 'Этот статус сейчас выбрать нельзя. Обновите экран.';
      });
      return;
    }

    // 1.3.6: lines the customer added and paid for, still unticked.
    if (status == 'ready-for-delivery' && !await _addedLinesOk(askPacked: true)) return;
    if (!mounted) return;

    setState(() {
      _saving = true;
      _error = null;
    });

    try {
      final repo = context.read<OrdersRepository>();
      await repo.changeStatus(
        orderId: _order.id,
        status: status, // отправляем код
        reason: _reasonCtrl.text.trim(),
      );

      if (!mounted) return;
      // API-first / pessimistic update: only mutate local state AFTER
      // the network call succeeded. If it failed we'd be in the catch
      // block below with the old _order.status still intact, so admin
      // sees the actual server state instead of a phantom new one.
      setState(() {
        _order = _order.copyWith(status: status);
        // The status we just applied is now the CURRENT status, so it's
        // no longer a valid transition target — clear the selection.
        _selectedStatus = null;
      });
      if (status != 'paid') _leftUnaccepted(_order.id);
      if (status == 'ready-for-delivery' && !_isPickup) _refreshCourierSoon();
      _timelineKey.currentState?.refresh();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Статус обновлён')),
      );
    } on OrdersApiException catch (e) {
      // Server-side reason surfaced via the typed exception — e.g.
      // "Address outside delivery zone" from the Yandex delivery proxy.
      // Show the actual message instead of swallowing it.
      if (!mounted) return;
      if (_handledLinesNotPicked(e)) return;
      _showErrorWithRetry(e.message, _changeStatus);
    } catch (_) {
      if (!mounted) return;
      _showErrorWithRetry('Не удалось обновить статус', _changeStatus);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // True while a pickup handover call is in flight. Separate from _saving and
  // _releasing so a laggy double-tap cannot fire two transitions, and so the
  // dropdown's own Save button does not spin when this one is working.
  bool _handingOver = false;

  /// True while a handover confirmation dialog is on screen, so the 8s poll
  /// cannot swap `_order` out from under a dialog the manager is reading.
  bool _confirmOpen = false;

  /// One-tap forward step for a самовывоз order.
  ///
  /// The dropdown can already do this. It takes three interactions to do it:
  /// open the dropdown, pick a status, press Сохранить — performed one-handed
  /// with a customer waiting at the counter. This is the most frequent action
  /// in the pickup flow, so it gets a button.
  ///
  /// Mirrors the «Выпустить заказ» pattern for scheduled orders, including the
  /// pessimistic update: local state changes only AFTER the server agrees, so a
  /// failure leaves the manager looking at real state rather than a phantom.
  /// ready-for-delivery is what books the Yandex courier, ASYNCHRONOUSLY (a
  /// queue message to delivery-service). Re-read the claim a little later so
  /// the section below shows the booked courier instead of «Заявка не создана»
  /// + «Создать заявку» — a second claim (critic HIGH-2).
  void _refreshCourierSoon() {
    for (final s in const [3, 10]) {
      Future<void>.delayed(Duration(seconds: s), () {
        if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
        final cubit = context.read<DeliveryCubit>();
        final st = cubit.state;
        // Only while the section still says «no claim» (or shows nothing): never
        // over a claim, a tariff choice or a form the manager is filling in
        // (critic round 2 MED).
        final noClaimHere = st is DeliveryNoClaim && st.orderId == _order.id;
        if (!noClaimHere && st is! DeliveryIdle) return;
        cubit.initByOrder(_order.id);
      });
    }
  }

  /// The order just left `paid`: drop it from the red bar now, not on the next
  /// 10 s poll (UX review L9).
  void _leftUnaccepted(int orderId) {
    final now = unacceptedOrders.value;
    if (now.any((o) => o.id == orderId)) {
      unacceptedOrders.value = List.unmodifiable(now.where((o) => o.id != orderId));
    }
  }

  Future<void> _pickupAdvance({
    required String toStatus,
    required String confirmTitle,
    required String confirmBody,
    required String confirmAction,
    required String successText,
  }) async {
    // _actionLoading too, so the guard is symmetric with the one now on
    // «Отменить» and «Возврат». A cancel or refund already in flight must
    // block the handover exactly as the handover blocks them, or the race
    // is simply closed from one side.
    if (_handingOver || _saving || _actionLoading) return;

    // 1.3.6: lines the customer added and paid for, still unticked.
    if (toStatus == 'ready-for-delivery' && !await _addedLinesOk()) return;
    if (!mounted) return;

    // Resolved BEFORE the confirm dialog: reading it after the await is a
    // use_build_context_synchronously violation, and the widget can be gone by
    // then. Same ordering _releaseOrder uses.
    final repo = context.read<OrdersRepository>();

    // Retry re-runs the FULL action, confirmation included. The earlier version
    // passed confirmTitle:'' so «Повторить» fired the terminal «Выдать» with no
    // dialog — and the case that surfaces the retry is a lost response, which
    // is exactly when the manager is least sure whether it already happened.
    // Captured so retry can tell whether the world moved on. The error snackbar
    // can sit on screen for minutes; by the time «Повторить» is tapped a poll,
    // or another manager, may have advanced the order. Replaying the original
    // toStatus then fires a transition that is no longer valid from the CURRENT
    // status — at best an opaque rejection, at worst a step backwards.
    final fromStatus = _order.status;
    Future<void> retry() {
      if (_order.status != fromStatus) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Статус заказа уже изменился. Обновите экран.'),
        ));
        return Future<void>.value();
      }
      return _pickupAdvance(
        toStatus: toStatus,
        confirmTitle: confirmTitle,
        confirmBody: confirmBody,
        confirmAction: confirmAction,
        successText: successText,
      );
    }

    if (confirmTitle.isNotEmpty) {
      // try/finally, not a bare set-then-clear: anything that throws between
      // the two leaves _confirmOpen stuck true, which silently disables the
      // order poll for the rest of the session. A flag gating a background
      // refresh fails invisibly — the screen just quietly stops updating.
      _confirmOpen = true;
      final bool? ok;
      try {
        ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(confirmTitle),
            content: Text(confirmBody),
            actions: [
              TextButton(
                  onPressed: () => Navigator.of(c).pop(false),
                  child: const Text('Отмена')),
              ElevatedButton(
                  onPressed: () => Navigator.of(c).pop(true),
                  child: Text(confirmAction)),
            ],
          ),
        );
      } finally {
        _confirmOpen = false;
      }
      if (ok != true) return;
    }
    if (!mounted) return;

    HapticFeedback.mediumImpact();
    setState(() {
      _handingOver = true;
      _error = null;
    });

    try {
      await repo.changeStatus(
        orderId: _order.id,
        status: toStatus,
        reason: '',
      );
      if (!mounted) return;
      setState(() {
        _order = _order.copyWith(status: toStatus);
        // The status just applied is now current, so it is no longer a valid
        // target. Same clear the dropdown path does.
        _selectedStatus = null;
      });
      if (toStatus != 'paid') _leftUnaccepted(_order.id);
      if (toStatus == 'ready-for-delivery' && !_isPickup) _refreshCourierSoon();
      _timelineKey.currentState?.refresh();
      // Branded green confirmation, NOT the plain «Статус обновлён» snackbar.
      // «Выдать» is irreversible and fires a push to the customer; a grey
      // one-liner is too weak a signal for that, and a manager who glances away
      // and does not register it taps again.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        backgroundColor: ST.green,
        behavior: SnackBarBehavior.floating,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(ST.rMd)),
        content: Row(
          children: [
            const Icon(Icons.check_circle, color: Colors.white, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(successText,
                  style: const TextStyle(color: Colors.white)),
            ),
          ],
        ),
      ));
    } on OrdersApiException catch (e, st) {
      if (mounted && _handledLinesNotPicked(e)) return;
      // Reported, not just shown. Before this the ONLY record of a handover
      // failure was whatever the manager remembered to mention, so "how often
      // does this fail, and why" had no queryable answer — and a frozen pickup
      // order is exactly the failure this feature exists to prevent.
      unawaited(Sentry.captureException(e, stackTrace: st, withScope: (scope) {
        scope.setTag('feature', 'pickup_handover');
        scope.setContexts('handover', {
          'order_id': _order.id,
          'from_status': fromStatus,
          'to_status': toStatus,
        });
      }));
      if (!mounted) return;
      // Only the backend's OWN Russian refusal is worth repeating verbatim.
      // Anything else — an English internal fallback, a 5xx, a gateway detail
      // carrying a raw errno — is noise to a manager standing at the counter
      // with the customer in front of them, so it collapses below.
      //
      // On THIS endpoint order-service currently answers in English for every
      // refusal it has («Cannot transition order from status=…», «Order not
      // found», «Admin only»), so operatorSafeDetail is null in practice and
      // the wording below is what the manager actually reads. It is kept
      // because that is a fact about today's backend, not a contract.
      final detail = operatorSafeDetail(e.message, e.statusCode);
      final code = e.statusCode;
      if (detail != null) {
        _showErrorWithRetry(detail, retry);
      } else if (code == 409 || code == 404 || code == 400) {
        // A deliberate refusal is not a transient failure. Offering
        // «Повторить» here invites the manager to replay a request the server
        // has already decided against — most often because a colleague on
        // another iPad completed the same order seconds earlier, which is
        // precisely when the customer is standing there and the retry loop
        // feels like the app is broken.
        _showError('Заказ уже изменился. Обновите экран.');
      } else {
        // Genuinely unknown or transient (5xx, no response at all). Retry is
        // the right offer, and the wording no longer claims to know why.
        _showErrorWithRetry(
          'Не удалось обновить статус. Попробуйте ещё раз.',
          retry,
        );
      }
    } catch (e, st) {
      unawaited(Sentry.captureException(e, stackTrace: st, withScope: (scope) {
        scope.setTag('feature', 'pickup_handover');
        scope.setContexts('handover', {
          'order_id': _order.id,
          'from_status': fromStatus,
          'to_status': toStatus,
        });
      }));
      if (!mounted) return;
      _showErrorWithRetry('Не удалось обновить статус', retry);
    } finally {
      if (mounted) setState(() => _handingOver = false);
    }
  }

  /// «Расчёт по весу уже выполнен» (409): plain words, NO «Повторить» (the
  /// server refuses the same request every time), and a reload so the screen
  /// shows the settled state instead of fields that can no longer save.
  void _showWeightSettledRefusal(String? serverMessage) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(weightAlreadySettledText(serverMessage)),
        duration: const Duration(seconds: 6),
      ),
    );
    _refetchOrderNow();
  }

  /// A refusal the server will repeat. Offers «Обновить» (re-read the truth)
  /// rather than «Повторить» (re-send the request it just rejected).
  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.red.shade700,
        duration: const Duration(seconds: 6),
        action: SnackBarAction(
          label: 'Обновить',
          textColor: Colors.white,
          onPressed: () => _pollOrder(),
        ),
      ),
    );
  }

  void _showErrorWithRetry(String message, Future<void> Function() onRetry) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.red.shade700,
        duration: const Duration(seconds: 6),
        action: SnackBarAction(
          label: 'Повторить',
          textColor: Colors.white,
          onPressed: onRetry,
        ),
      ),
    );
  }

  /// How long this bag is still being held, and what to do once it is not.
  ///
  /// Deliberately NOT a blocker. Kiril confirmed the store's process on
  /// 2026-08-17: at hour 25 the старший кассир phones the customer and only
  /// cancels if they cannot be reached or decline. So an expired hold is a
  /// prompt to call, not an invalid order, and «Выдать заказ» stays live
  /// underneath this. Graying the button out here would strand a customer who
  /// turned up on hour 25 with the cashier unable to hand over their own bag.
  ///
  /// Only ever renders on a ready-for-collection самовывоз order, because that
  /// is the only case where order-service sends the deadline at all.
  List<Widget> _pickupHoldNotice(BuildContext context) {
    final until = _order.pickupHoldUntil;
    if (until == null) return const [];

    final when = DateFormat('HH:mm, d MMM', 'ru').format(until.toLocal());
    final overdue = _order.isPickupOverdue;
    final color = overdue ? Colors.red : Colors.blueGrey;

    return [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.45)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(overdue ? Icons.phone_in_talk : Icons.schedule,
                size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                overdue
                    ? 'Срок хранения истёк $when. Позвоните клиенту и уточните, '
                        'будет ли он забирать заказ.'
                    : 'Храним заказ до $when.',
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
    ];
  }

  /// The самовывоз handover control, or an empty list when it does not
  /// apply. Returned as a list so the caller can spread it into a Column.
  List<Widget> _pickupHandoverBlock(BuildContext context) {
    // 1.3.0 S1: every order, not only pickup (critic HIGH-1: this early return
    // kept the new delivery steps off the screen). orderNextStep and
    // orderStepBlockedReason decide per fulfillment type.

    // When the button is withheld, SAY WHY. A button that silently vanishes
    // (or greys out with no text) reads as a broken app, and the manager's
    // next move is to reach for «Отменить заказ» — refunding a customer who
    // is standing at the counter and only needed to answer one question
    // about a replacement item.
    //
    // This is checked BEFORE the step, not after: `pickupHandoverStep`
    // already returns null on an open substitution, so an explanation placed
    // after it can never render. `ignoreOpenSubstitution` asks the only
    // question that matters here — would this order have a handover at all
    // once the customer answers — so a canceled order stays silent.
    final blocked = orderStepBlockedReason(_order);
    if (blocked != null) {
      if (orderNextStep(_order, ignoreOpenSubstitution: true) == null) {
        return const [];
      }
      return [
        const SizedBox(height: 16),
        const Divider(),
        const SizedBox(height: 12),
        // The hold notice belongs here too, not only on the unblocked path.
        // An unanswered replacement is one of the likeliest REASONS a bag sits
        // past its hold, so this is exactly the combination where the manager
        // needs both facts: the deadline tells them whether to phone now, and
        // the substitution notice tells them why the handover is frozen.
        // Without this the list row goes red while the order screen shows no
        // deadline at all.
        ..._pickupHoldNotice(context),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.orange.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.orange.withValues(alpha: 0.45)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.hourglass_top,
                  size: 18, color: Colors.orange),
              const SizedBox(width: 8),
              Expanded(
                child: Text(blocked, style: const TextStyle(fontSize: 13)),
              ),
            ],
          ),
        ),
      ];
    }

    final step = _pickupNextStep;
    if (step == null) return const [];
    // 1.3.8 (4b): disabled, with how many lines are left, while any is unticked.
    final readyGate = readyGateReason(_order, step);
    final readyHint = readyProgressHint(_order, step);

    return [
      const SizedBox(height: 16),
      const Divider(),
      const SizedBox(height: 12),
      ..._pickupHoldNotice(context),
      SizedBox(
        height: 52,
        child: ElevatedButton.icon(
          // 1.3.0 S7: alcohol outside its legal hours may not be handed over
          // (server rule, sent as handover_block_reason). Disabled with the
          // reason below instead of a refusal after the tap.
          onPressed: (_saving || _handingOver || _actionLoading || _handoverBlocked(step) ||
                  readyGate != null)
              ? null
              : () => _pickupAdvance(
                    toStatus: step.toStatus,
                    confirmTitle: step.confirmTitle,
                    confirmBody: step.confirmBody,
                    confirmAction: step.confirmAction,
                    successText: step.successText,
                  ),
          icon: _handingOver
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white))
              : Icon(step.toStatus == 'completed'
                  ? Icons.check_circle_outline
                  : Icons.inventory_2_outlined),
          label: Text(step.label),
          style: ElevatedButton.styleFrom(
            backgroundColor: ST.green,
            foregroundColor: Colors.white,
            textStyle:
                const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
        ),
      ),
      const SizedBox(height: 8),
      if (readyGate != null)
        Text(
          readyGate,
          key: const ValueKey('ready-gate-reason'),
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFFC62828)),
        )
      else if (readyHint != null)
        Text(
          '$readyHint. ${step.hint}',
          key: const ValueKey('ready-progress-hint'),
          style: TextStyle(
            fontSize: 13,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        )
      else if (_handoverBlocked(step))
        Text(
          _order.handoverBlockReason!,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFFC62828)),
        )
      else
        Text(
          step.hint,
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
    ];
  }

  bool _handoverBlocked(PickupHandoverStep step) =>
      step.toStatus == 'completed' && _order.handoverBlockReason != null;

  Future<void> _cancelOrder() async {
    // Belt to the button's braces. The disabled state above stops the tap;
    // this stops the call, which is what matters if the button is ever
    // rebuilt from a stale frame or reached from a future call site.
    if (_actionLoading || _handingOver || _saving) return;
    // Only a PAID order (money provably moved, same flag the confirm text
    // below reads) asks why. Sweep 31.10 #4: 6 of 42 paid orders at
    // Адырбекова were cancelled 7–33 min after the store accepted, 84 K, and
    // nobody could tell whether it was missing items or something else — see
    // `cancel_reasons.dart`. A `pending-payment` cancel never moved money, so
    // there is nothing yet to explain.
    final askReason = _canRefund;
    final reasonCode = ValueNotifier<String?>(null);
    final cancelReasonCtrl = TextEditingController();
    // Same guard `_pickupAdvance`'s confirm dialog sets: without it, the 8s
    // poll can swap `_order` under an open dialog whose `askReason` was read
    // from the status as it was when the dialog opened (flutter-critic,
    // 6fd815f review) — a payment webhook landing mid-dialog would then ship
    // a cancel with no reason on an order that is, by the time «Отменить
    // заказ» is actually tapped, already paid. try/finally: anything that
    // throws between the two must not leave this stuck true.
    _confirmOpen = true;
    final _CancelPayload? result;
    try {
      result = await showDialog<_CancelPayload>(
        context: context,
      // The old body was exactly «Заказ #N будет отменён.» — it never said that
      // MONEY MOVES. On delivery that was merely thin. On pickup it is a live
      // refund-after-collection door: «Готов к выдаче» spans two physically
      // different worlds — bag still on the shelf, and customer already walked
      // out while the manager had not yet tapped «Выдать заказ» (one dropped
      // request is enough). Cancelling in the second world refunds in full and
      // stock is NOT returned, so the customer keeps both the goods and the
      // money. Asking the physical question is the only thing that separates
      // the two, because the app cannot tell them apart.
      builder: (c) => AlertDialog(
        title: Text('Отменить заказ №${_order.id}?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_isPickup &&
                _order.status.toLowerCase().trim() == 'ready-for-delivery') ...[
              const Text(
                'Покупатель уже забрал этот заказ?\n'
                'Если да, не отменяйте. Нажмите «Выдать заказ».',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
            ],
            // Only promise a refund where money provably moved. `_canCancel`
            // includes `pending-payment`, and a manager who reads a refund
            // promise there repeats it to the customer on the phone; no
            // refund follows, because our records show no capture. The app's
            // own success snackbar already says «Заказ отменён», not
            // «Оформлен возврат», so the promise contradicted the next screen.
            //
            // The opposite claim would be worse. `pending-payment` is NOT
            // proof of no charge: a payment whose webhook never landed sits
            // here while the customer really was billed, which is how two
            // customers ended up 18,451₸ out of pocket with nothing recorded.
            // So this says what we actually know and names the manual step,
            // rather than guessing in either direction.
            Text(_canRefund
                ? 'Покупателю вернутся деньги за заказ. '
                    'Отменить это действие нельзя.'
                : 'Заказ не отмечен как оплаченный, поэтому возврат не '
                    'создаётся. Если деньги всё же списались, оформите '
                    'возврат отдельно. Отменить это действие нельзя.'),
            if (askReason) ...[
              const SizedBox(height: 12),
              // Ties the ask to the money, not an unexplained extra step —
              // this dialog can also appear with NO dropdown at all
              // (`pending-payment`, see [askReason]), and nothing else on
              // screen says why this cancel is different.
              Text(
                'Деньги за этот заказ уже списаны — укажите причину '
                'отмены, чтобы мы вернули их правильно.',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(c).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              ValueListenableBuilder<String?>(
                valueListenable: reasonCode,
                builder: (_, code, __) => DropdownButtonFormField<String>(
                  value: code,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Причина отмены',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final r in cancelReasons)
                      DropdownMenuItem(value: r, child: Text(r)),
                  ],
                  onChanged: (v) => reasonCode.value = v,
                ),
              ),
              // «Другое» with no comment is exactly the un-analyzable
              // free-text gap this dropdown exists to close (same rule as
              // the refund sheet's own «Другое», a few hundred lines down).
              // Shown for every reason, since a detail on «Товар не в
              // наличии» etc. is still useful, but only REQUIRED for
              // «Другое» — enforced by the confirm button below, not a
              // snackbar after the tap.
              ValueListenableBuilder<String?>(
                valueListenable: reasonCode,
                builder: (_, code, __) {
                  if (code == null) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: TextField(
                      controller: cancelReasonCtrl,
                      maxLines: 2,
                      decoration: InputDecoration(
                        labelText: code == kOtherCancelReason
                            ? 'Что произошло?'
                            : 'Комментарий (необязательно)',
                        helperText: code == kOtherCancelReason
                            ? 'Уточните, что произошло'
                            : null,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  );
                },
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(),
            child: const Text('Назад'),
          ),
          AnimatedBuilder(
            animation: Listenable.merge([reasonCode, cancelReasonCtrl]),
            builder: (_, __) {
              final code = reasonCode.value;
              final note = cancelReasonCtrl.text.trim();
              // «Другое» with no note is the un-analyzable gap this dropdown
              // exists to close — the SAME rule as the refund sheet's own
              // «Другое» a few hundred lines down, just enforced by staying
              // disabled instead of a snackbar after the tap.
              final missingReason = askReason &&
                  (code == null || (code == kOtherCancelReason && note.isEmpty));
              return ElevatedButton(
                style:
                    ElevatedButton.styleFrom(backgroundColor: Colors.red.shade700),
                // Disabled, not silently optional: a reason the operator never
                // picked would otherwise ship as a cancel with no reason at
                // all, exactly the gap this exists to close.
                onPressed: missingReason
                    ? null
                    : () => Navigator.of(c).pop(_CancelPayload(
                          reason: code == null
                              ? null
                              : (note.isEmpty ? code : '$code · $note'),
                        )),
                child: const Text('Отменить заказ'),
              );
            },
          ),
        ],
      ),
      );
    } finally {
      _confirmOpen = false;
    }
    reasonCode.dispose();
    cancelReasonCtrl.dispose();

    if (result == null) return;
    await _performCancel(reason: result.reason);
  }

  /// The cancel call, after its confirmation. Shared by «Отменить заказ» and
  /// the last line's «Нет в наличии» ([oosProductIds] non-empty: the server
  /// also hides those products). A retry repeats the same call; the server's
  /// refund key is stable per order (cancel-refund:{id}), so it cannot refund
  /// twice.
  Future<void> _performCancel({
    String? reason,
    List<int> oosProductIds = const [],
  }) async {
    // _recalling: a refund while a new courier is being created (critic L1).
    if (_actionLoading || _handingOver || _saving || _recalling) return;
    final repo = context.read<OrdersRepository>();
    final storeState = context.read<StoreCubit>().state;
    Future<void> retry() =>
        _performCancel(reason: reason, oosProductIds: oosProductIds);

    HapticFeedback.mediumImpact();
    final refundKey = 'cancel:${_order.id}';
    _noteRefundBaseline(refundKey);
    _ownTerminalAt = DateTime.now(); // 77 critic LOW-1
    setState(() {
      _actionLoading = true;
      _error = null;
    });

    try {
      final res = await repo.cancelOrder(
        orderId: _order.id,
        reason: reason,
        oosProductIds: oosProductIds,
      );

      if (!mounted) return;
      if (res.success) {
        // Cancelling a PAID order now issues a REFUND server-side, so the order
        // becomes 'refunded' (not 'canceled'). Re-fetch the true status instead
        // of optimistically forcing 'canceled'. (2026-07-04)
        Order? fresh;
        if (storeState is StoreSelected) {
          // Best-effort: a re-fetch blip must NOT turn a successful cancel into
          // a failure. Fall back to the optimistic 'canceled' below.
          try {
            fresh = await repo.getOrderById(
              storeId: storeState.storeId,
              orderId: _order.id,
            );
          } catch (_) {
            fresh = null;
          }
        }
        if (!mounted) return;
        setState(() => _order = fresh ?? _order.copyWith(status: 'canceled'));
        _timelineKey.currentState?.refresh();
      }
      final isRefund = _order.status == 'refunded' ||
          _order.status == 'partially-refunded';
      // Contract C: a cancel that refunded says «Возврат в обработке» until
      // the bank answers, whatever the server's own message says.
      if (res.success && isRefund) {
        setState(() {
          _startRefundWait(refundKey);
        });
        // The ledger row of this refund is the wait's baseline.
        _loadRefunds();
      }
      final String text;
      if (!res.success) {
        _ownTerminalAt = null; // 77 critic round 2: refused, nothing of ours to hide
        text = res.message.isNotEmpty ? res.message : 'Не удалось отменить';
      } else if (isRefund && _refundAwaiting) {
        text = _refundStateView?.text ?? kRefundPendingText;
      } else {
        text = res.message.isNotEmpty
            ? res.message
            : (isRefund ? 'Оформлен возврат' : 'Заказ отменён');
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text)),
      );
    } on OrdersApiException catch (e) {
      if (!mounted) return;
      if (oosProductIds.isNotEmpty && e.statusCode == null) {
        await _settleUnknownCancel(repo, storeState);
        return;
      }
      // A refusal with a status: nothing happened. No status: unknown, keep.
      if (e.statusCode != null) _ownTerminalAt = null;
      _showMoneyPathError(e, retry, 'Не удалось отменить заказ');
    } catch (_) {
      if (!mounted) return;
      if (oosProductIds.isNotEmpty) {
        await _settleUnknownCancel(repo, storeState);
        return;
      }
      _showErrorWithRetry('Не удалось отменить заказ', retry);
    } finally {
      if (mounted) setState(() => _actionLoading = false);
    }
  }

  /// No answer (a timeout, a dropped connection): the server may well have
  /// cancelled and refunded. Saying «не удалось» invites a second attempt on
  /// an order that is already done, so ask the server what happened.
  Future<void> _settleUnknownCancel(
    OrdersRepository repo,
    StoreState storeState,
  ) async {
    Order? fresh;
    if (storeState is StoreSelected) {
      try {
        fresh = await repo.getOrderById(
          storeId: storeState.storeId,
          orderId: _order.id,
        );
      } catch (_) {
        fresh = null;
      }
    }
    if (!mounted) return;
    final s = fresh?.status.toLowerCase();
    final done = s == 'canceled' || s == 'refunded' || s == 'partially-refunded';
    if (fresh != null && done) {
      setState(() {
        _order = fresh!;
        if (s != 'canceled') {
          _startRefundWait('cancel:${fresh.id}');
        }
      });
      if (s != 'canceled') _loadRefunds();
      final String text;
      if (s == 'canceled') {
        text = 'Заказ отменён';
      } else if (_refundAwaiting) {
        text = _refundStateView?.text ?? kRefundPendingText;
      } else {
        text = 'Оформлен возврат';
      }
      _timelineKey.currentState?.refresh();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(text),
      ));
    } else {
      _showError('Не удалось проверить результат. Обновите экран.');
    }
  }

  // True while a scheduled-order «Выпустить заказ» call is in flight — the
  // button shows a spinner and disables so a laggy double-tap can't fire two
  // releases. Separate from _actionLoading so it doesn't spin the
  // cancel/refund buttons.
  bool _releasing = false;

  /// 1.3.0 S6 (UX review M5): open the other order of the same customer.
  Future<void> _openOtherOrder(int orderId) async {
    final repo = context.read<OrdersRepository>();
    final nav = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final other = await repo.getOrderById(storeId: _order.storeId, orderId: orderId);
      if (!mounted) return;
      if (other == null) {
        messenger.showSnackBar(SnackBar(content: Text('Заказ №$orderId не найден')));
        return;
      }
      nav.push(MaterialPageRoute(builder: (_) => OrderDetailsPage(order: other)));
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text('Не удалось открыть заказ №$orderId')));
      }
    }
  }

  Future<void> _releaseOrder() async {
    if (_releasing) return;
    final repo = context.read<OrdersRepository>();
    final confirm = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Выпустить заказ?'),
        content: Text('Заказ №${_order.id} сразу уйдёт в сборку.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(c).pop(false),
              child: const Text('Нет')),
          ElevatedButton(
              onPressed: () => Navigator.of(c).pop(true),
              child: const Text('Выпустить')),
        ],
      ),
    );

    if (confirm != true) return;

    HapticFeedback.mediumImpact();
    setState(() {
      _releasing = true;
      _error = null;
    });

    try {
      final res = await repo.releaseOrder(orderId: _order.id);
      if (!mounted) return;
      if (res.success) {
        // Re-fetch the true post-release status (backend flips scheduled →
        // paid/processing) instead of guessing, so the badge + status form
        // reflect server truth and the scheduled label disappears.
        Order? fresh;
        try {
          fresh = await repo.getOrderById(
            storeId: _order.storeId,
            orderId: _order.id,
          );
        } catch (_) {
          fresh = null;
        }
        if (!mounted) return;
        // Prefer the re-fetched order (clears scheduled_for_at + gives the
        // true new status). If the re-fetch blipped, fall back to an
        // optimistic 'paid' — copyWith keeps scheduledForAt as the info
        // label, but the badge/status form already reflect the release.
        setState(() {
          _order = fresh ?? _order.copyWith(status: 'paid');
        });
        _timelineKey.currentState?.refresh();
        // Branded confirmation — matches the substitution snackbar tone.
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          backgroundColor: ST.green,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(ST.rMd)),
          content: Row(
            children: [
              const Icon(Icons.check_circle, color: Colors.white, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  res.message.isNotEmpty
                      ? res.message
                      : 'Заказ выпущен и передан в сборку',
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(res.message.isNotEmpty
              ? res.message
              : 'Не удалось выпустить заказ')),
        );
      }
    } on OrdersApiException catch (e) {
      if (!mounted) return;
      if (e.statusCode == 409) {
        // Contract D: 409 «Заказ уже не ждёт выпуска. Обновите экран заказа.»
        // The order is no longer scheduled (canceled, or moved on). A retry
        // can only fail again, so show the server's words and reload instead.
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.message)),
        );
        try {
          final fresh = await repo.getOrderById(
            storeId: _order.storeId,
            orderId: _order.id,
          );
          if (mounted && fresh != null) setState(() => _order = fresh);
        } catch (_) {/* the 8 s poll reconciles */}
        return;
      }
      _showErrorWithRetry(e.message, _releaseOrder);
    } catch (_) {
      if (!mounted) return;
      _showErrorWithRetry('Не удалось выпустить заказ', _releaseOrder);
    } finally {
      if (mounted) setState(() => _releasing = false);
    }
  }

  Future<void> _openRefundSheet() async {
    // Synchronous re-entrancy guard: a double-tap on «Возврат» (laggy shared
    // iPad) must not stack two refund sheets — each would mint its OWN
    // sessionIdempotencyKey, so confirming both would apply two DISTINCT
    // refunds. Reset once the sheet closes (below).
    if (_refundSheetOpen || _actionLoading) return;
    setState(() {
      _refundSheetOpen = true;
      _refundSheetLoading = true;
    });

    // 1.3.1 review HIGH: «Уже возвращено» and the over-owed check must judge
    // the server's CURRENT ledger, not the one this screen loaded. Another
    // iPad may have refunded since (two refunds of the same 7 650). A short
    // re-read; if it fails the cached summary is used, and the request still
    // carries an explicit confirm_over_owed so the server guard runs anyway.
    await _refetchOrder(timeout: const Duration(seconds: 6));
    if (!mounted) return;
    setState(() => _refundSheetLoading = false);

    // The ceiling is what we CHARGED, not what the order is worth now.
    //
    // totalAmount is mutable: a substitution or an item edit runs
    // recalculate_order_totals on the backend and rewrites it, so on a
    // partially-refunded order it is ALREADY net of that refund. Subtracting
    // the refund history from it removes the same money twice — and the figure
    // below is both shown to the manager AND prefilled into the amount field,
    // so the short refund gets confirmed with nothing on screen to reveal it.
    // Measured in production: orders 392 and 424 were hand-refunded from this
    // screen and landed 20 ₸ and 55 ₸ light, each time by exactly the size of
    // the earlier substitution refund.
    //
    // capturedAmount is frozen at capture and never moves. Fall back to
    // totalAmount when the backend did not send it (older backend, or an order
    // captured before the column existed): that reproduces the previous
    // behaviour instead of offering no refund at all.
    // _refunds is the client-side refund history (loaded whenever the order was
    // ever refunded); summing its amounts gives what has already been returned.
    // The backend still enforces the true ceiling server-side (the dedupe +
    // over-refund guard, now judged against this same captured figure), so this
    // stays a UX guard, not the source of truth.
    final alreadyRefunded = _refunds.fold<double>(0.0, (s, r) => s + r.amount);

    // The rule itself lives in refundable.dart, pure and unit-tested against
    // the five production orders it got wrong. Money arithmetic buried in a
    // widget cannot be tested, and this one was wrong for months.
    final ceiling = refundCeiling(
      capturedAmount: _order.capturedAmount,
      totalAmount: _order.totalAmount,
      alreadyRefunded: alreadyRefunded,
    );
    final remaining = ceiling.remaining;
    // The header sum must be the SAME basis the remaining figure is measured
    // against, or the three numbers on screen do not reconcile: order 396 would
    // read «Сумма заказа 2785» / «Возвращено 2785» / «Осталось вернуть 230»,
    // which adds up to nothing a manager can check. On the captured basis it
    // reads 3015 / 2785 / 230 and the arithmetic is visible.
    final total = ceiling.basis;

    // 1.3.1: what the customer is OWED back (server `refund_summary`), as
    // opposed to the captured ceiling above, which only says what the bank
    // can still give. Null on an older server: the sheet is then exactly 1.3.0.
    final summary = _order.refundSummary;

    // Prefill. Without a summary: the whole remaining balance, as before.
    // With one: what is still owed (never above the captured ceiling), and an
    // empty field when nothing is owed, so a refund beyond what the customer
    // is owed is always a number someone typed, never one we offered.
    final String prefill;
    if (summary == null) {
      prefill = remaining.toStringAsFixed(2);
    } else if (summary.remainingOwed > 0) {
      final owedNow = summary.remainingOwed < remaining
          ? summary.remainingOwed
          : remaining;
      prefill = owedNow.toStringAsFixed(2);
    } else {
      prefill = '';
    }
    final amountCtrl = TextEditingController(text: prefill);
    final reasonCtrl = TextEditingController();

    // Structured refund-reason picker. Free-text alone produced un-analyzable
    // garbage ("я", "1", "тест", 5 spellings of "нет в наличии"), so we can't
    // measure the real out-of-stock rate. A canonical dropdown writes one of a
    // fixed set of Russian labels into the SAME `reason` string the backend
    // already stores — no schema/endpoint change, fully backward-compatible
    // (old builds just keep sending free text). The free-text field below
    // becomes an OPTIONAL note appended after the canonical label.
    // ── «Разница по весу» (review MEDIUM-2) ──────────────────────────────
    //
    // The string is NOT a free-text label. order-service matches it by prefix,
    // case-insensitively (`is_weight_refund_reason`, weight_settle.py:57) to
    // decide whether a refund is a weight difference: the ledger nets manual
    // and automatic weight refunds together so the two can never exceed what
    // the weighed lines owe. So this must be the exact canonical string, and it
    // must come FIRST — an optional note is appended after it, which is why the
    // server matches on a prefix rather than equality.
    //
    // On an order with a PROFILED weight line a manual «Разница по весу» is
    // ADMIN ONLY: order-service 403s a manager («Ручной возврат разницы по весу
    // доступен только администратору.») and lets an admin through, netting it
    // against the settlement in the same ledger so the two can never exceed
    // what the weighed lines owe. Hidden from managers there, offered to
    // admins; everyone keeps it for legacy weight goods with no snapshot. The
    // rule lives in refund_button.dart (refundReasons).
    final hasProfiledWeightLines = _order.items.any((it) => it.isWeightLine);
    final refundReasons = buildRefundReasons(
      hasProfiledWeightLines: hasProfiledWeightLines,
      isAdmin: _isAdmin,
    );
    final reasonCode = ValueNotifier<String?>(null);

    // Which lines were NOT ON THE SHELF. Only meaningful for «Нет в наличии»,
    // and only shown then.
    //
    // This is the point of the picker: the operator is already deciding how
    // much to give back, and the missing lines ARE that decision. Tapping them
    // fills the amount, so naming the products costs nothing extra — it
    // replaces typing a number rather than adding a step.
    //
    // Why they must be named rather than inferred: catalog hides a held
    // product from every customer until it is genuinely restocked. Guessing
    // which product from the refund amount resolves roughly half the cases
    // (measured: 28 of 51 over 90 days) and can be wrong, and being wrong
    // hides something that IS in stock for up to three weeks.
    final oosItemIds = ValueNotifier<Set<int>>(<int>{});
    const oosReason = 'Нет в наличии';

    // ONE idempotency key for the entire modal session. Used by every
    // submit attempt from this sheet — including any retries the
    // operator triggers if they re-tap "Оформить" before the spinner
    // shows. The backend dedupes refunds by (order_id, idempotency_key),
    // so the second tap returns the first refund's result instead of
    // applying a duplicate. Closing + re-opening the sheet generates a
    // new key (that's a deliberate second refund intent).
    final sessionIdempotencyKey = const Uuid().v4();

    final result = await showModalBottomSheet<_RefundPayload>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      isDismissible: false,  // operator must explicitly close or confirm
      builder: (c) {
        return SingleChildScrollView(
          // ONE scroll for the whole sheet.
          //
          // The out-of-stock picker was a bounded, separately scrolling
          // list inside this Column. On a five-line order it clipped
          // through the MIDDLE of a row, which reads as a rendering fault
          // rather than "there is more below" — and a scroll nested in a
          // draggable bottom sheet means a drag either scrolls the list or
          // dismisses the sheet depending on a few pixels.
          //
          // Scrolling the sheet itself removes both, and fixes a
          // pre-existing one: with the keyboard up and a comment being
          // typed, the buttons could already fall below the fold.
          child: Padding(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 12,
            bottom: MediaQuery.of(c).viewInsets.bottom + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Inline header with a close button — the sheet is set to
              // isDismissible:false (to prevent accidental tap-to-close
              // mid-confirm), so without this X the only exit is the
              // "Закрыть" button at the bottom. On iPhone with the
              // keyboard up that button falls below the visible area
              // and the operator has nothing to tap.
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Возврат по заказу №${_order.id}',
                      style: Theme.of(c).textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть',
                    onPressed: () => Navigator.of(c).pop(null),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                'Сумма заказа: ${total.toStringAsFixed(2)} ₸',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(c).colorScheme.onSurfaceVariant,
                ),
              ),
              // Only surface the refund-so-far / remaining lines when
              // something has already been returned — a fresh full-refund
              // order doesn't need the extra rows.
              // 1.3.1: against what the customer is OWED, from the server.
              if (summary != null &&
                  !isUneditedOrder(
                      owed: summary.owed, refunded: summary.refunded)) ...[
                const SizedBox(height: 8),
                Text(
                  alreadyRefundedOfOwedText(
                    refunded: summary.refunded,
                    owed: summary.owed,
                  ),
                  key: const ValueKey('refund-sheet-already'),
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF111827),
                  ),
                ),
                if (summary.pending > 0) ...[
                  const SizedBox(height: 2),
                  Text(
                    refundPendingBankText(summary.pending),
                    style: const TextStyle(
                      fontSize: 13,
                      color: Color(0xFF8D6E00),
                    ),
                  ),
                ],
                if (summary.remainingOwed > 0) ...[
                  const SizedBox(height: 2),
                  Text(
                    refundRemainingOwedText(summary.remainingOwed),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFEE6F00),
                    ),
                  ),
                ],
              ],
              if (summary == null && alreadyRefunded > 0) ...[
                const SizedBox(height: 2),
                Text(
                  'Уже возвращено: ${alreadyRefunded.toStringAsFixed(2)} ₸',
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(c).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Осталось вернуть: ${remaining.toStringAsFixed(2)} ₸',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFEE6F00),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: amountCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                // Only digits + one decimal separator. Without this an
                // operator could paste "12.5 ₸" or "$12.50" and the
                // parse would silently floor it to 0.
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                ],
                decoration: const InputDecoration(
                  labelText: 'Сумма возврата',
                  border: OutlineInputBorder(),
                ),
              ),
              // 1.3.1 live check, the server's own rule (1 ₸ tolerance).
              // A refund that empties the card is never over owed (the
              // server skips the guard for it).
              if (summary != null)
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: amountCtrl,
                  builder: (_, v, __) {
                    final excess = overOwedForRefund(
                      summary,
                      _parseRefundAmount(v.text),
                      remainingOnCard: remaining,
                    );
                    if (excess == null) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: _OverOwedWarning(
                        text: overOwedWarningFor(
                          owed: summary.owed,
                          refunded: summary.refunded,
                          excess: excess,
                        ),
                      ),
                    );
                  },
                ),
              const SizedBox(height: 8),
              ValueListenableBuilder<String?>(
                valueListenable: reasonCode,
                builder: (_, code, __) => DropdownButtonFormField<String>(
                  value: code,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Причина возврата',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final r in refundReasons)
                      DropdownMenuItem(value: r, child: Text(r)),
                  ],
                  onChanged: (v) {
                    reasonCode.value = v;
                    // Leaving «Нет в наличии» clears the selection. Otherwise a
                    // reason changed after picking would still hide products
                    // while the sheet no longer shows which, or why.
                    if (v != oosReason) oosItemIds.value = <int>{};
                  },
                ),
              ),

              // The missing lines. Shown only for «Нет в наличии» — for every
              // other reason it is noise, and this sheet is already dense.
              ValueListenableBuilder<String?>(
                valueListenable: reasonCode,
                builder: (_, code, __) {
                  if (code != oosReason) return const SizedBox.shrink();
                  return ValueListenableBuilder<Set<int>>(
                    valueListenable: oosItemIds,
                    builder: (_, picked, __) => Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Каких товаров не было на полке?',
                            style: Theme.of(c).textTheme.labelLarge,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Скроем их у покупателей, пока не завезут.',
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(c).colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 6),
                          // Bounded and scrollable: a twelve-line order would
                          // otherwise push the amount field and both buttons
                          // off the sheet with the keyboard up.
                          Column(
                                children: [
                                  for (final it in _order.items)
                                    CheckboxListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      controlAffinity:
                                          ListTileControlAffinity.leading,
                                      value: picked.contains(it.id),
                                      title: Text(
                                        it.product.name ??
                                            'Товар ${it.productId}',
                                        style: const TextStyle(fontSize: 13.5),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      subtitle: Text(
                                        '${it.qty} шт · ${formatTenge(it.total)}',
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                      onChanged: (on) {
                                        final next = Set<int>.from(picked);
                                        if (on == true) {
                                          next.add(it.id);
                                        } else {
                                          next.remove(it.id);
                                        }
                                        oosItemIds.value = next;
                                        // Selection drives the amount: the sum
                                        // of the missing lines IS what the
                                        // customer is owed. The field stays
                                        // editable for what it does not cover
                                        // (a weight difference, say).
                                        // `total` is a STRING from the backend
                                        // and can arrive as "145,00". The
                                        // repo's own parseMoney handles both
                                        // forms — a bare double.parse here
                                        // would throw on the comma and take
                                        // the sheet down mid-refund.
                                        final sum = _order.items
                                            .where((x) => next.contains(x.id))
                                            .fold<double>(
                                                0.0,
                                                (s, x) =>
                                                    s + parseMoney(x.total));
                                        if (next.isNotEmpty) {
                                          amountCtrl.text =
                                              sum.toStringAsFixed(2);
                                        }
                                      },
                                    ),
                                ],
                              ),
                        ],
                      ),
                    ),
                  );
                },
              ),

              const SizedBox(height: 8),
              TextField(
                controller: reasonCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Комментарий (необязательно)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(c).pop(null),
                      child: const Text('Закрыть'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: amountCtrl,
                    builder: (_, typed, __) {
                    // 1.3.1: over what is owed → the button IS the confirm
                    // step («Всё равно вернуть N ₸») and the request carries
                    // confirm_over_owed. Within it: the plain «Оформить».
                    final typedAmount = _parseRefundAmount(typed.text);
                    final overOwed = overOwedForRefund(summary, typedAmount,
                            remainingOnCard: remaining) !=
                        null;
                    return ElevatedButton(
                      key: const ValueKey('refund-sheet-submit'),
                      style: overOwed
                          ? ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFFC62828),
                              foregroundColor: Colors.white,
                              padding:
                                  const EdgeInsets.symmetric(vertical: 14),
                            )
                          : null,
                      onPressed: () async {
                        // Round to 2 decimals before send so the backend
                        // doesn't receive a float like 100.12345600001
                        // from operator-pasted text.
                        final amount = _parseRefundAmount(amountCtrl.text);
                        final overExcess = overOwedForRefund(summary, amount,
                            remainingOnCard: remaining);
                        final confirmOver = overExcess != null;
                        final code = reasonCode.value;
                        final note = reasonCtrl.text.trim();
                        // Canonical label is the structured reason; the free
                        // note is appended after " · " so the stored string
                        // stays analyzable by its canonical prefix while
                        // preserving any operator detail.
                        final reason = code == null
                            ? note
                            : (note.isEmpty ? code : '$code · $note');

                        // жёсткая валидация — иначе будет мусор в бэке
                        if (amount <= 0) {
                          ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('Сумма должна быть > 0')));
                          return;
                        }
                        // Cap at the REMAINING balance, not the full order
                        // total, so a second partial refund can't exceed
                        // what's left to return.
                        if (amount > remaining + 0.0001) {
                          ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('Сумма больше остатка к возврату')));
                          return;
                        }
                        if (code == null) {
                          ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('Выберите причину возврата')));
                          return;
                        }
                        // "Другое" is only meaningful with a note — otherwise
                        // it's just the old un-analyzable free-text problem.
                        if (code == 'Другое' && note.isEmpty) {
                          ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('Для «Другое» добавьте комментарий')));
                          return;
                        }

                        // Two-step confirm — refunds are irreversible
                        // money movement, no taking it back if the
                        // operator fat-fingered the amount. Without
                        // this any accidental tap of "Оформить" with
                        // pre-filled-to-full-amount sent a real refund.
                        // "Full" now means the whole REMAINING balance —
                        // i.e. this refund closes out the order.
                        final isFullRefund = (amount + 0.0001 >= remaining);
                        final confirmed = await showDialog<bool>(
                          context: c,
                          barrierDismissible: false,
                          builder: (dctx) => AlertDialog(
                            title: const Text('Подтвердите возврат'),
                            content: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Сумма: ${amount.toStringAsFixed(2)} ₸'
                                  '${isFullRefund ? " (полный возврат)" : ""}',
                                  style: const TextStyle(fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 8),
                                Text('Причина: $reason'),
                                if (overExcess != null) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    overOwedWarningFor(
                                      owed: summary!.owed,
                                      refunded: summary.refunded,
                                      excess: overExcess,
                                    ),
                                    style: const TextStyle(
                                      color: Color(0xFFC62828),
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                                // The refund is irreversible; the hold is not,
                                // and saying so is the difference between an
                                // operator who hesitates and one who picks the
                                // wrong reason to avoid the scary sentence.
                                if (code == oosReason &&
                                    oosItemIds.value.isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    'Скроем ${oosItemIds.value.length} '
                                    '${_tovarWord(oosItemIds.value.length)} '
                                    'у покупателей, пока не завезут.',
                                  ),
                                ],
                                const SizedBox(height: 12),
                                const Text(
                                  'Возврат денег отменить нельзя.',
                                  style: TextStyle(color: Colors.red),
                                ),
                              ],
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.of(dctx).pop(false),
                                child: const Text('Назад'),
                              ),
                              ElevatedButton(
                                onPressed: () => Navigator.of(dctx).pop(true),
                                child: const Text('Подтвердить'),
                              ),
                            ],
                          ),
                        );
                        if (confirmed != true) return;

                        if (!c.mounted) return;
                        Navigator.of(c).pop(_RefundPayload(
                          amount: amount,
                          reason: reason,
                          idempotencyKey: sessionIdempotencyKey,
                          // Explicit true/false whenever the server sent a
                          // summary (it knows the field); absent otherwise.
                          confirmOverOwed: summary == null ? null : confirmOver,
                          // Map the picked ORDER-LINE ids to PRODUCT ids — the
                          // catalog knows nothing about order lines. Only when
                          // the reason is still «Нет в наличии»; changing the
                          // reason clears the set, and this re-checks so a
                          // stale selection can never leak through.
                          oosProductIds: code == oosReason
                              ? _order.items
                                  .where((x) => oosItemIds.value.contains(x.id))
                                  .map((x) => x.productId)
                                  .toSet()
                                  .toList()
                              : const [],
                        ));
                      },
                      child: Text(
                        overOwed
                            ? overOwedConfirmButtonText(typedAmount)
                            : 'Оформить',
                        textAlign: TextAlign.center,
                      ),
                    );
                    },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        );
      },
    );

    // Sheet closed → allow reopening. (The top-of-method guard blocked a
    // double-tap from stacking a second sheet with its own idempotency key.)
    if (mounted) setState(() => _refundSheetOpen = false);

    amountCtrl.dispose();
    reasonCtrl.dispose();
    reasonCode.dispose();
    oosItemIds.dispose();

    if (result == null) return;

    await _refundOrder(
      amount: result.amount,
      reason: result.reason,
      idempotencyKey: result.idempotencyKey,
      oosProductIds: result.oosProductIds,
      confirmOverOwed: result.confirmOverOwed,
    );
  }

  Future<void> _changeItemQty(OrderItem item, int newQty) async {
    if (newQty < 1) return;
    if (_itemBusy.contains(item.id)) return;
    // Don't race a packaging save — both recompute the order total server-side,
    // and interleaving them can leave a stale total on screen until the poll.
    if (_saving) return;

    // This stepper MOVES MONEY and used to do it silently.
    //
    // order-service refunds on any decrease ("Only a DECREASE refunds", clamped
    // to remaining refundable, its own idempotency key). The button that fired
    // it was a 36pt «−» with no confirm, no amount and no acknowledgement: the
    // operator saw a spinner, then a smaller number. Meanwhile the manual
    // «Возврат» two sections up demands an amount, a reason, a confirm and the
    // words «нельзя отменить». Same money, two completely different levels of
    // ceremony, and the one with no ceremony is the one a picker uses on every
    // out-of-stock line.
    //
    // Items are only editable on «Оплачен» and «В обработке», both post-payment,
    // so on a decrease the money has always been taken and always comes back.
    final oldQty = item.qty;
    final unit = num.tryParse(item.price) ?? 0;
    final delta = oldQty - newQty;

    if (delta > 0) {
      final refundText = formatTenge(unit * delta);
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Уменьшить количество?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.product.name ?? 'Товар ${item.productId}',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text('Было $oldQty шт, станет $newQty шт'),
              const SizedBox(height: 12),
              _ItemRefundLine(amount: unit * delta),
              const SizedBox(height: 6),
              const Text(
                'На карту, обычно от 1 до 3 рабочих дней. '
                'Отменить это нельзя.',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(c).pop(false),
              child: const Text('Назад'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(c).pop(true),
              child: Text('Уменьшить и вернуть $refundText'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    } else if (newQty > oldQty) {
      // An increase charges the customer NOTHING, so the extra units are given
      // away. Worth one tap of friction so it is a decision, not a fat finger.
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Увеличить количество?'),
          content: Text(
            '${item.product.name ?? 'Товар ${item.productId}'}\n'
            'Было $oldQty шт, станет $newQty шт.\n\n'
            'Покупатель за добавленный товар не платил, доплату мы не берём.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(c).pop(false),
              child: const Text('Назад'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(c).pop(true),
              child: const Text('Увеличить'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }

    setState(() => _itemBusy.add(item.id));
    _lastLocalWriteAt = DateTime.now();
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.updateItemQty(
        orderId: _order.id,
        itemId: item.id,
        qty: newQty,
      );
      if (!mounted) return;
      final updatedItems = _order.items
          .map((it) => it.id == item.id
              ? it.copyWith(
                  qty: res.newQty ?? newQty,
                  total: res.newTotal.toStringAsFixed(2),
                )
              : it)
          .toList();
      setState(() {
        _order = _order.copyWith(
          items: updatedItems,
          // Use the backend's authoritative discounted total — NOT
          // subtotal + delivery, which dropped any promo discount.
          totalAmount: res.totalAmount.toStringAsFixed(2),
        );
      });
      _timelineKey.currentState?.refresh();
      if (mounted && delta > 0) {
        // Describes the ACTION, not the money.
        //
        // This used to say «Вернули X ₸ покупателю» using the app's own
        // arithmetic, which is a claim the app cannot support. Three ways it
        // diverges from what actually happens: OrderItemEditResult carries no
        // refund amount at all; the backend clamps the refund to the order
        // total, which a promo can put below the line value; and the ledger
        // row is written and published before the gateway is even attempted,
        // so payment-service can still refuse it without anything walking the
        // status back. Staff repeat these sentences to a customer standing in
        // front of them, so it must not assert money that may not move.
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Количество изменено, возврат отправлен на обработку'),
          ),
        );
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось изменить количество')),
      );
    } finally {
      if (mounted) setState(() => _itemBusy.remove(item.id));
    }
  }

  Widget _buildPackagingChip() {
    final big = _order.bigBagCount ?? 0;
    final med = _order.mediumBagCount ?? 0;
    final sum = _order.packagingSum ?? 0;
    final editable = _itemsEditable;

    String summary;
    if (big == 0 && med == 0) {
      summary = editable ? 'Не назначены — нажмите чтобы добавить' : '—';
    } else {
      summary = [
        if (big > 0) 'Большой × $big',
        if (med > 0) 'Средний × $med',
      ].join('  ·  ');
    }

    final content = Row(
      children: [
        const Icon(Icons.shopping_bag_outlined,
            color: Color(0xFFEE6F00), size: 22),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Пакеты',
                style: TextStyle(
                    fontSize: 12,
                    color: Color(0xFF6B7280),
                    fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 2),
              Text(
                summary,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: (big == 0 && med == 0)
                      ? const Color(0xFF6B7280)
                      : const Color(0xFF111827),
                ),
              ),
            ],
          ),
        ),
        if (sum > 0)
          Text(
            formatTenge(sum),
            style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: Color(0xFFEE6F00)),
          ),
        if (editable) ...[
          const SizedBox(width: 6),
          const Icon(Icons.edit_outlined,
              size: 18, color: Color(0xFFEE6F00)),
        ],
      ],
    );

    final box = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF3E6),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFFFD9B0)),
      ),
      child: content,
    );

    if (!editable) return box;

    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: _openPackagingSheet,
        child: box,
      ),
    );
  }

  Future<void> _openPackagingSheet() async {
    if (!_itemsEditable) return;
    final result = await showModalBottomSheet<_PackagingDraft>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (c) => _PackagingEditSheet(
        initialBig: _order.bigBagCount ?? 0,
        initialMedium: _order.mediumBagCount ?? 0,
      ),
    );
    if (result == null) return;
    await _savePackaging(big: result.big, medium: result.medium);
  }

  Future<void> _savePackaging({required int big, required int medium}) async {
    if (_saving) return;
    // Don't race an in-flight item-qty/remove edit (same total-recompute reason).
    if (_itemBusy.isNotEmpty) return;
    setState(() => _saving = true);
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.updatePackaging(
        orderId: _order.id,
        bigBagCount: big,
        mediumBagCount: medium,
      );
      if (!mounted) return;
      setState(() {
        _order = _order.copyWith(
          totalAmount: res.totalAmount.toStringAsFixed(2),
          bigBagCount: res.bigBagCount,
          mediumBagCount: res.mediumBagCount,
          packagingSum: res.packagingSum,
        );
      });
      _timelineKey.currentState?.refresh();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Пакеты обновлены')),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось обновить пакеты')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// [outOfStock]: the line is NOT ON THE SHELF (the «Нет в наличии» path).
  /// The server then hides the product at this store and records the line's
  /// «нет»; the dialog says so. Every other removal leaves the product on sale.
  Future<void> _removeItem(OrderItem item, {bool outOfStock = false}) async {
    if (_itemBusy.contains(item.id)) return;
    if (_saving) return;
    if (_order.items.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Нельзя удалить последний товар. Отмените заказ.'),
        ),
      );
      return;
    }

    // The dialog has to say that MONEY MOVES.
    //
    // Removing a paid-for item always refunds its full line value server-side,
    // and items are only removable on «Оплачен» and «В обработке», both of
    // which are post-payment. The old body was just the product name, so the
    // operator was told nothing about a refund landing on a customer card. The
    // cancel dialog two sections up was deliberately rewritten to name the
    // money; the two most similar actions on this screen told the operator two
    // different stories.
    final refundText = formatTenge(item.total);
    final confirm = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Убрать товар из заказа?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              item.product.name ?? 'Товар ${item.productId}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text('${item.qty} шт'),
            const SizedBox(height: 12),
            _ItemRefundLine(amount: item.total),
            const SizedBox(height: 6),
            const Text(
              'На карту, обычно от 1 до 3 рабочих дней. '
              'Вернуть товар обратно в заказ будет нельзя.',
            ),
            if (outOfStock) ...[
              const SizedBox(height: 8),
              const Text(
                'Товар скроем у покупателей этого магазина, '
                'пока его не подтвердят на полке.',
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(false),
            child: const Text('Назад'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(c).pop(true),
            child: Text('Убрать и вернуть $refundText'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    if (!mounted) return;

    setState(() => _itemBusy.add(item.id));
    _lastLocalWriteAt = DateTime.now();
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.removeItem(
        orderId: _order.id,
        itemId: item.id,
        outOfStock: outOfStock,
        reason: outOfStock ? _missingReasons[item.id]?.wire : null,
      );
      if (!mounted) return;
      final updatedItems =
          _order.items.where((it) => it.id != item.id).toList();
      setState(() {
        _order = _order.copyWith(
          items: updatedItems,
          // Use the backend's authoritative discounted total — NOT
          // subtotal + delivery, which dropped any promo discount.
          totalAmount: res.totalAmount.toStringAsFixed(2),
        );
      });
      _timelineKey.currentState?.refresh();
      if (mounted) {
        // Same reasoning as the quantity toast: state the action, not the
        // amount. The confirm dialog above still names the figure, because
        // there it is what the operator is agreeing to rather than a result.
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Убрали товар, возврат отправлен на обработку'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      final msg = e is OrdersApiException ? e.message : backendDetail(e);
      final code = e is OrdersApiException ? e.statusCode : backendStatus(e);
      if (isWeightAlreadySettledRefusal(code, msg)) {
        _showWeightSettledRefusal(msg);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось удалить товар')),
      );
    } finally {
      if (mounted) setState(() => _itemBusy.remove(item.id));
    }
  }

  /// «Проверьте наличие ▾» on a line (26.10).
  ///
  /// «В наличии» / «Сбросить ответ»: optimistic, reverted with a snackbar if
  /// the server refuses; the 8 s poll brings the truth either way.
  /// «Нет в наличии»: the existing out-of-stock flow, never a bare POST: it
  /// refunds or offers a replacement, and the hold it places is the «нет».
  Future<void> _answerStock(OrderItem item, StockAnswer answer) async {
    if (answer == StockAnswer.missing) {
      await _markMissing(item);
      return;
    }
    final before = item.stockCheck;
    if (before == null || _stockBusy.contains(item.id)) return;
    final present = answer == StockAnswer.present;
    final optimistic = present
        ? before.withLevel('confirmed')
        : before.withLevel(before.reasons.isEmpty ? 'ok' : 'check');

    void apply(StockCheck c) {
      _order = _order.copyWith(
        items: _order.items
            .map((it) => it.id == item.id ? it.copyWith(stockCheck: c) : it)
            .toList(),
      );
    }

    setState(() {
      _stockBusy.add(item.id);
      apply(optimistic);
    });
    _lastLocalWriteAt = DateTime.now();
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.setItemStockAnswer(
        orderId: _order.id,
        itemId: item.id,
        present: present ? true : null,
      );
      // The server's level wins; its reasons are not in this response, so the
      // line keeps the ones it had.
      if (mounted && res != null) setState(() => apply(before.withLevel(res.level)));
    } catch (e) {
      if (!mounted) return;
      setState(() => apply(before));
      // 409: another iPad already said «нет» for this line. Its answer
      // stands; show the line as the server has it now.
      final alreadyMissing = backendStatus(e) == 409;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(alreadyMissing
              ? 'Этот товар уже отмечен как отсутствующий'
              : 'Не удалось сохранить ответ'),
        ),
      );
      if (alreadyMissing) {
        _stockBusy.remove(item.id);
        unawaited(_refetchOrderNow());
      }
    } finally {
      if (mounted) setState(() => _stockBusy.remove(item.id));
    }
  }

  /// «Нет в наличии» from the dropdown: the same flow as the old «Нет в
  /// наличии — заменить» button (a replacement, or removal with a refund from
  /// inside the sheet). Without the substitution rollout for this manager,
  /// removal with a refund, behind its usual confirmation. Either way the
  /// server hides the product and records the «нет».
  Future<void> _markMissing(OrderItem item) async {
    if (_itemBusy.contains(item.id) || _subBusy.contains(item.id)) return;
    // Set BEFORE any dialog or sheet opens: a fast second pick from the menu
    // must not stack a second confirmation (each would act on its own).
    if (_markingMissing) return;
    _markingMissing = true;
    try {
      // 1.3.8 (2a): why it is missing, before today's flow.
      final reason = await askMissingReason(context, item);
      if (reason == null || !mounted) return;
      if (shouldAskCheckElsewhere(reason, item) && _checkElsewhereAsked.add(item.id)) {
        if (!await confirmCheckedElsewhere(context, item) || !mounted) return;
      }
      _missingReasons[item.id] = reason;
      // 257: the customer asked not to be called and not to get a
      // replacement: straight to removal (its usual confirmation).
      // mi07 (1.3.5): the line's own choice comes first (missingActionFor).
      final action = missingActionFor(
        orderChoice: _order.missingItemChoice,
        lineChoice: item.missingChoice,
        substitutionFlag: AdminFeatureFlags.instance.substitution,
      );
      if (action == MissingAction.pickSubstitute) {
        await _openSubstitutePicker(item, outOfStock: true);
      } else {
        await _removeOutOfStock(item);
      }
    } finally {
      _markingMissing = false;
    }
  }

  // True from a «Нет в наличии» pick until its flow (sheet, dialog, call)
  // is over.
  bool _markingMissing = false;

  /// 1.3.8 (2a): the reason picked for a line, sent with its out-of-stock
  /// removal; and the lines already asked «Проверьте склад» (once per line).
  final Map<int, MissingReason> _missingReasons = {};
  final Set<int> _checkElsewhereAsked = {};

  /// Out-of-stock removal of one line. The LAST line cannot be removed (the
  /// server refuses an empty order), and a plain cancel places no hold, so
  /// the product would stay on sale. There the order is cancelled with the
  /// product named, which places the hold (see [_cancelLastItemOutOfStock]).
  Future<void> _removeOutOfStock(OrderItem item) async {
    if (_order.items.length <= 1) {
      await _cancelLastItemOutOfStock(item);
    } else {
      await _removeItem(item, outOfStock: true);
    }
  }

  /// «Нет в наличии» on the only line: cancel the order with a full refund
  /// and hide the product.
  ///
  /// Through order-service's admin cancel, NOT a client-sized refund: the
  /// server computes what is still refundable (earlier line removals, quantity
  /// cuts, substitutions and weight settles refund without changing the
  /// status, so the app's refund history cannot know), uses its own stable
  /// key, releases stock and the promo, and places the hold for
  /// `oos_product_ids`. The dialog therefore names no amount.
  Future<void> _cancelLastItemOutOfStock(OrderItem item) async {
    // The cancel button's guards.
    if (_actionLoading || _handingOver || _saving) return;
    if (!_canCancel) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Нельзя удалить последний товар. Отмените заказ.'),
        ),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Нет в наличии'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              item.product.name ?? 'Товар ${item.productId}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            const Text(
              'Это последний товар в заказе. '
              'Отменить заказ с полным возвратом? '
              'Товар скроем у покупателей этого магазина, '
              'пока его не подтвердят на полке.',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(false),
            child: const Text('Назад'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red.shade700),
            onPressed: () => Navigator.of(c).pop(true),
            child: const Text('Отменить заказ'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _performCancel(
      reason: 'Нет в наличии',
      oosProductIds: [item.productId],
    );
  }

  Future<void> _setItemPicked(OrderItem item, bool picked) async {
    if (_pickBusy.contains(item.id)) return;
    setState(() => _pickBusy.add(item.id));
    _lastLocalWriteAt = DateTime.now();
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.setItemPicked(
        orderId: _order.id,
        itemId: item.id,
        picked: picked,
      );
      if (!mounted) return;
      final updatedItems = _order.items
          .map((it) => it.id == item.id
              ? it.copyWith(
                  pickedAt: res.pickedAt,
                  clearPickedAt: res.pickedAt == null,
                )
              : it)
          .toList();
      setState(() => _order = _order.copyWith(items: updatedItems));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось отметить товар')),
      );
    } finally {
      if (mounted) setState(() => _pickBusy.remove(item.id));
    }
  }


  /// Whether this order has any weight line at all. Drives «Сборка завершена»
  /// and the MEDIUM-2 refund-reason rule.
  bool get _hasWeightLines => _order.items.any((it) => it.isWeightLine);

  /// Weight lines with no scale reading yet. The settle POST refuses while any
  /// exist (409 weight_missing), so the button is disabled on the same
  /// condition rather than letting the operator submit a request the server
  /// will reject.
  List<OrderItem> get _unweighedLines =>
      _order.items.where((it) => it.isWeightLine && !it.isWeighed).toList();

  /// Whether the weights on this order have already been settled.
  ///
  /// The SERVER's `weight_settled` decides (UX review B7): it survives a
  /// reload and a second iPad, which `_settleResult` (this screen's memory)
  /// never did. `_settleResult` only covers the moment between this screen's
  /// own settle and the refetch. A missing key is unknown, not "unsettled",
  /// and then the screen behaves as before: settled only after its own settle.
  /// Either source can only FREEZE the fields, never re-open them.
  bool get _weightsSettled =>
      _order.weightSettled == true || _settleResult != null;

  /// Save the picker's scale reading for one line.
  ///
  /// Moves NO money. The refund is computed once, for the whole order, by
  /// [_settleWeights]; this only records the grams. The server refuses a weight
  /// that is too large for the line's cap (422 weight_out_of_range, which names
  /// the real maximum), so the reason is shown next to the field rather than in
  /// a passing snackbar — the operator needs it while re-entering the figure.
  Future<void> _setItemWeight(OrderItem item, int actualG) async {
    if (_weightBusy.contains(item.id)) return;
    setState(() {
      _weightBusy.add(item.id);
      _weightError.remove(item.id);
    });
    _lastLocalWriteAt = DateTime.now();
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.setItemWeight(
        orderId: _order.id,
        itemId: item.id,
        actualG: actualG,
      );
      if (!mounted) return;
      // Re-stamped on success: a poll GET that went out while this PUT was
      // in flight holds the pre-write reading and must not be applied.
      _lastLocalWriteAt = DateTime.now();
      final updatedItems = _order.items
          .map((it) => it.id == item.id
              ? it.copyWith(
                  actualG: res.actualG,
                  weighedAt: res.weighedAt,
                )
              : it)
          .toList();
      setState(() {
        _order = _order.copyWith(items: updatedItems);
        _weightPreview[item.id] = res.refundPreview;
      });
    } on OrdersApiException catch (e) {
      if (!mounted) return;
      if (isWeightAlreadySettledRefusal(e.statusCode, e.message)) {
        // Another iPad settled this order. No figure typed here can change
        // that, so say it plainly and reload: the fields freeze on the
        // server's weight_settled.
        _showWeightSettledRefusal(e.message);
        return;
      }
      // Kept beside the field, not just toasted: the operator is mid-edit and
      // the number they must change is in this message.
      setState(() => _weightError[item.id] = _weightFailureText(
          e, 'Не удалось сохранить вес. Попробуйте ещё раз.'));
    } catch (_) {
      if (!mounted) return;
      setState(() =>
          _weightError[item.id] = 'Не удалось сохранить вес. Проверьте связь.');
    } finally {
      if (mounted) setState(() => _weightBusy.remove(item.id));
    }
  }

  /// «Сборка завершена»: settle every weight line and send ONE refund.
  ///
  /// This is the only place weight money moves. The server is idempotent, so a
  /// repeat call refunds nothing new and reports the earlier figure — shown as
  /// such rather than as a second refund.
  Future<void> _settleWeights() async {
    if (_settleBusy) return;

    // The server refuses while a line is unweighed; say which, before asking.
    final missing = _unweighedLines;
    if (missing.isNotEmpty) {
      final names = missing
          .map((it) => it.product.name ?? 'Товар ${it.productId}')
          .take(3)
          .join(', ');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(missing.length == 1
              ? 'Укажите вес: $names'
              : 'Укажите вес для ${missing.length} позиций: $names'),
        ),
      );
      return;
    }

    // Irreversible: weights freeze and money goes back. Ask first, with the
    // figure, so a rushed tap mid-pick cannot settle the order.
    final ok = await confirmSettleWeights(
      context,
      estimateWeightRefund(
        _order.items,
        previews: _weightPreview,
        alreadyRefunded:
            double.tryParse(_order.weightRefundAmount ?? '') ?? 0,
      ),
    );
    if (ok != true || !mounted || _settleBusy) return;

    // What the capture could still return BEFORE this settle, for the
    // outcome text (a zero means «nothing left», not «lost refund»).
    final remainingBefore = refundCeiling(
      capturedAmount: _order.capturedAmount,
      totalAmount: _order.totalAmount,
      alreadyRefunded: _refunds.fold<double>(0.0, (s, r) => s + r.amount),
    ).remaining;

    setState(() => _settleBusy = true);
    _lastLocalWriteAt = DateTime.now();
    try {
      final repo = context.read<OrdersRepository>();
      final res = await repo.settleOrderWeight(orderId: _order.id);
      if (!mounted) return;
      _lastLocalWriteAt = DateTime.now();
      setState(() => _settleResult = res);
      await _refetchOrderNow();
      if (!mounted) return;
      _showSettleOutcome(res, remainingBefore);
    } on OrdersApiException catch (e) {
      if (!mounted) return;
      if (isWeightAlreadySettledRefusal(e.statusCode, e.message)) {
        _showWeightSettledRefusal(e.message);
        return;
      }
      // A 409 weight_missing means a line still has no weight. Refresh so the
      // picker sees the current truth, then say the server's reason.
      if (e.statusCode == 409) {
        await _refetchOrderNow();
        if (!mounted) return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_weightFailureText(
              e, 'Не удалось рассчитать вес. Попробуйте ещё раз.')),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось рассчитать вес. Проверьте связь.')),
      );
    } finally {
      if (mounted) setState(() => _settleBusy = false);
    }
  }

  void _showSettleOutcome(WeightSettleResult res, double remainingCapture) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
        settleOutcomeText(res, remainingCapture: remainingCapture),
      ),
    ));
  }

  /// Show a MONEY-path failure without leaking backend text, and without
  /// offering a retry the server has already refused.
  ///
  /// operatorSafeDetail existed and was wired at exactly one call site
  /// (_pickupAdvance). Refund and cancel, the two paths where staff read the
  /// message aloud to a customer standing in front of them, passed e.message
  /// straight through. That surfaced things like
  ///   "Refund 9000.00 exceeds remaining refundable 4000.00 (order total ...)"
  /// in English, above a «Повторить» button that replays the identical
  /// rejected request with the same idempotency key and fails identically,
  /// forever.
  ///
  /// A 409/404/400 is a decision, not a glitch: usually a colleague on another
  /// iPad got there first. The honest response is to refresh, not to retry.
  void _showMoneyPathError(
    OrdersApiException e,
    Future<void> Function() retry,
    String fallback,
  ) {
    final detail = operatorSafeDetail(e.message, e.statusCode);
    final code = e.statusCode;
    if (isWeightAlreadySettledRefusal(code, e.message)) {
      // Checked BEFORE the Russian-detail branch, which would offer
      // «Повторить» for a request the server refuses every time.
      _showWeightSettledRefusal(e.message);
    } else if (detail != null) {
      _showErrorWithRetry(detail, retry);
    } else if (code == 403) {
      // A refusal, not a failure. «Повторить» here can never succeed — the
      // server answers 403 every time, because the rule is about the operator's
      // ROLE or the order being closed, and neither changes by retrying.
      // Offering it teaches staff to distrust the button (they tap, it fails,
      // they tap again).
      //
      // The TEXT comes from the server, but ONLY when it is Russian. This one
      // method serves the refund, the cancel and the weight-difference paths and
      // the server's `detail` is already specific to each («Возврат по закрытому
      // заказу…» vs «Заказ уже закрыт: вес не меняется.») — but the server can
      // also answer 403 with English text ("Admin only"), and raw English must
      // never reach an operator. Anything without Cyrillic is replaced.
      //
      // Falls back to a sentence that is true for every caller here: it is the
      // admin's action now.
      final serverReason = (e.message).trim();
      _showError(
        _hasCyrillic(serverReason)
            ? serverReason
            : 'Действие доступно только администратору.',
      );
    } else if (code == 409 || code == 404 || code == 400) {
      // One 409 has its own wording: the server refuses a weight change or a
      // weight settle on a closed order with «Заказ уже закрыт: вес не
      // меняется.». Showing «Заказ уже изменился. Обновите экран.» told the
      // operator to reload, which cannot help — the rule is about the order
      // being closed, not about stale screen state.
      final msg = e.message.trim();
      _showError(
        msg.contains('вес не меняется')
            ? msg
            : 'Заказ уже изменился. Обновите экран.',
      );
    } else {
      _showErrorWithRetry(fallback, retry);
    }
  }

  /// What a weight PUT or settle failure says to the picker (review M4).
  ///
  /// The server's own Russian refusal when there is one (operatorSafeDetail:
  /// 4xx, Cyrillic), a Russian 403 as is («…доступен только администратору»),
  /// and otherwise the caller's Russian fallback. Never raw English such as
  /// "Cannot enter a weight in status=delivering".
  String _weightFailureText(OrdersApiException e, String fallback) {
    final detail = operatorSafeDetail(e.message, e.statusCode);
    if (detail != null) return detail;
    final msg = e.message.trim();
    if (e.statusCode == 403) {
      return _hasCyrillic(msg) ? msg : 'Действие доступно только администратору.';
    }
    return fallback;
  }

  /// True when the text contains Cyrillic, so it is safe to show an operator.
  ///
  /// A RANGE test, matching `operatorSafeDetail`'s own gate in api_errors.dart,
  /// not a word list: the server's copy is Russian («доступен только
  /// администратору»), but it can also answer 403 with English ("Admin only"),
  /// and raw English must never reach a store manager. Only the presence of
  /// Cyrillic is assumed; nothing else about the text is.
  static final RegExp _cyrillicRange = RegExp(r'[\u0400-\u04FF\u0500-\u052F]');

  static bool _hasCyrillic(String text) => _cyrillicRange.hasMatch(text);

  /// The confirm step after a 409 `refund_over_owed`, in the sheet's words.
  Future<bool?> _confirmOverOwedFromServer(RefundOverOwed n) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        key: const ValueKey('refund-over-owed-dialog'),
        title: const Text('Подтвердите возврат'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!isUneditedOrder(owed: n.owed, refunded: n.refunded)) ...[
                Text(
                  alreadyRefundedOfOwedText(refunded: n.refunded, owed: n.owed),
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              _OverOwedWarning(
                text: overOwedWarningFor(
                  owed: n.owed,
                  refunded: n.refunded,
                  excess: n.excess,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Возврат денег отменить нельзя.',
                style: TextStyle(color: Colors.red),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(false),
            child: const Text('Назад'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFC62828),
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(c).pop(true),
            child: Text(overOwedConfirmButtonText(n.requested)),
          ),
        ],
      ),
    );
  }

  Future<void> _refundOrder({
    required double amount,
    required String reason,
    required String idempotencyKey,
    List<int> oosProductIds = const [],
    bool? confirmOverOwed,
  }) async {
    HapticFeedback.mediumImpact();
    _noteRefundBaseline(idempotencyKey);
    _ownTerminalAt = DateTime.now(); // 77 critic LOW-1
    setState(() {
      _actionLoading = true;
      _error = null;
    });

    try {
      final repo = context.read<OrdersRepository>();
      // idempotencyKey is generated by the caller (the refund sheet) and
      // stays stable for the entire modal session — so any retry from
      // this _refundOrder (via _showErrorWithRetry below) reuses the
      // same key and the backend dedupes. Generating fresh here was
      // the bug that let triple-taps through as multiple refunds.
      final res = await repo.refundOrder(
        orderId: _order.id,
        amount: amount,
        reason: reason,
        idempotencyKey: idempotencyKey,
        oosProductIds: oosProductIds,
        confirmOverOwed: confirmOverOwed,
      );

      if (!mounted) return;
      if (!res.success) _ownTerminalAt = null; // 77 critic round 2
      if (res.success) {
        // Against the CAPTURED amount, for the same reason the sheet sizes the
        // refund against it: totalAmount has already been shrunk by any earlier
        // substitution refund, so a close-out compared against it looks like it
        // overshot and the order was labelled 'partially-refunded' when it was
        // fully refunded. Matches what the backend now writes.
        final orderTotal = refundCeiling(
          capturedAmount: _order.capturedAmount,
          totalAmount: _order.totalAmount,
          alreadyRefunded: 0.0,
        ).basis;
        // Compare the CUMULATIVE refunded amount (prior history + this one)
        // against it — a second partial refund that closes out the order must
        // flip it to 'refunded', not leave it stuck in 'partially-refunded'.
        // (Optimistic; the 8s poll reconciles anyway.)
        final priorRefunded =
            _refunds.fold<double>(0.0, (s, r) => s + r.amount);
        final newStatus = (priorRefunded + amount + 0.0001 >= orderTotal)
            ? 'refunded'
            : 'partially-refunded';
        setState(() {
          _order = _order.copyWith(status: newStatus);
          _startRefundWait(idempotencyKey);
        });
        _timelineKey.currentState?.refresh();
        // Refetch the history so the just-applied refund row appears
        // in the RefundHistorySection.
        _loadRefunds();
        // 1.3.1 review: and the order, so «Возвращено X из Y» moves now,
        // not at the next 8 s poll.
        unawaited(_refetchOrder());
        // Contract C: the server queued the refund, the bank has not answered
        // yet. Never «Возврат оформлен» here when the server can tell us more.
        if (_refundAwaiting) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text(kRefundPendingText)),
          );
          return;
        }
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message.isNotEmpty ? res.message : (res.success ? 'Возврат оформлен' : 'Не удалось оформить возврат'))),
      );
    } on RefundOverOwedException catch (e) {
      _ownTerminalAt = null; // refused, nothing applied (77 critic round 2)
      // 1.3.1: the server says this refund goes above what the customer is
      // owed (the data moved since the sheet opened, or an older summary).
      // Not an error: the same confirm step as the sheet, with the SERVER's
      // numbers. Confirming sends the same refund (same idempotency key, it
      // was refused, nothing was applied) with confirm_over_owed.
      if (!mounted) return;
      final go = await _confirmOverOwedFromServer(e.numbers);
      if (go != true || !mounted) return;
      await _refundOrder(
        amount: amount,
        reason: reason,
        idempotencyKey: idempotencyKey,
        oosProductIds: oosProductIds,
        confirmOverOwed: true,
      );
    } on OrdersApiException catch (e) {
      if (e.statusCode != null) _ownTerminalAt = null; // 77 critic round 2
      if (!mounted) return;
      _showMoneyPathError(
        e,
        () => _refundOrder(
          amount: amount,
          reason: reason,
          idempotencyKey: idempotencyKey,
          // A retry is the same refund: it must hide the same products.
          oosProductIds: oosProductIds,
          confirmOverOwed: confirmOverOwed,
        ),
        'Не удалось оформить возврат',
      );
    } catch (_) {
      if (!mounted) return;
      _showErrorWithRetry(
        'Не удалось оформить возврат',
        () => _refundOrder(
          amount: amount,
          reason: reason,
          idempotencyKey: idempotencyKey,
          // A retry is the same refund: it must hide the same products.
          oosProductIds: oosProductIds,
          confirmOverOwed: confirmOverOwed,
        ),
      );
    } finally {
      if (mounted) setState(() => _actionLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _order.items;
    final pickList = pickOrder(items); // 1.3.8 (4b)

    final storeState = context.watch<StoreCubit>().state;
    final StoreSelected? selectedStore = storeState is StoreSelected ? storeState : null;

    final cargoItems = items
        .map((it) => CargoItemDto(productId: it.productId, qty: it.qty))
        .toList();

    final totalAmount = _parseMoney(_order.totalAmount);

    return Scaffold(
      appBar: AppBar(
        title: Text('Заказ №${_order.id}'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.of(context).pop(_order),
        ),
      ),
      body: RefreshIndicator(
        // Pull-to-refresh re-pulls order, customer, and refund history
        // in one go. Awaits all three so the spinner sticks until every
        // panel has fresh data — no half-loaded states.
        onRefresh: _onPullToRefresh,
        child: ListView(
          // Forces RefreshIndicator to engage even on short orders that
          // wouldn't otherwise overflow the viewport.
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(16),
          children: [
          if (_canceledWhilePicking) ...[
            _CanceledWhilePickingBanner(orderId: _order.id),
            const SizedBox(height: 12),
          ],
          _StatusBadge(
            status: _order.status,
            fulfillmentType: _order.fulfillmentType,
          ),
          if (_order.hasAlcohol || _order.possibleDuplicateOf != null) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 6, children: [
              if (_order.hasAlcohol) const OrderFlagChip.alcohol(),
              if (_order.possibleDuplicateOf != null)
                OrderFlagChip.duplicate(_order.possibleDuplicateOf!),
            ]),
          ],
          if (_order.possibleDuplicateOf != null) ...[
            const SizedBox(height: 10),
            _DuplicateBanner(order: _order, onOpen: _openOtherOrder),
          ],
          // 1.3.0 S1: the one next step, right under the status — not three
          // screens below «Отменить заказ».
          ..._pickupHandoverBlock(context),
          if (_showReturnedCard) ...[
            const SizedBox(height: 12),
            ReturnedToStoreCard(
              info: _order.returnedToStore!,
              customerPhone: _customer?.phone,
              busy: _switchingPickup || _recalling || _actionLoading,
              onRedeliver: _deliveryUnavailable ? null : _confirmRedeliver,
              onSwitchToPickup:
                  _order.returnedToStore!.canSwitchToPickup ? _switchToPickup : null,
              onCancel: (_canCancel && !_handingOver && !_saving) ? _cancelOrder : null,
            ),
          ],
          // UX review H3 (S1): the items sit right under the next-step button,
          // with Покупатель / Сумма / Действия below — the picker no longer
          // scrolls past «Отменить заказ» to reach what they are picking.
          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 12),

          Row(
            children: [
              Expanded(
                child: Text(
                  'Товары',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Text(
                '${items.length} ${_pluralItems(items.length)}',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 13,
                ),
              ),
            ],
          ),
          if (!_itemsEditable) ...[
            const SizedBox(height: 4),
            Text(
              'Редактирование доступно только в статусах "Оплачен" и "В обработке"',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          // 1.3.6: lines the customer added after paying, on top, unmissable.
          if (items.any((it) => it.isAddedByCustomer)) ...[
            const SizedBox(height: 8),
            AddedByCustomerBlock(items: items),
          ],
          if (_itemsEditable) ...[
            const SizedBox(height: 8),
            _PickProgressBar(
              picked: items.where((it) => it.isPicked).length,
              total: items.length,
            ),
          ],
          const SizedBox(height: 8),
          // 1.3.8 (4b): pick order by catalog category (stand-in for the
          // aisle), stable; the server's order when no category is sent.
          ...pickList.indexed.map((e) {
            final (k, it) = e;
            final sorted = pickList;
            final cat = it.product.categoryName;
            final showCat = cat != null &&
                (k == 0 || sorted[k - 1].product.categoryName != cat);
            return Column(
                // Keyed by the line: removing a line above must not hand its
                // typed «Факт, г» (widget state) to the line that moves up.
                key: ValueKey(it.id),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (showCat)
                    Padding(
                      padding: const EdgeInsets.only(top: 8, bottom: 4),
                      child: Text(
                        cat,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  OrderItemCard(
                    item: it,
                    editable: _itemsEditable,
                    busy: _itemBusy.contains(it.id),
                    onQtyChange: (newQty) => _changeItemQty(it, newQty),
                    onRemove: () => _removeItem(it),
                    onPickedToggle: _itemsEditable
                        ? (v) => _setItemPicked(it, v)
                        : null,
                    pickedBusy: _pickBusy.contains(it.id),
                    // A weight line replaces the ± stepper with «Факт, г». The
                    // callback is null on a read-only order, which hides the
                    // field and shows the stored reading instead.
                    onWeightSet: (_itemsEditable && !_weightsSettled)
                        ? (g) => _setItemWeight(it, g)
                        : null,
                    weightBusy: _weightBusy.contains(it.id),
                    refundPreview: _weightPreview[it.id],
                    weightError: _weightError[it.id],
                    settled: _weightsSettled,
                    customerPhone: _customer?.phone,
                    // «Проверьте наличие ▾» only while the order is being
                    // picked (the same statuses as the «Собрано» tick);
                    // read-only after that.
                    onStockAnswer: _itemsEditable
                        ? (a) => _answerStock(it, a)
                        : null,
                    canMarkMissing:
                        _order.openSubstitutionForItem(it.id) == null,
                    stockBusy: _stockBusy.contains(it.id),
                  ),
                  SubstitutionItemRow(
                    order: _order,
                    item: it,
                    editable: _itemsEditable,
                    busy: _subBusy.contains(it.id),
                    onPropose: () => _openSubstitutePicker(it),
                    onCancel: (subId) => _cancelSubstitution(subId, it.id),
                  ),
                ],
              );
          }),

          // «Сборка завершена» — the ONE place weight money moves.
          //
          // Shown wherever the server would accept a settle (review H2), not
          // only while picking: an order moved on to delivery before settling
          // still owes the buffer back. Weight FIELDS stay editable only in
          // paid/processing; past that the readings are shown read-only.
          // On an ever-completed order only an admin gets the button.
          // Disabled until every line has a reading, because the server refuses
          // otherwise (409 weight_missing) and a control that submits a
          // known-rejected request teaches the operator to distrust it.
          if (_hasWeightLines && (_weightsSettled || _inWeightSettleStatus)) ...[
            const SizedBox(height: 12),
            _WeightSettleBar(
              busy: _settleBusy,
              settled: _weightsSettled,
              serverSettled: _order.weightSettled == true,
              weightRefundAmount: _order.weightRefundAmount,
              unweighedCount: _unweighedLines.length,
              weightLineCount:
                  _order.items.where((it) => it.isWeightLine).length,
              result: _settleResult,
              onSettle: _settleWeights,
              showCutHints: _itemsEditable,
              adminOnly: !_mayPressSettle,
            ),
          ],
          const SizedBox(height: 16),
          Text('Покупатель', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),

          if (_customerLoading) ...[
            const LinearProgressIndicator(minHeight: 2),
          ] else if (_customerLoadFailed) ...[
            Row(
              children: [
                const Icon(Icons.error_outline, size: 16, color: Colors.orange),
                const SizedBox(width: 4),
                const Expanded(
                  child: Text(
                    'Не удалось загрузить данные покупателя',
                    style: TextStyle(color: Colors.orange),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh, size: 18),
                  tooltip: 'Повторить',
                  onPressed: _loadCustomer,
                ),
              ],
            ),
          ] else ...[
            Text('Имя: ${_customer?.fullName ?? '—'}'),
            // Long-press to copy: managers without a paired iPhone can't
            // call directly, but they can paste into a separate device
            // or share via chat. Tap-to-copy is the lowest-friction
            // affordance and needs no extra dependency.
            GestureDetector(
              onLongPress: () => _copyToClipboard(
                _customer?.phone ?? '',
                label: 'Телефон',
              ),
              child: Text(
                'Телефон: ${(_customer?.phone.isNotEmpty == true) ? _customer!.phone : '—'}',
              ),
            ),
            if ((_customer?.email ?? '').trim().isNotEmpty)
              GestureDetector(
                onLongPress: () => _copyToClipboard(
                  _customer!.email!,
                  label: 'Email',
                ),
                child: Text('Email: ${_customer!.email}'),
              ),
          ],

          const SizedBox(height: 8),
          Builder(builder: (_) {
            // Strip empty / "None" / trailing-comma noise that older
            // customer addresses leave in the delivery_address field.
            // E.g. "Адырбекова 114, , , ," → "Адырбекова 114".
            final cleanedAddr = cleanDeliveryAddress(_order.deliveryAddress);
            // For самовывоз this field holds the STORE's address — where the
            // customer collects — not a customer address. Label it, or a
            // manager reads it as "the customer lives at our shop" and a picker
            // has no idea nobody is coming to deliver it.
            final label = _isPickup ? 'Самовывоз из' : 'Адрес';
            return GestureDetector(
              onLongPress: () =>
                  _copyToClipboard(cleanedAddr, label: label),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_isPickup) ...[
                    Container(
                      margin: const EdgeInsets.only(right: 8, top: 2),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.orange.shade50,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.orange.shade200),
                      ),
                      child: Text(
                        'САМОВЫВОЗ',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: Colors.orange.shade900,
                        ),
                      ),
                    ),
                  ],
                  Expanded(child: Text('$label: $cleanedAddr')),
                ],
              ),
            );
          }),
          if (_order.customerComment.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('Комментарий: ${_order.customerComment}'),
          ],
          // 257: what the customer wants done with a missing item.
          if (MissingItemChoice.label(_order.missingItemChoice) != null) ...[
            const SizedBox(height: 10),
            MissingItemChoiceBanner(choice: _order.missingItemChoice),
          ],
          const SizedBox(height: 12),
          Text('Сумма: ${formatTenge(totalAmount)}',
              style: const TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w700)),
          // The orders LIST already drops this line for самовывоз
          // (`orderRowDisplay.showsDeliveryFee`). Printing «Доставка: 0 ₸»
          // here, eight lines under a САМОВЫВОЗ badge, reproduced on the
          // detail screen exactly the misread the list fix was written to
          // prevent — and made the two screens disagree about one order.
          if (_isPickup)
            const Text('Самовывоз, доставки нет')
          else
            Text('Доставка: ${formatTenge(_parseMoney(_order.deliverySum))}'),
          // Which rail took the money. Deliberately AFTER the Сумма/Доставка
          // pair — the comment above spells out why those two must stay
          // adjacent, so this does not go between them.
          //
          // `payment_method` has carried `epay` since the Halyk rail went live
          // and the model parsed it all along, but nothing rendered it, so an
          // ePay order and a card order were indistinguishable here. The two
          // rails fail in different ways and a manager chasing a stuck refund
          // has to know which gateway to ask about.
          if (paymentMethodLabel(_order.paymentMethod) != null) ...[
            const SizedBox(height: 4),
            _PaymentMethodRow(method: _order.paymentMethod),
          ],
          // Customer-picked delivery slot or off-hours scheduled time.
          // Picker needs this to plan their day — when a customer chose
          // «к 17:00» from the in-app slot picker, the assembler must
          // see that target time prominently, not just on the orders
          // list. Format: "К доставке: 17:00 (Сегодня)".
          if (_order.scheduledForAt != null) ...[
            const SizedBox(height: 4),
            _ScheduledDeliveryRow(
              scheduledForAt: _order.scheduledForAt!,
              isPickup: _isPickup,
            ),
          ],
          // Off-hours SCHEDULED order: the row above only LABELS the
          // release time — this is the actual action that moves the order
          // into fulfillment now, instead of forcing the manager to open
          // the status dropdown and hand-pick «Оплачен». Only shown while
          // the order is still parked in `scheduled`.
          if (_order.status.toLowerCase() == 'scheduled') ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                // 1.3.0 S5: refused by the server right now (alcohol hours at a
                // 24/7 store) -> disabled, the reason shown under it.
                onPressed: (_releasing || _order.releaseBlockReason != null) ? null : _releaseOrder,
                icon: _releasing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.play_arrow_rounded, size: 20),
                label: const Text('Выпустить заказ'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFEE6F00),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _order.releaseBlockReason ??
                  (_order.releaseAt != null
                      ? 'Выпустится сам в ${_hhmm(_order.releaseAt!)}.'
                      : ''),
              style: TextStyle(
                fontSize: 13,
                fontWeight: _order.releaseBlockReason != null ? FontWeight.w600 : FontWeight.normal,
                color: _order.releaseBlockReason != null
                    ? const Color(0xFFC62828)
                    : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          // Packaging — picker needs to know exact bag count before they
          // start assembling the order. Big bag 30₸ (7+ items), medium
          // 15₸ (up to 6). Fields are nullable for orders created before
          // 2026-05-28 (no auto-packaging line back then). When the order
          // is still editable (paid/processing) we render the chip even
          // at 0/0 so the manager can override the heuristic (e.g. 7L of
          // glass juice doesn't fit a Medium and needs to be bumped).
          if ((_order.bigBagCount ?? 0) > 0 ||
              (_order.mediumBagCount ?? 0) > 0 ||
              _itemsEditable) ...[
            const SizedBox(height: 8),
            _buildPackagingChip(),
          ],
          const SizedBox(height: 16),

          if (selectedStore == null) ...[
            const Text('Магазин не выбран (или не загружены данные магазина).'),
          ] else if (_deliveryUnavailable) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              // TWO reasons reach this branch and they need DIFFERENT words.
              // `_deliveryUnavailable` was widened to include pickup, which
              // silently turned the existing money-dead copy into a lie on
              // 100% of самовывоз orders: a manager reading «Заказ завершён»
              // does not press «Выдан», so the order sits in ready-for-delivery
              // forever while the customer stands at the counter holding the
              // bag. It also flatly contradicted the «Готов к выдаче» badge
              // four rows above it.
              child: Text(
                _isPickup
                    ? 'Самовывоз: курьер не нужен, покупатель заберёт заказ в магазине.'
                    : 'Заказ завершён — доставка недоступна.',
                style: const TextStyle(fontSize: 13),
              ),
            ),
            // «Курьер не нужен» is true of every pickup order this build
            // creates, and it is the ONLY thing shown here — so a courier
            // dispatched by an older iPad, which does not know what pickup
            // is, would be invisible and unstoppable from an updated one.
            // Renders nothing unless such a claim actually exists.
            if (_isPickup) PickupStrayClaimPanel(orderId: _order.id),
          ] else ...[
            YandexDeliverySection(
              orderId: _order.id,
              storeId: _order.storeId,
              totalAmount: totalAmount,
              shippingLat: _order.shippingLat,
              shippingLng: _order.shippingLng,
              shippingAddress: cleanDeliveryAddress(_order.deliveryAddress),
              storeCoordinates: selectedStore.coordinates,
              storeAddress: selectedStore.storeAddress,
              items: cargoItems,
              customerPhone: _customer?.phone,
              customerName: (_customer == null) ? null : _customer!.fullName == '—' ? null : _customer!.fullName,
            ),
          ],

          // ---- САМОВЫВОЗ one-tap handover ---------------------------------
          // Sits ABOVE Действия on purpose. It used to live inside «Изменить
          // статус», which renders after Действия, so the first and largest
          // button a manager met on a ready-for-pickup order was the red
          // «Отменить заказ» — the one action that refunds the customer and
          // cannot be undone — while «Выдать заказ», the thing they open this
          // screen to do, was a scroll further down.
          //
          // Only for pickup, and deliberately NOT added for delivery even
          // though it would help there too: touching the live delivery path
          // to make it nicer is exactly the opportunistic change that turns a
          // safe feature into a regression.

          // Hide the whole Действия block when neither action makes sense
          // for the current status (e.g. canceled / refunded / payment-failed).
          // Previously the buttons showed on every order — tapping Отменить
          // on a refunded order returned a backend error.
          if (_canCancel || _canRefund || _refundIsAdminOnly) ...[
            const SizedBox(height: 16),
            const Divider(),
            const SizedBox(height: 12),
            Text('Действия', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Row(
              children: [
                if (_canCancel) ...[
                  Expanded(
                    child: OutlinedButton.icon(
                      // _handingOver / _saving too. «Выдать заказ» now sits
                      // directly above this button, and its only visible
                      // progress is an 18pt spinner inside its own icon —
                      // easy to miss with a customer in front of you. A
                      // manager who reads that as "stuck" and taps «Отменить»
                      // lands a cancel on an order that is completing, which
                      // refunds a customer who is holding the bag.
                      onPressed: (_actionLoading || _handingOver || _saving || _recalling)
                          ? null
                          : _cancelOrder,
                      icon: const Icon(Icons.close, size: 18),
                      label: _actionLoading
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Text('Отменить'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.red.shade700,
                        side: BorderSide(color: Colors.red.shade300),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                    ),
                  ),
                  if (_canRefund) const SizedBox(width: 12),
                ],
                if (_canRefund)
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: (_actionLoading ||
                              _refundSheetOpen ||
                              _handingOver ||
                              _saving ||
                              // UX review M4 (S3): explained AND disabled, not
                              // a sheet that ends in a 409.
                              unweighedWeightLines(_order) > 0)
                          ? null
                          : _openRefundSheet,
                      icon: const Icon(Icons.replay, size: 18),
                      label: (_actionLoading || _refundSheetLoading)
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Text('Возврат'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.orange.shade700,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                    ),
                  ),
                if (_refundIsAdminOnly)
                  Expanded(
                    child: Text(
                      'Возврат по закрытому заказу делает администратор',
                      key: const ValueKey('refund-admin-only'),
                      style: TextStyle(
                        fontSize: 13,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ],

          // 1.3.0 S3: say BEFORE the tap why a partial refund will be refused.
          if (_canRefund && unweighedWeightLines(_order) > 0) ...[
            const SizedBox(height: 8),
            Text(
              unweighedRefundHint(unweighedWeightLines(_order)),
              key: const ValueKey('refund-unweighed-hint'),
              style: const TextStyle(fontSize: 13, color: Color(0xFFE65100)),
            ),
          ],

          // 1.3.1: refunded against owed, from the server. Hidden on an older
          // server (no refund_summary) and on an order with nothing owed or
          // returned.
          if (_order.refundSummary?.hasAnything ?? false) ...[
            const SizedBox(height: 16),
            RefundSummaryBlock(summary: _order.refundSummary!),
          ],

          // Append-only refund history — only shows up when the order has
          // been refunded at least once. Each row shows the amount,
          // reason, who did it, and when. Useful for audit when multiple
          // partial refunds happen.
          // Contract C: what the bank said about the latest refund.
          if (_refundStateView != null) ...[
            const SizedBox(height: 16),
            _RefundStateLine(view: _refundStateView!),
          ],
          if (_orderEverRefunded) ...[
            const SizedBox(height: 16),
            _RefundHistorySection(
              items: _refunds,
              loading: _refundsLoading,
            ),
          ],


          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 12),

          OrderTimelineSection(key: _timelineKey, orderId: _order.id),

          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 12),

          // Status-change form. When the order is in a terminal state
          // (canceled / refunded / partially-refunded) the heading,
          // reason field, error display, and Save button are ALL hidden
          // — only a friendly "this order is done" message is shown.
          // Before: heading + dropdown hid, but reason field + Save
          // button sat orphaned looking like they could do something.
          Builder(builder: (context) {
            // Only offer transitions the backend will actually accept
            // from the current status. Previously the dropdown listed
            // EVERY status, so an admin could pick completed ->
            // pending-payment and get a silent rejection.
            final allowed = adminAllowedTransitionsFor(_order);
            final validStatuses = _statuses
                .where((s) => allowed.contains(s.statusName))
                .toList();

            if (allowed.isEmpty) {
              return Text(
                'Этот заказ завершён — изменение статуса недоступно.',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Изменить статус', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                // The САМОВЫВОЗ one-tap handover used to live here, under
                // «Изменить статус» and therefore BELOW «Отменить заказ».
                // It moved above the Действия block — see _pickupHandoverBlock.
                Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _selectedStatus,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Новый статус',
                      border: OutlineInputBorder(),
                    ),
                    items: validStatuses
                        .map((s) => DropdownMenuItem<String>(
                              value: s.statusName,
                              child: Text(orderStatusRu(
                                s.statusName,
                                fulfillmentType: _order.fulfillmentType,
                              )),
                            ))
                        .toList(),
                    onChanged: (_saving || _statusesLoading)
                        ? null
                        : (v) => setState(() => _selectedStatus = v),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: 'Обновить список статусов',
                  onPressed: _statusesLoading ? null : _loadStatuses,
                  icon: _statusesLoading
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child:
                              CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh),
                ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _reasonCtrl,
                  decoration: const InputDecoration(labelText: 'Причина (необязательно)', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
                if (_error != null) ...[
                  Text(_error!, style: const TextStyle(color: Colors.red)),
                  const SizedBox(height: 12),
                ],
                // A3: while any substitution is still awaiting the customer, the
                // order can't advance (backend blocks ready-for-delivery/
                // delivering + the last-line decline can auto-cancel). Show WHY
                // the control is disabled instead of letting the manager hit a
                // raw rejection.
                if (_order.hasOpenSubstitution) ...[
                  Row(
                    children: [
                      Icon(Icons.hourglass_top,
                          size: 16, color: Colors.orange.shade800),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Дождитесь ответа покупателя по замене — заказ нельзя двигать дальше',
                          style: TextStyle(
                              fontSize: 12.5, color: Colors.orange.shade900),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],
                SizedBox(
                  height: 48,
                  child: ElevatedButton(
                    // _handingOver too: without it, a manager who picked a
                    // status in the dropdown and then tapped the green button
                    // can still press Сохранить while the handover is in
                    // flight. Both POSTs read the same pre-write status
                    // server-side and both pass the transition check.
                    onPressed: (_saving ||
                            _handingOver ||
                            _order.hasOpenSubstitution)
                        ? null
                        : _changeStatus,
                    child: _saving
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Сохранить'),
                  ),
                ),
              ],
            );
          }),
        ],
      ),
      ),
    );
  }

  /// Pull-to-refresh handler. Re-loads order + customer + refund history
  /// in parallel and waits for all to finish so the RefreshIndicator
  /// spinner reflects actual data freshness, not just the order call.
  Future<void> _onPullToRefresh() async {
    await Future.wait([
      _pollOrder(),
      _loadCustomer(),
      if (_orderEverRefunded) _loadRefunds(),
    ]);
  }
}

/// Russian pluralisation for «товар». 1 товар / 2 товара / 5 товаров.
///
/// Worth doing properly: this sentence tells an operator how many products are
/// about to disappear from the shop, and «2 товаров» reads like a bug in the
/// very dialog that is asking them to trust the number.
String _tovarWord(int n) {
  final mod100 = n % 100;
  if (mod100 >= 11 && mod100 <= 14) return 'товаров';
  switch (n % 10) {
    case 1:
      return 'товар';
    case 2:
    case 3:
    case 4:
      return 'товара';
    default:
      return 'товаров';
  }
}

class _CancelPayload {
  final String? reason;
  _CancelPayload({this.reason});
}

class _RefundPayload {
  final double amount;
  final String reason;
  /// Products the operator marked as NOT ON THE SHELF. Empty for every reason
  /// other than «Нет в наличии». Catalog hides these from all customers until
  /// they are genuinely restocked, so they are the operator's explicit choice
  /// and never inferred from the amount.
  final List<int> oosProductIds;
  /// Idempotency key generated once when the refund sheet opens, used
  /// for the entire modal session. If the operator triple-taps "Оформить"
  /// (or re-opens the sheet by accident), the backend dedupes on this
  /// key and only the first POST applies. Without this we generated a
  /// fresh UUID per call and got duplicate refunds.
  final String idempotencyKey;
  /// 1.3.1: null = old server (key omitted); otherwise sent as is.
  final bool? confirmOverOwed;
  _RefundPayload({
    required this.amount,
    required this.reason,
    required this.idempotencyKey,
    this.oosProductIds = const [],
    this.confirmOverOwed,
  });
}

String _pluralItems(int n) {
  final mod10 = n % 10;
  final mod100 = n % 100;
  if (mod10 == 1 && mod100 != 11) return 'товар';
  if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) return 'товара';
  return 'товаров';
}

/// Append-only refund history. Reads /admin/orders/{id}/refunds and
/// renders newest-first. Loading state is a thin progress strip — the
/// section is non-critical so we never block the page on it.
/// One line under the actions: «Возврат в обработке», «Возврат оформлен» or
/// «Возврат требует проверки…», from the server's refund_state (contract C).
class _RefundStateLine extends StatelessWidget {
  final RefundStateView view;
  const _RefundStateLine({required this.view});

  @override
  Widget build(BuildContext context) {
    final (Color bg, Color fg, IconData icon) = switch (view.tone) {
      RefundStateTone.done => (
          const Color(0xFFE8F5E9),
          const Color(0xFF2E7D32),
          Icons.check_circle_outline,
        ),
      RefundStateTone.pending => (
          const Color(0xFFFFF8E1),
          const Color(0xFF8D6E00),
          Icons.hourglass_top,
        ),
      RefundStateTone.problem => (
          const Color(0xFFFFEBEE),
          const Color(0xFFC62828),
          Icons.error_outline,
        ),
    };
    return Container(
      key: const ValueKey('refund-state-line'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(icon, color: fg, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              view.text,
              style: TextStyle(color: fg, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _RefundHistorySection extends StatelessWidget {
  final List<RefundHistoryEntry> items;
  final bool loading;
  const _RefundHistorySection({required this.items, required this.loading});

  @override
  Widget build(BuildContext context) {
    final df = DateFormat('dd.MM.yyyy HH:mm');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'История возвратов',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (items.isNotEmpty) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.orange.shade100,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '${items.length}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.orange.shade900,
                  ),
                ),
              ),
            ],
          ],
        ),
        if (loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(minHeight: 2),
          ),
        if (!loading && items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(
              'Возвраты пока не зафиксированы.',
              style: TextStyle(color: Colors.grey.shade600),
            ),
          ),
        for (final r in items)
          Card(
            margin: const EdgeInsets.only(top: 8),
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: Colors.grey.shade300),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          formatTenge(r.amount),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: Colors.orange.shade900,
                          ),
                        ),
                      ),
                      Text(
                        df.format(r.createdAt.toLocal()),
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(r.reason),
                  if (r.createdBy != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      'Оформил: #${r.createdBy}',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Prominent colored status badge at the top of order detail — replaces
/// the old "Статус: X" plain text so admin can read order state from
/// across the room (iPad in the warehouse).
class _StatusBadge extends StatelessWidget {
  final String status;
  /// Drives the RU wording only. The colours stay keyed on the status code, so
  /// a самовывоз order at «Готов к выдаче» keeps the same teal a manager already
  /// reads as "ready", instead of being re-taught a second colour language.
  final String fulfillmentType;
  const _StatusBadge({required this.status, this.fulfillmentType = 'delivery'});

  // Maps the backend status code to a (background, foreground, icon) tuple.
  static const _colors = <String, ({Color bg, Color fg, IconData icon})>{
    'pending-payment': (bg: Color(0xFFFFF4E5), fg: Color(0xFFAD6800), icon: Icons.hourglass_empty),
    'paid':            (bg: Color(0xFFE3F2FD), fg: Color(0xFF1565C0), icon: Icons.payments_outlined),
    'processing':      (bg: Color(0xFFE8EAF6), fg: Color(0xFF283593), icon: Icons.inventory_2_outlined),
    'ready-for-delivery': (bg: Color(0xFFE0F7FA), fg: Color(0xFF006064), icon: Icons.local_shipping_outlined),
    'delivering':      (bg: Color(0xFFFFF8E1), fg: Color(0xFFE65100), icon: Icons.directions_bike),
    'delivered':       (bg: Color(0xFFE8F5E9), fg: Color(0xFF2E7D32), icon: Icons.check_circle_outline),
    'completed':       (bg: Color(0xFFE8F5E9), fg: Color(0xFF2E7D32), icon: Icons.check_circle),
    'canceled':        (bg: Color(0xFFFFEBEE), fg: Color(0xFFC62828), icon: Icons.cancel_outlined),
    'refunded':        (bg: Color(0xFFFCE4EC), fg: Color(0xFFAD1457), icon: Icons.replay),
    'partially-refunded': (bg: Color(0xFFFCE4EC), fg: Color(0xFFAD1457), icon: Icons.replay_circle_filled_outlined),
    'payment-failed':  (bg: Color(0xFFFFEBEE), fg: Color(0xFFC62828), icon: Icons.error_outline),
    'payment-timeout': (bg: Color(0xFFFFF4E5), fg: Color(0xFFAD6800), icon: Icons.timer_off_outlined),
    'scheduled':       (bg: Color(0xFFEDE7F6), fg: Color(0xFF4527A0), icon: Icons.schedule),
  };

  @override
  Widget build(BuildContext context) {
    final c = _colors[status.toLowerCase().trim()] ??
        (bg: Colors.grey.shade200, fg: Colors.grey.shade700, icon: Icons.help_outline);
    final theme = Theme.of(context);
    // Render as a row "Статус заказа: <chip>" instead of a full-width
    // rounded pill. The old design looked like a button — managers kept
    // tapping the pink "Полный возврат" expecting it to issue a refund.
    return Row(
      children: [
        Text(
          'Статус заказа: ',
          style: TextStyle(
            fontSize: 14,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        // Flexible: «Ошибка: курьер на самовывозе» is 28 chars, 40% longer than
        // the previous longest label. Unwrapped, it overflows in Split View or
        // at large text scale, i.e. the label added to make an impossible state
        // legible would be the one label that renders illegibly.
        Flexible(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: c.bg,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: c.fg.withValues(alpha: 0.25)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(c.icon, color: c.fg, size: 14),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  orderStatusRu(status, fulfillmentType: fulfillmentType),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.fg,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
          ),
        ),
      ],
    );
  }
}

class _PickProgressBar extends StatelessWidget {
  final int picked;
  final int total;

  const _PickProgressBar({required this.picked, required this.total});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fraction = total == 0 ? 0.0 : picked / total;
    final allDone = total > 0 && picked == total;
    final color = allDone ? Colors.green.shade600 : scheme.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                allDone ? Icons.check_circle : Icons.inventory_2_outlined,
                size: 18,
                color: color,
              ),
              const SizedBox(width: 8),
              Text(
                allDone ? 'Все товары собраны' : '$picked из $total собрано',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 6,
              backgroundColor: scheme.surface,
              valueColor: AlwaysStoppedAnimation(color),
            ),
          ),
        ],
      ),
    );
  }
}

class _PackagingDraft {
  final int big;
  final int medium;
  const _PackagingDraft({required this.big, required this.medium});
}

class _PackagingEditSheet extends StatefulWidget {
  final int initialBig;
  final int initialMedium;
  const _PackagingEditSheet({
    required this.initialBig,
    required this.initialMedium,
  });

  @override
  State<_PackagingEditSheet> createState() => _PackagingEditSheetState();
}

class _PackagingEditSheetState extends State<_PackagingEditSheet> {
  static const _bigPrice = 30;
  static const _mediumPrice = 15;

  late int _big = widget.initialBig;
  late int _medium = widget.initialMedium;

  void _bump(bool isBig, int delta) {
    setState(() {
      if (isBig) {
        _big = (_big + delta).clamp(0, 99);
      } else {
        _medium = (_medium + delta).clamp(0, 99);
      }
    });
  }

  bool get _changed =>
      _big != widget.initialBig || _medium != widget.initialMedium;

  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.of(context).viewInsets;
    final total = _big * _bigPrice + _medium * _mediumPrice;
    return Padding(
      padding: EdgeInsets.only(bottom: insets.bottom),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE5E7EB),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const Text(
                'Изменить пакеты',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              const Text(
                'Большой 30 ₸ · Средний 15 ₸',
                style: TextStyle(fontSize: 13, color: Color(0xFF6B7280)),
              ),
              const SizedBox(height: 18),
              _PackagingRow(
                label: 'Большой пакет',
                priceLabel: '30 ₸',
                count: _big,
                onMinus: () => _bump(true, -1),
                onPlus: () => _bump(true, 1),
              ),
              const SizedBox(height: 10),
              _PackagingRow(
                label: 'Средний пакет',
                priceLabel: '15 ₸',
                count: _medium,
                onMinus: () => _bump(false, -1),
                onPlus: () => _bump(false, 1),
              ),
              const SizedBox(height: 18),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF3E6),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Сумма за пакеты',
                        style: TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w500),
                      ),
                    ),
                    Text(
                      '$total ₸',
                      style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFEE6F00)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                      child: const Text('Отмена'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: _changed
                          ? () => Navigator.of(context).pop(
                                _PackagingDraft(big: _big, medium: _medium),
                              )
                          : null,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFEE6F00),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                      child: const Text(
                        'Сохранить',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PackagingRow extends StatelessWidget {
  final String label;
  final String priceLabel;
  final int count;
  final VoidCallback onMinus;
  final VoidCallback onPlus;
  const _PackagingRow({
    required this.label,
    required this.priceLabel,
    required this.count,
    required this.onMinus,
    required this.onPlus,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Text(priceLabel,
                  style: const TextStyle(
                      fontSize: 12, color: Color(0xFF6B7280))),
            ],
          ),
        ),
        _StepperBtn(icon: Icons.remove, onTap: count > 0 ? onMinus : null),
        SizedBox(
          width: 44,
          child: Center(
            child: Text(
              '$count',
              style: const TextStyle(
                  fontSize: 18, fontWeight: FontWeight.w700),
            ),
          ),
        ),
        _StepperBtn(icon: Icons.add, onTap: count < 99 ? onPlus : null),
      ],
    );
  }
}

class _StepperBtn extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onTap;
  const _StepperBtn({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Material(
      color: enabled ? const Color(0xFFFFF3E6) : const Color(0xFFF3F4F6),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: SizedBox(
          width: 38,
          height: 38,
          child: Icon(
            icon,
            size: 20,
            color: enabled ? const Color(0xFFEE6F00) : const Color(0xFFB7BBC2),
          ),
        ),
      ),
    );
  }
}

/// «К доставке: 17:00 (Сегодня)» row. Shown on order details whenever
/// «Оплата: Halyk ePay» — which rail actually took the money.
///
/// An unrecognised token is echoed verbatim and styled as unknown rather than
/// guessed at. Inventing «Карта» for a value we do not recognise reads as fact
/// and would send a manager to the wrong gateway during a refund.
class _PaymentMethodRow extends StatelessWidget {
  final String method;

  const _PaymentMethodRow({required this.method});

  @override
  Widget build(BuildContext context) {
    final label = paymentMethodLabel(method);
    if (label == null) return const SizedBox.shrink();
    final known = isKnownPaymentMethod(method);

    return Row(
      children: [
        const Text('Оплата: '),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: known ? Colors.blue.shade50 : Colors.grey.shade200,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: known ? Colors.blue.shade200 : Colors.grey.shade400,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: known ? Colors.blue.shade900 : Colors.grey.shade800,
            ),
          ),
        ),
      ],
    );
  }
}

/// the customer picked a specific delivery slot OR the order was
/// auto-scheduled for off-hours. Picker needs this front-and-center to
/// plan their batch order — the orders list shows it conditionally,
/// but most pickers spend time inside an individual order, so the
/// detail page needs it too.
class _ScheduledDeliveryRow extends StatelessWidget {
  final DateTime scheduledForAt;

  /// Pickup orders inherit `scheduled_for_at` from the same off-hours rule as
  /// delivery (order-service `store_hours.py`), so a самовывоз placed at 22:30
  /// gets one. Labelling that «К доставке» told the manager a courier was
  /// involved, under a САМОВЫВОЗ badge. The time is right; only the noun was
  /// wrong.
  final bool isPickup;

  const _ScheduledDeliveryRow({
    required this.scheduledForAt,
    this.isPickup = false,
  });

  String _dayLabel(DateTime when) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final slotDay = DateTime(when.year, when.month, when.day);
    final diff = slotDay.difference(today).inDays;
    if (diff == 0) return 'Сегодня';
    if (diff == 1) return 'Завтра';
    return DateFormat('d MMM', 'ru').format(when);
  }

  @override
  Widget build(BuildContext context) {
    final local = scheduledForAt.toLocal();
    final hhmm = DateFormat('HH:mm').format(local);
    final day = _dayLabel(local);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF3E6),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFFFD9B0)),
      ),
      child: Row(
        children: [
          const Icon(Icons.schedule, size: 18, color: Color(0xFFEE6F00)),
          const SizedBox(width: 8),
          Text(
            isPickup ? 'К выдаче:' : 'К доставке:',
            style: const TextStyle(
              fontSize: 13,
              color: Color(0xFF6B7280),
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '$hhmm · $day',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: Color(0xFF111827),
            ),
          ),
        ],
      ),
    );
  }
}


/// «Сборка завершена» — settle every weight line and send ONE refund.
///
/// Presented as a guarded action rather than a bare button, because it is the
/// only control on this screen that moves weight money and it cannot be undone
/// by re-entering a weight (the server freezes weights once settled).
class _WeightSettleBar extends StatelessWidget {
  final bool busy;
  final bool settled;

  /// True when the server's `weight_settled` says so. Then the bar is a status
  /// line, «Расчёт выполнен · Возврат {amount}», with no button.
  final bool serverSettled;
  final String? weightRefundAmount;
  final int unweighedCount;
  final int weightLineCount;
  final WeightSettleResult? result;
  final VoidCallback onSettle;

  /// The cut rules only help while the knife is still out (paid/processing).
  final bool showCutHints;

  /// This user may not settle here (an ever-completed order, not an admin).
  /// A muted line replaces the button so the manager knows whom to ask.
  final bool adminOnly;

  const _WeightSettleBar({
    this.showCutHints = true,
    this.adminOnly = false,
    required this.busy,
    required this.settled,
    this.serverSettled = false,
    this.weightRefundAmount,
    required this.unweighedCount,
    required this.weightLineCount,
    required this.result,
    required this.onSettle,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canSettle = !settled && !busy && unweighedCount == 0;

    final String subtitle;
    if (serverSettled) {
      subtitle = settledBarText(weightRefundAmount);
    } else if (settled) {
      final r = result;
      if (r != null && r.wasAlreadySettled && r.refundAmount <= 0.005) {
        subtitle = 'Расчёт уже сделан: '
            '${formatTenge(r.alreadySettled.toStringAsFixed(2))}';
      } else if (r != null && r.refundAmount > 0.005) {
        subtitle = 'Возврат: ${formatTenge(r.refundAmount.toStringAsFixed(2))}';
      } else {
        subtitle = 'Расчёт по весу выполнен';
      }
    } else if (unweighedCount > 0) {
      subtitle = unweighedCount == 1
          ? 'Осталось взвесить 1 позицию из $weightLineCount'
          : 'Осталось взвесить $unweighedCount из $weightLineCount';
    } else {
      subtitle = 'Спишем по факту и вернём разницу';
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Весовые товары',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 14,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            key: const ValueKey('weight-settle-subtitle'),
            style: serverSettled
                ? TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  )
                : TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          // The two rules the picker needs while standing at the counter with
          // the knife. Both came from Кирилл 2026-10-07, and both were being
          // discovered only AFTER a wrong cut — the first as a refund nobody
          // expected, the second as a phone call nobody made. They belong here,
          // above the one button that settles the weight, because this is the
          // moment they apply.
          //
          // ONLY while unsettled (`!settled`): once the weight is calculated the
          // cut is already made, so the instruction cannot change anything and
          // just adds noise to a delivered order.
          //
          // Deliberately plain and permanent (a hint, not a validation error):
          // the field itself cannot enforce «не меньше заказа» — the app cannot
          // stop a hand — and a rule that only appears once violated is a rule
          // the picker learns by getting it wrong.
          if (!settled && showCutHints) ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.content_cut_outlined,
                  size: 15, color: scheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Отрежьте не меньше заказа и не больше чем на 5% сверху',
                  style: TextStyle(
                      fontSize: 12.5, color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.call_outlined,
                  size: 15, color: scheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Меньше 80% заказа: позвоните клиенту',
                  style: TextStyle(
                      fontSize: 12.5, color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
          ],
          if (!serverSettled && !settled && adminOnly) ...[
          const SizedBox(height: 10),
          Text(
            'Расчёт по закрытому заказу делает администратор',
            key: const ValueKey('settle-admin-only'),
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
          ] else if (!serverSettled) ...[
          const SizedBox(height: 10),
          FilledButton(
            onPressed: canSettle ? onSettle : null,
            child: busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(settled ? 'Расчёт выполнен' : 'Сборка завершена'),
          ),
          ],
        ],
      ),
    );
  }
}


/// «HH:MM» in Almaty (UTC+5, no DST) — the store's wall clock, not the iPad's.
String _hhmm(DateTime utc) {
  final t = utc.toUtc().add(const Duration(hours: 5));
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

/// 1.3.0 S6: the same customer has another active order placed within 3 h.
class _DuplicateBanner extends StatelessWidget {
  const _DuplicateBanner({required this.order, required this.onOpen});
  final Order order;
  final void Function(int orderId) onOpen;

  @override
  Widget build(BuildContext context) {
    final who = [
      if (order.customerFirstName != null) order.customerFirstName!,
      if (order.customerPhoneLast4 != null) '…${order.customerPhoneLast4}',
    ].join(', ');
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => onOpen(order.possibleDuplicateOf!),
      child: Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF3E0),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFFFB74D)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Icon(Icons.content_copy_rounded, size: 20, color: Color(0xFFE65100)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              'У этого покупателя уже есть заказ №${order.possibleDuplicateOf}. '
              'Позвоните покупателю${who.isEmpty ? '' : ' ($who)'} перед сборкой.',
              style: const TextStyle(fontSize: 14, height: 1.3),
            ),
            const SizedBox(height: 6),
            Text('Открыть заказ №${order.possibleDuplicateOf} ›',
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFFE65100))),
          ]),
        ),
      ]),
      ),
    );
  }
}


/// The typed refund amount, rounded to kopecks so the backend never receives
/// a float like 100.12345600001 from pasted text. Unparseable reads as 0.
double _parseRefundAmount(String text) {
  final raw = double.tryParse(text.trim().replaceAll(',', '.')) ?? 0.0;
  if (!raw.isFinite) return 0.0;
  return double.parse(raw.toStringAsFixed(2));
}

/// 1.3.1: «Это больше, чем клиенту положено вернуть, на N ₸», in the sheet and
/// in the confirm step after a 409.
class _OverOwedWarning extends StatelessWidget {
  final String text;
  const _OverOwedWarning({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('refund-over-owed-warning'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFFFEBEE),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          const Icon(Icons.warning_amber_rounded,
              color: Color(0xFFC62828), size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Color(0xFFC62828),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 1.3.1: «Клиенту вернётся N ₸» before a quantity cut or a removed line.
/// The line value the app already shows; the server may clamp it (a promo can
/// put the order total below it), which is why the toast after the edit still
/// names the action, not the money.
class _ItemRefundLine extends StatelessWidget {
  final Object amount;
  const _ItemRefundLine({required this.amount});

  @override
  Widget build(BuildContext context) {
    return Text(
      itemEditRefundText(amount),
      key: const ValueKey('item-edit-refund-line'),
      style: const TextStyle(
        fontSize: 17,
        fontWeight: FontWeight.w700,
        color: Color(0xFFE65100),
      ),
    );
  }
}

/// 1.3.4 (77) G8: red, first thing on the page, stays while the page is open.
class _CanceledWhilePickingBanner extends StatelessWidget {
  final int orderId;
  const _CanceledWhilePickingBanner({required this.orderId});

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('canceled-while-picking'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFEBEE),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE57373)),
      ),
      child: Row(children: [
        const Icon(Icons.block_rounded, color: Color(0xFFC62828), size: 24),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            canceledWhilePickingText(orderId),
            style: const TextStyle(
                fontSize: 16, fontWeight: FontWeight.w700, color: Color(0xFFB71C1C)),
          ),
        ),
      ]),
    );
  }
}
