import 'refund_state.dart';
import 'refund_summary.dart';
import 'returned_to_store.dart';
export 'returned_to_store.dart';


class OrdersPage {
  final Pagination pagination;
  final List<Order> items;

  OrdersPage({required this.pagination, required this.items});

  factory OrdersPage.fromJson(Map<String, dynamic> j) {
    return OrdersPage(
      // Guarded: a 200 response missing/odd `pagination` (error envelope,
      // partial body) used to throw `null as Map` and crash the orders
      // list. Pagination.fromJson null-defaults every field.
      pagination: Pagination.fromJson(
          (j['pagination'] as Map?)?.cast<String, dynamic>() ?? const {}),
      items: ((j['items'] as List?) ?? [])
          .cast<Map<String, dynamic>>()
          .map(Order.fromJson)
          .toList(),
    );
  }
}

class Pagination {
  final int page;
  final int pageSize;
  final int total;
  final int pages;
  final bool hasNext;
  final bool hasPrev;

  Pagination({
    required this.page,
    required this.pageSize,
    required this.total,
    required this.pages,
    required this.hasNext,
    required this.hasPrev,
  });

  factory Pagination.fromJson(Map<String, dynamic> j) => Pagination(
    page: j['page'] as int? ?? 1,
    pageSize: j['page_size'] as int? ?? 10,
    total: j['total'] as int? ?? 0,
    pages: j['pages'] as int? ?? 1,
    hasNext: j['has_next'] as bool? ?? false,
    hasPrev: j['has_prev'] as bool? ?? false,
  );
}

class Order {
  final int id;
  final int customerId;
  final String status;
  final String totalAmount;

  /// What was actually CHARGED, frozen by the backend at capture.
  ///
  /// [totalAmount] is NOT this. A substitution or an item edit rewrites
  /// totalAmount, so on a partially-refunded order it is already net of that
  /// refund — sizing "Осталось вернуть" as `totalAmount - alreadyRefunded`
  /// subtracts the same money twice and prefills the refund field short by
  /// exactly the earlier refund. That is how orders 392 and 424 were
  /// hand-refunded 20 ₸ and 55 ₸ light from this very screen.
  ///
  /// Null on orders captured before the backend column existed. Callers must
  /// fall back to [totalAmount], never treat null as zero.
  final String? capturedAmount;

  final String deliverySum;

  final double shippingLat;
  final double shippingLng;

  final int storeId;
  final String storeName;
  final String deliveryAddress;

  /// 'delivery' (courier) or 'pickup' (самовывоз).
  ///
  /// Defaults to delivery, so an order-service that predates this field — and
  /// every historical order — reads exactly as it does today.
  ///
  /// For a PICKUP order [deliveryAddress] holds the STORE's address, i.e. where
  /// the customer collects. Without this flag a manager reading that field
  /// would think the customer lives at the shop.
  final String fulfillmentType;
  final String customerComment;
  /// «Если товара нет в наличии» (257): call_then_replace | replace |
  /// remove; null on orders from older customer apps.
  final String? missingItemChoice;
  final String paymentMethod;
  final bool isPromo;

  /// The order WAS EVER completed (server-derived from the status history).
  ///
  /// NOT `status == 'completed'`: after a partial refund a completed order
  /// reads `partially-refunded`. This is what keeps «Возврат» hidden from a
  /// manager on a delivered order whose status no longer says "completed".
  /// False when the backend does not send the key.
  final bool closed;

  /// The picker FINISHED weighing this order (order-service
  /// `orders.weight_settled_at`). Null when the key is absent: a piece-only
  /// order, the list endpoint, or an older order-service. Null means UNKNOWN,
  /// never "not settled".
  final bool? weightSettled;

  /// 1.3.8 (4b): order-service os22 sends `ready_requires_picked: true` for
  /// stores in READY_REQUIRE_PICKED_STORE_IDS (owner 22.12: Фиркан only). Only
  /// then is «Заказ собран» blocked while lines are unticked. Absent or false =
  /// 1.3.7 behaviour (a hint, no block).
  final bool readyRequiresPicked;

  /// Money already returned for weight, settle + manual «Разница по весу», as
  /// the server's money string. Null when absent.
  final String? weightRefundAmount;

  /// Contract C (07.11): the latest payment-service refund_requests status for
  /// this order, `none | pending | deferred | done | failed | unknown`. Null
  /// when the key is absent (an older order-service): keep today's behaviour.
  final String? refundState;

  /// When [refundState] last changed, server clock. Null when absent.
  final DateTime? refundStateUpdatedAt;

  /// The server sends the `refund_state` KEY (contract C), even if its value
  /// is null. Present-but-null = payment-service did not answer in time; only
  /// a missing key means an older order-service.
  final bool refundStateSupported;
  final DateTime createdAt;
  final DateTime updatedAt;
  // Set only when status == 'scheduled'. ISO UTC string of the next
  // 09:00 Almaty boundary — surfaced on the Запланированные tab so a
  // manager can sort by urgency / see when each order would naturally
  // release. Parsed leniently; null on rows from before the feature.
  final DateTime? scheduledForAt;
  // When a самовывоз order stops being held for the customer. Sent by
  // order-service on both the list and the detail response, computed from the
  // same history row as the deadline the CUSTOMER sees, so the two can never
  // disagree about one bag. Never derive it here from a local "+24h": the hold
  // length is store policy and can change without an app release.
  //
  // Non-null only while a pickup order is actually waiting at the counter
  // (status ready_for_delivery). null on delivery orders, on every other
  // status, and on rows from before 2026-08-17.
  final DateTime? pickupHoldUntil;
  // Packaging — surfaced to the picker so they pack the right
  // bag count without guessing. Big bag = 30₸ (handles 7+ items),
  // medium bag = 15₸ (handles up to 6 items). Backend computes
  // counts in cart-service.checkout and stores them on the order;
  // admin just displays. null on legacy orders (before 2026-05-28).
  final int? bigBagCount;
  final int? mediumBagCount;
  final double? packagingSum;
  final List<OrderItem> items;

  // Item substitution ("Замена товара"). `substitutions` = full array on the
  // order-detail response; the two flags are the lightweight signals (also
  // present on list rows).
  final List<OrderSubstitution> substitutions;
  final bool hasPendingSubstitution;
  final DateTime? pendingSubstitutionExpiresAt;

  // 1.3.0 (order-service 019851d / db189f1, 12.11). Server facts, display only:
  // nothing here decides a status move or a refund — the server re-checks.
  /// "none" | "weak" | "strong" as cart stamped it; null = unknown (older order).
  final String? alcoholClass;
  /// When a `scheduled` order releases itself.
  final DateTime? releaseAt;
  /// Why «Выпустить» is refused RIGHT NOW (the server's own rule), null = allowed.
  final String? releaseBlockReason;
  /// A ready pickup order with alcohol outside its legal hours: when it may go.
  final String? handoverBlockReason;
  /// Another active order of the same customer placed within 3 h.
  final int? possibleDuplicateOf;
  final String? customerFirstName;
  final String? customerPhoneLast4;
  /// "slot" | "off_hours" | "alcohol"; null = never scheduled / unknown.
  final String? scheduledReason;
  /// 1.3.1: owed / refunded / pending from order-service; null on an older
  /// server, and then nothing built from it shows.
  final RefundSummary? refundSummary;
  /// 29.11 (nr29): «Клиент не ответил, заказ вернулся в магазин»; null = not
  /// such an order, an older server, or the switch is off.
  final ReturnedToStore? returnedToStore;

  bool get hasAlcohol => alcoholClass == 'weak' || alcoholClass == 'strong';

  Order({
    required this.id,
    required this.customerId,
    required this.status,
    required this.totalAmount,
    this.capturedAmount,
    required this.deliverySum,
    required this.shippingLat,
    required this.shippingLng,
    required this.storeId,
    required this.storeName,
    required this.deliveryAddress,
    this.fulfillmentType = 'delivery',
    required this.customerComment,
    this.missingItemChoice,
    required this.paymentMethod,
    required this.isPromo,
    this.closed = false,
    this.weightSettled,
    this.readyRequiresPicked = false,
    this.weightRefundAmount,
    this.refundState,
    this.refundStateUpdatedAt,
    this.refundStateSupported = false,
    required this.createdAt,
    required this.updatedAt,
    this.scheduledForAt,
    this.pickupHoldUntil,
    this.bigBagCount,
    this.mediumBagCount,
    this.packagingSum,
    required this.items,
    this.substitutions = const [],
    this.hasPendingSubstitution = false,
    this.pendingSubstitutionExpiresAt,
    this.alcoholClass,
    this.releaseAt,
    this.releaseBlockReason,
    this.handoverBlockReason,
    this.possibleDuplicateOf,
    this.customerFirstName,
    this.customerPhoneLast4,
    this.scheduledReason,
    this.refundSummary,
    this.returnedToStore,
  });

  /// True once a самовывоз order has sat past its hold deadline.
  ///
  /// This is the store's cue to act, not a state the backend tracks: Kiril
  /// confirmed on 2026-08-17 that at hour 25 the старший кассир phones the
  /// customer, and cancels only if they cannot be reached or decline. So an
  /// overdue order is still perfectly collectable, and nothing here may block
  /// the handover because of it.
  ///
  /// Comparing a possibly-UTC deadline against a local `now` is safe: Dart
  /// compares the underlying instants, not the wall-clock fields.
  ///
  /// GATED ON STATUS, and it has to be. `pickupHoldUntil` is server-derived and
  /// computed CONDITIONALLY on status, but the app mutates status locally and
  /// optimistically: handing over does `copyWith(status: 'completed')`, and
  /// cancel, refund and the dropdown save do the same. `copyWith` carries the
  /// deadline through unconditionally, so without this guard a just-handed-over
  /// bag keeps a live deadline.
  ///
  /// The detail page would hide that, because its 8s poll overwrites from server
  /// truth. The LIST does not poll at all, and the order popped back to it
  /// carries the stale field, so the row sits there telling the cashier to phone
  /// a customer who has already walked out with their bag. It would not heal
  /// until someone pulled to refresh.
  ///
  /// The status set mirrors `PICKUP_HOLD_STATUSES` in order-service
  /// (`app/domain/fulfillment_presentation.py`). If you change either side,
  /// change both, and this comment.
  static const Set<String> _pickupHoldStatuses = {
    'ready-for-delivery',
    'partially-refunded',
  };

  bool get isPickupOverdue {
    final until = pickupHoldUntil;
    if (until == null) return false;
    if (!_pickupHoldStatuses.contains(status.toLowerCase().trim())) return false;
    return DateTime.now().isAfter(until);
  }

  /// The open (still-awaiting-customer) proposal for [itemId], if any.
  OrderSubstitution? openSubstitutionForItem(int itemId) {
    for (final s in substitutions) {
      if (s.orderItemId == itemId && s.isOpen) return s;
    }
    return null;
  }

  /// True while ANY substitution is still awaiting the customer. Advancing the
  /// order to ready-for-delivery/delivering is blocked (backend + UI) until
  /// every proposal resolves.
  bool get hasOpenSubstitution => substitutions.any((s) => s.isOpen);

  /// Whether a pending replacement must keep the handover closed.
  ///
  /// [hasOpenSubstitution] alone is not enough, and the gap is not theoretical.
  /// The detail page is SEEDED from a list row, and the list endpoint does not
  /// populate `substitutions` at all — `list_orders_for_store` builds each row
  /// without them. So on the seed the array is empty and `hasOpenSubstitution`
  /// is false no matter the truth, which left the one-tap «Заказ собран» (no
  /// confirmation dialog) live until the first fetch returned. One tap there
  /// tells a customer their order is ready while they are still being asked to
  /// approve a replacement item.
  ///
  /// The list DOES send `has_pending_substitution`, which was parsed and then
  /// read by nothing. So: trust the array when we have one, because it is
  /// authoritative and goes false the moment the customer answers; fall back to
  /// the flag only when the array is absent, which is exactly the seed. Reading
  /// the flag unconditionally would risk the opposite failure — a stale true
  /// freezing the button forever with no way back.
  bool get substitutionBlocksHandover =>
      substitutions.isEmpty ? hasPendingSubstitution : hasOpenSubstitution;

  /// A non-empty trimmed string, else null (1.3.0 keys).
  static String? _str(dynamic v) {
    if (v is! String) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }

  static double _toDouble(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString()) ?? 0.0;
  }

  factory Order.fromJson(Map<String, dynamic> j) => Order(
    id: j['id'] as int? ?? 0,
    customerId: j['customer_id'] as int? ?? 0,
    status: j['status'] as String? ?? '',
    totalAmount: j['total_amount']?.toString() ?? '0',
    // Absent on older backends and null on orders that were never captured —
    // both stay null here so the refund sheet can fall back to totalAmount.
    capturedAmount: j['captured_amount']?.toString(),
    deliverySum: j['delivery_sum']?.toString() ?? '0',
    shippingLat: _toDouble(j['shipping_lat']),
    shippingLng: _toDouble(j['shipping_lng']),
    storeId: j['store_id'] as int? ?? 0,
    storeName: j['store_name'] as String? ?? '',
    deliveryAddress: j['delivery_address'] as String? ?? '',
    // `is String` rather than `as String?`: a cast throws on any non-string,
    // and this is the field that decides whether courier controls appear. It
    // must never be the reason an order screen fails to open.
    fulfillmentType: (j['fulfillment_type'] is String) &&
            (j['fulfillment_type'] as String).trim().toLowerCase() == 'pickup'
        ? 'pickup'
        // Anything else — absent, null, unrecognised, or from an older
        // order-service — is a courier delivery. Never guess pickup: a wrongly
        // "pickup" order would have its courier controls hidden and would
        // simply never be delivered.
        : 'delivery',
    customerComment: j['customer_comment'] as String? ?? '',
    missingItemChoice: j['missing_item_choice'] as String?,
    paymentMethod: j['payment_method'] as String? ?? '',
    isPromo: j['is_promo'] as bool? ?? false,
    // Server-derived: the order WAS EVER completed. Defaults to false when the
    // key is absent (older order-service), which is the SAFE default here — a
    // missing flag must not hide the refund button from a manager on a live
    // order. The server still refuses a closed-order refund with a 403, so a
    // wrong "false" costs a failed tap, never a wrong refund.
    closed: j['closed'] as bool? ?? false,
    // `is bool`, not a cast: a malformed value must read as unknown, never
    // crash the order screen.
    weightSettled: j['weight_settled'] is bool ? j['weight_settled'] as bool : null,
    readyRequiresPicked: j['ready_requires_picked'] == true,
    weightRefundAmount: j['weight_refund_amount']?.toString(),
    refundState: normaliseRefundState(j['refund_state']),
    refundStateSupported: j.containsKey('refund_state'),
    refundStateUpdatedAt: j['refund_state_updated_at'] == null
        ? null
        : DateTime.tryParse(j['refund_state_updated_at'].toString()),
    createdAt: DateTime.tryParse(j['created_at']?.toString() ?? '') ?? DateTime.now(),
    updatedAt: DateTime.tryParse(j['updated_at']?.toString() ?? '') ?? DateTime.now(),
    pickupHoldUntil: j['pickup_hold_until'] != null
        ? DateTime.tryParse(j['pickup_hold_until'].toString())
        : null,
    scheduledForAt: j['scheduled_for_at'] != null
        ? DateTime.tryParse(j['scheduled_for_at'].toString())
        : null,
    bigBagCount: j['big_bag_count'] as int?,
    mediumBagCount: j['medium_bag_count'] as int?,
    packagingSum: j['packaging_sum'] != null
        ? _toDouble(j['packaging_sum'])
        : null,
    items: ((j['items'] as List?) ?? [])
        .cast<Map<String, dynamic>>()
        .map(OrderItem.fromJson)
        .toList(),
    substitutions: ((j['substitutions'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => OrderSubstitution.fromJson(m.cast<String, dynamic>()))
        .toList(),
    hasPendingSubstitution: j['has_pending_substitution'] as bool? ?? false,
    pendingSubstitutionExpiresAt: j['pending_substitution_expires_at'] == null
        ? null
        : DateTime.tryParse(j['pending_substitution_expires_at'].toString()),
    // 1.3.0 keys: `is` checks, never casts — a malformed value reads as unknown
    // and must never be the reason an order screen fails to open.
    alcoholClass: _str(j['alcohol_class']),
    releaseAt: j['release_at'] == null ? null : DateTime.tryParse(j['release_at'].toString()),
    releaseBlockReason: _str(j['release_block_reason']),
    handoverBlockReason: _str(j['handover_block_reason']),
    possibleDuplicateOf: j['possible_duplicate_of'] is int ? j['possible_duplicate_of'] as int : null,
    customerFirstName: _str(j['customer_first_name']),
    customerPhoneLast4: _str(j['customer_phone_last4']),
    scheduledReason: _str(j['scheduled_reason']),
    refundSummary: RefundSummary.tryParse(j['refund_summary']),
    returnedToStore: ReturnedToStore.tryParse(j['returned_to_store']),
  );

  Order copyWith({
    String? status,
    String? totalAmount,
    List<OrderItem>? items,
    int? bigBagCount,
    int? mediumBagCount,
    double? packagingSum,
    List<OrderSubstitution>? substitutions,
    bool? hasPendingSubstitution,
  }) =>
      Order(
        id: id,
        customerId: customerId,
        status: status ?? this.status,
        totalAmount: totalAmount ?? this.totalAmount,
        // Deliberately NOT overridable. The captured amount is immutable by
        // definition; an item edit that returns a new totalAmount must never
        // be able to move it, or the refund ceiling drifts with the order.
        capturedAmount: capturedAmount,
        deliverySum: deliverySum,
        shippingLat: shippingLat,
        shippingLng: shippingLng,
        storeId: storeId,
        storeName: storeName,
        deliveryAddress: deliveryAddress,
        // MUST be carried. The constructor DEFAULTS this to 'delivery', so
        // omitting it here does not fail loudly — it silently converts a
        // самовывоз order into a courier one. `_order = _order.copyWith(status: …)`
        // runs immediately after a manager saves a status change
        // (order_details_page.dart:457), so the bug would fire on the single
        // most common action in the flow: courier controls reappear, the badge
        // reverts to «Готов к доставке», and «В пути» becomes selectable again
        // on an order the customer is walking to collect.
        //
        // Deliberately NOT exposed as a copyWith parameter. How an order is
        // fulfilled is decided at checkout and is never a local edit.
        fulfillmentType: fulfillmentType,
        customerComment: customerComment,
        missingItemChoice: missingItemChoice,
        paymentMethod: paymentMethod,
        isPromo: isPromo,
        // Deliberately NOT overridable, same reasoning as capturedAmount: it is
        // derived from the status HISTORY, which no client mutation can change.
        // An optimistic `copyWith(status: ...)` would otherwise reset it to
        // false and re-offer «Возврат» to a manager on a closed order.
        closed: closed,
        // Server facts, carried: an optimistic status or item edit must not
        // make a settled order look unsettled and re-open the weight fields.
        weightSettled: weightSettled,
        readyRequiresPicked: readyRequiresPicked,
        weightRefundAmount: weightRefundAmount,
        // Server facts, carried: an optimistic status change after a refund
        // must not erase what the bank said.
        refundState: refundState,
        refundStateUpdatedAt: refundStateUpdatedAt,
        refundStateSupported: refundStateSupported,
        createdAt: createdAt,
        updatedAt: updatedAt,
        scheduledForAt: scheduledForAt,
        pickupHoldUntil: pickupHoldUntil,
        bigBagCount: bigBagCount ?? this.bigBagCount,
        mediumBagCount: mediumBagCount ?? this.mediumBagCount,
        packagingSum: packagingSum ?? this.packagingSum,
        items: items ?? this.items,
        substitutions: substitutions ?? this.substitutions,
        hasPendingSubstitution:
            hasPendingSubstitution ?? this.hasPendingSubstitution,
        pendingSubstitutionExpiresAt: pendingSubstitutionExpiresAt,
        // Server facts, carried (an optimistic status edit must not erase them;
        // the next poll replaces them with the server's current answer).
        alcoholClass: alcoholClass,
        releaseAt: releaseAt,
        releaseBlockReason: releaseBlockReason,
        handoverBlockReason: handoverBlockReason,
        possibleDuplicateOf: possibleDuplicateOf,
        customerFirstName: customerFirstName,
        customerPhoneLast4: customerPhoneLast4,
        scheduledReason: scheduledReason,
        refundSummary: refundSummary,
        returnedToStore: returnedToStore,
      );
}

/// A manager's proposed replacement for an out-of-stock order item, awaiting
/// the customer's accept/decline. Mirrors the order-service
/// order_item_substitutions row surfaced on the order-detail response.
class OrderSubstitution {
  final int id;
  final int orderItemId;
  final String status; // proposed | accepted | declined | expired | canceled
  final int originalProductId;
  final String originalPrice;
  final int originalQty;
  final int substituteProductId;
  final String substituteName;
  final String substitutePrice;
  final int substituteQty;
  final String? managerNote;
  final String? refundAmount;
  final DateTime? expiresAt;
  final DateTime? respondedAt;

  OrderSubstitution({
    required this.id,
    required this.orderItemId,
    required this.status,
    required this.originalProductId,
    required this.originalPrice,
    required this.originalQty,
    required this.substituteProductId,
    required this.substituteName,
    required this.substitutePrice,
    required this.substituteQty,
    this.managerNote,
    this.refundAmount,
    this.expiresAt,
    this.respondedAt,
  });

  bool get isOpen => status == 'proposed';

  static int _i(dynamic v) =>
      v is int ? v : int.tryParse(v?.toString() ?? '') ?? 0;

  factory OrderSubstitution.fromJson(Map<String, dynamic> j) =>
      OrderSubstitution(
        id: _i(j['id']),
        orderItemId: _i(j['order_item_id']),
        status: j['status'] as String? ?? '',
        originalProductId: _i(j['original_product_id']),
        originalPrice: j['original_price']?.toString() ?? '0',
        originalQty: _i(j['original_qty']),
        substituteProductId: _i(j['substitute_product_id']),
        substituteName: j['substitute_name'] as String? ?? '',
        substitutePrice: j['substitute_price']?.toString() ?? '0',
        substituteQty: _i(j['substitute_qty']),
        managerNote: j['manager_note'] as String?,
        refundAmount: j['refund_amount']?.toString(),
        expiresAt: j['expires_at'] == null
            ? null
            : DateTime.tryParse(j['expires_at'].toString()),
        respondedAt: j['responded_at'] == null
            ? null
            : DateTime.tryParse(j['responded_at'].toString()),
      );
}

/// A candidate substitute from catalog `/products/similar-products`
/// (ProductResponse), filtered ≤ the OOS item's price. Shown in the
/// admin picker sheet.
class SimilarProduct {
  final int id; // product_id
  final String name;
  final double price;
  final double? salePrice;
  final bool onSale;
  final bool inStock;
  final String? imageUrl;

  /// 257 (weighed replacements): «weight» for goods sold by weight; then
  /// [price] is per [unitG] grams and [pricePerKg] is the sale-aware kilo price.
  final String? sellBy;
  final int? unitG;
  final double? pricePerKg;

  /// Set for a vendor's (F-Mart Fresh) product. The store does not hold
  /// those, so the picker never offers them (257 review: the X-App-Build
  /// header also opens the vendor gate).
  final int? vendorId;

  bool get isWeighed => sellBy == 'weight';

  SimilarProduct({
    required this.id,
    required this.name,
    required this.price,
    this.salePrice,
    required this.onSale,
    required this.inStock,
    this.imageUrl,
    this.sellBy,
    this.unitG,
    this.pricePerKg,
    this.vendorId,
  });

  /// Effective sell price = sale price when on sale, else base price. This is
  /// the number the backend refunds against, so it's what the manager sees.
  double get effectivePrice =>
      (onSale && salePrice != null && salePrice! > 0) ? salePrice! : price;

  static double _d(dynamic v) =>
      v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '') ?? 0.0;
  static int _i(dynamic v) =>
      v is int ? v : int.tryParse(v?.toString() ?? '') ?? 0;

  factory SimilarProduct.fromJson(Map<String, dynamic> j) => SimilarProduct(
        id: _i(j['id'] ?? j['product_id']),
        name: j['name'] as String? ?? '',
        price: _d(j['price']),
        salePrice: j['sale_price'] == null ? null : _d(j['sale_price']),
        onSale: j['on_sale'] as bool? ?? false,
        inStock: j['in_stock'] as bool? ?? false,
        imageUrl: j['image_url'] as String?,
        sellBy: j['sell_by'] as String?,
        unitG: j['unit_g'] == null ? null : _i(j['unit_g']),
        pricePerKg: j['price_per_kg'] == null ? null : _d(j['price_per_kg']),
        vendorId: j['vendor_id'] == null ? null : _i(j['vendor_id']),
      );
}



/// «Проверьте наличие» (26.10): order-service's verdict for one line, from
/// what the shelf had BEFORE this order (not the stock left after it) and from
/// what we know is unreliable. Null on an older server: the badge then reads
/// the catalog's in_stock exactly as before.
class StockCheck {
  /// "ok" | "check" | "confirmed" | "missing"
  final String level;
  final List<String> reasons;

  const StockCheck({required this.level, this.reasons = const []});

  bool get needsCheck => level == 'check';
  bool get confirmed => level == 'confirmed';
  bool get missing => level == 'missing';

  /// Nobody has answered for this line yet («ok» or «check»): the dropdown
  /// reads «Проверьте наличие».
  bool get unanswered => !confirmed && !missing;

  /// The same line with another level, keeping the reasons (the stock-answer
  /// response sends none, and the hint must survive a «Сбросить ответ»).
  StockCheck withLevel(String l) => StockCheck(level: l, reasons: reasons);

  static StockCheck? tryParse(dynamic v) {
    if (v is! Map) return null;
    final level = v['level'];
    if (level is! String || level.isEmpty) return null;
    final raw = v['reasons'];
    return StockCheck(
      level: level,
      reasons: raw is List ? raw.whereType<String>().toList(growable: false) : const [],
    );
  }
}

class OrderItem {
  final int id;
  final int productId;
  final int qty;
  final String price;
  final String total;
  final ProductInfo product;
  final DateTime? pickedAt;

  // ── Weight-step snapshot (spec §14.1). Null on every piece line and on
  // every line written before the feature shipped, so an existing reader sees
  // only new nulls. Money arrives as strings, like price/total.
  final int? unitG;
  final String? pricePerKg;
  final int? orderedG;
  final String? bufferAmount;
  final int? chargedGCap;
  final int? actualG;
  final DateTime? weighedAt;
  final String? uom;
  final StockCheck? stockCheck;

  /// mi07 (1.3.5): what the customer asked for THIS line if it is not on the
  /// shelf: 'replace' (заменить похожим) or 'remove' (убрать, не заменять).
  /// Null on old orders, old servers, and while the server switch is off; then
  /// the order-level [Order.missingItemChoice] applies exactly as in 1.3.4.
  final String? missingChoice;

  /// 1.3.6 «Добавлено клиентом» (order-service ao08): how many units of this
  /// line the customer ADDED to the paid order (an add-on, paid separately).
  /// 0 on every other line, old orders and old servers (key absent).
  final int addedQty;

  /// 1.3.8 (2a): the till sold this product in the last 2 days, so «Не нашёл»
  /// is more likely a wrong shelf than an empty one. Only `true` counts; the
  /// key is absent on today's server and while its switch is off.
  final bool tillSoldRecently;

  OrderItem({
    required this.id,
    required this.productId,
    required this.qty,
    required this.price,
    required this.total,
    required this.product,
    this.pickedAt,
    this.unitG,
    this.pricePerKg,
    this.orderedG,
    this.bufferAmount,
    this.chargedGCap,
    this.actualG,
    this.weighedAt,
    this.uom,
    this.stockCheck,
    this.missingChoice,
    this.addedQty = 0,
    this.tillSoldRecently = false,
  });

  bool get isPicked => pickedAt != null;

  /// The customer added (some of) this line after paying.
  bool get isAddedByCustomer => addedQty > 0;

  /// A step-weight line, decided by the snapshot being COMPLETE.
  ///
  /// This mirrors `is_weight_line` in order-service (`weight_settle.py:88`)
  /// exactly, and the parallel is load-bearing: the server decides which lines
  /// are weighed and refunded, so if the app disagreed, a picker could be shown
  /// a «Факт, г» box for a line the server refuses to weigh — or worse, be
  /// denied one for a line the server WILL refuse to settle without.
  ///
  /// The four fields are the whole test, and notably NOT `uom`: Fresh lines
  /// carry «кг» too and are sold in fixed half-kilo units with no buffer and no
  /// settlement, so keying on the unit string would offer a weight box for
  /// ordinary produce. A partial snapshot cannot occur (create_order validates
  /// all-or-nothing); if one ever appears it is treated as a piece line, which
  /// moves no money — the safe direction.
  bool get isWeightLine =>
      unitG != null &&
      pricePerKg != null &&
      orderedG != null &&
      chargedGCap != null;

  /// The scale reading, once entered. Null until the picker weighs it.
  bool get isWeighed => actualG != null;

  /// What removing this line refunds, as order-service computes it.
  ///
  /// A weight line returns everything charged for it, the base AND the 5%
  /// buffer (`weight_paid_line_total` in `remove_item`): 155 × 6 + 46 = 976,
  /// not 930. A piece line returns price × qty. The server also clamps to what
  /// is still refundable, so this is the figure before that clamp.
  double get removalRefund {
    final p = double.tryParse(price) ?? 0;
    final base = p * qty;
    if (!isWeightLine) return base;
    return base + (double.tryParse(bufferAmount ?? '') ?? 0);
  }

  factory OrderItem.fromJson(Map<String, dynamic> j) => OrderItem(
    id: j['id'] as int? ?? 0,
    productId: (j['product_id'] is int)
        ? (j['product_id'] as int)
        : int.tryParse(j['product_id']?.toString() ?? '0') ?? 0,
    qty: j['qty'] as int? ?? 0,
    price: j['price']?.toString() ?? '0',
    total: j['total']?.toString() ?? '0',
    product: ProductInfo.fromJson((j['product'] as Map?)?.cast<String, dynamic>() ?? {}),
    pickedAt: j['picked_at'] == null
        ? null
        : DateTime.tryParse(j['picked_at'].toString()),
    // Tolerant: a missing key, a JSON number, or a numeric string all read as
    // the same value. The server sends ints and money-as-strings today, but a
    // parse failure here must never blank a line or crash the screen.
    unitG: _asInt(j['unit_g']),
    pricePerKg: _moneyAsString(j['price_per_kg']),
    orderedG: _asInt(j['ordered_g']),
    bufferAmount: _moneyAsString(j['buffer_amount']),
    chargedGCap: _asInt(j['charged_g_cap']),
    actualG: _asInt(j['actual_g']),
    weighedAt: j['weighed_at'] == null
        ? null
        : DateTime.tryParse(j['weighed_at'].toString()),
    uom: j['uom']?.toString(),
    stockCheck: StockCheck.tryParse(j['stock_check']),
    missingChoice: parseLineMissingChoice(j['missing_choice']),
    addedQty: parseAddedQty(j['added_qty']),
    tillSoldRecently: j['till_sold_recently'] == true,
  );

  OrderItem copyWith({
    int? qty,
    String? total,
    DateTime? pickedAt,
    bool clearPickedAt = false,
    int? actualG,
    DateTime? weighedAt,
    StockCheck? stockCheck,
  }) =>
      OrderItem(
        id: id,
        productId: productId,
        qty: qty ?? this.qty,
        price: price,
        total: total ?? this.total,
        product: product,
        pickedAt: clearPickedAt ? null : (pickedAt ?? this.pickedAt),
        // Carried through deliberately: dropping these would make a re-priced
        // or re-quantified weight line silently stop being a weight line, and
        // its «Факт, г» box would vanish mid-pick.
        unitG: unitG,
        pricePerKg: pricePerKg,
        orderedG: orderedG,
        bufferAmount: bufferAmount,
        chargedGCap: chargedGCap,
        actualG: actualG ?? this.actualG,
        weighedAt: weighedAt ?? this.weighedAt,
        uom: uom,
        stockCheck: stockCheck ?? this.stockCheck,
        missingChoice: missingChoice,
        addedQty: addedQty,
        tillSoldRecently: tillSoldRecently,
      );
}

/// 1.3.6: items[].added_qty as the server sends it: a positive whole number,
/// else 0 (absent, null, negative, a string we cannot read).
int parseAddedQty(Object? v) {
  final n = v is num ? v.toInt() : int.tryParse(v?.toString() ?? '');
  return (n != null && n > 0) ? n : 0;
}

/// mi07: the per-line choice as the server sends it. Only 'replace' and
/// 'remove' are known; anything else (absent, null, a typo, a non-string)
/// reads as null, i.e. «no per-line choice», never as a guess.
String? parseLineMissingChoice(Object? v) {
  if (v is! String) return null;
  final t = v.trim();
  return (t == 'replace' || t == 'remove') ? t : null;
}

/// `int` from an int, a JSON double, or a numeric string. Null when absent or
/// unparseable — never a silent 0, which would read as a real weight.
int? _asInt(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.round();
  return int.tryParse(v.toString().trim());
}

/// Money as a string, the way price/total already arrive, so nothing here
/// introduces a float rounding difference against the server's figures.
String? _moneyAsString(Object? v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

class ProductInfo {
  final String? name;
  final String? sku;
  final String? imageUrl;
  final bool inStock;
  final bool onSale;

  /// 1.3.8 pick order: the catalog category (a stand-in for the aisle). Null
  /// on today's server (it does not send them yet); the list then keeps the
  /// server's order exactly as in 1.3.7.
  final int? categoryId;
  final String? categoryName;

  ProductInfo({
    required this.name,
    required this.sku,
    required this.imageUrl,
    required this.inStock,
    required this.onSale,
    this.categoryId,
    this.categoryName,
  });

  factory ProductInfo.fromJson(Map<String, dynamic> j) => ProductInfo(
    name: j['name'] as String?,
    sku: j['sku'] as String?,
    imageUrl: j['image_url'] as String?,
    inStock: j['in_stock'] as bool? ?? false,
    onSale: j['on_sale'] as bool? ?? false,
    categoryId: _asInt(j['category_id']),
    categoryName: (j['category_name'] is String &&
            (j['category_name'] as String).trim().isNotEmpty)
        ? (j['category_name'] as String).trim()
        : null,
  );
}

class NewOrderItem {
  final int id;
  final String status;
  final String? createdGmt;
  final String? createdLocal;
  final int storeId;
  final String? storeName;

  NewOrderItem({
    required this.id,
    required this.status,
    this.createdGmt,
    this.createdLocal,
    required this.storeId,
    this.storeName,
  });

  factory NewOrderItem.fromJson(Map<String, dynamic> j) => NewOrderItem(
    id: j['id'] as int? ?? 0,
    status: j['status'] as String? ?? '',
    createdGmt: j['created_gmt'] as String?,
    createdLocal: j['created_local'] as String?,
    storeId: j['store_id'] as int? ?? 0,
    storeName: j['store_name'] as String?,
  );
}

class NewOrdersResponse {
  final bool hasNew;
  final int storeId;
  final String sinceUsed; // ISO8601 UTC (Z)
  final int count;
  final List<NewOrderItem> orders;

  NewOrdersResponse({
    required this.hasNew,
    required this.storeId,
    required this.sinceUsed,
    required this.count,
    required this.orders,
  });

  factory NewOrdersResponse.fromJson(Map<String, dynamic> j) => NewOrdersResponse(
    hasNew: j['has_new'] as bool? ?? false,
    storeId: j['store_id'] as int? ?? 0,
    sinceUsed: j['since_used'] as String? ?? '',
    count: j['count'] as int? ?? 0,
    orders: ((j['orders'] as List?) ?? [])
        .cast<Map<String, dynamic>>()
        .map(NewOrderItem.fromJson)
        .toList(),
  );
}

class SimpleActionResponse {
  final bool success;
  final String message;

  SimpleActionResponse({required this.success, required this.message});

  factory SimpleActionResponse.fromJson(Map<String, dynamic> j) => SimpleActionResponse(
    success: j['success'] as bool? ?? false,
    message: j['message'] as String? ?? '',
  );
}


class OrderStatusDto {
  final int id;
  final String statusName;
  final DateTime createdAt;
  final DateTime? updatedAt;

  OrderStatusDto({
    required this.id,
    required this.statusName,
    required this.createdAt,
    this.updatedAt,
  });

  factory OrderStatusDto.fromJson(Map<String, dynamic> j) => OrderStatusDto(
    id: j['id'] as int? ?? 0,
    statusName: j['status_name'] as String? ?? '',
    createdAt: DateTime.tryParse(j['created_at']?.toString() ?? '') ?? DateTime.now(),
    updatedAt: DateTime.tryParse(j['updated_at']?.toString() ?? ''),
  );
}

class OrderStatusesResponse {
  final List<OrderStatusDto> items;

  OrderStatusesResponse({required this.items});

  factory OrderStatusesResponse.fromJson(Map<String, dynamic> j) => OrderStatusesResponse(
    items: ((j['items'] as List?) ?? [])
        .cast<Map<String, dynamic>>()
        .map(OrderStatusDto.fromJson)
        .toList(),
  );
}

const Map<String, String> kOrderStatusRu = {
  'pending-payment': 'Ожидает оплату',
  'paid': 'Оплачен',
  'processing': 'В обработке',
  'ready-for-delivery': 'Готов к доставке',
  'delivering': 'В пути',
  // NOTE: no 'delivered' — the backend OrderStatus enum has no such
  // status (the flow goes delivering -> completed). It was a phantom
  // key the two apps disagreed on.
  'completed': 'Завершён',
  'canceled': 'Отменён',
  'refunded': 'Полный возврат',
  'partially-refunded': 'Частичный возврат',
  'payment-failed': 'Карта отклонена',
  // Customer opened the bank 3DS page but never finished — the bank
  // never confirmed and never declined. No money captured. Distinct
  // from 'Карта отклонена' (active decline) and 'Отменён' (deliberate
  // cancellation) so managers know "customer wandered off mid-payment".
  'payment-timeout': 'Оплата не завершена',
  // Off-hours parked order. Customer already paid; awaits manager
  // Release in the Запланированные tab to enter the picking flow.
  'scheduled': 'Запланирован на утро',
};

/// Status labels that read WRONG on a самовывоз order.
///
/// Mirrors `PICKUP_STATUS_RU_MAP` in order-service
/// `app/domain/fulfillment_presentation.py`. Keep the two in step: the customer
/// is told «Готов к выдаче» by the push, so a manager reading «Готов к доставке»
/// on the same order is reading a different sentence about the same thing.
///
/// `delivering` is unreachable for pickup under the backend transition policy.
/// It is listed anyway so that if some other door ever parks a pickup order
/// there, the manager sees that it is WRONG rather than «В пути», which reads
/// as a courier calmly doing their job.
const Map<String, String> kPickupStatusRu = {
  'ready-for-delivery': 'Готов к выдаче',
  'completed': 'Выдан',
  'delivering': 'Ошибка: курьер на самовывозе',
};

/// RU label for a status.
///
/// The default argument keeps every existing call site byte-identical. The
/// dashboard aggregate and the status-filter sheet talk about statuses in the
/// abstract, with no order in hand, and must keep saying «Готов к доставке».
String orderStatusRu(String code, {String fulfillmentType = 'delivery'}) {
  // Normalized exactly as `adminAllowedTransitions` does. When these two
  // disagreed, a raw ' Pickup ' sent the TRANSITIONS down the pickup branch
  // while the LABELS stayed on delivery — a badge reading «Готов к доставке»
  // whose only dropdown option was «Завершён». Unreachable today because
  // Order.fromJson collapses the field first, but the two halves failed in
  // opposite directions, which is the worst way for a duplicate rule to rot.
  final key = code.toLowerCase().trim();
  if (fulfillmentType.toLowerCase().trim() == 'pickup') {
    final override = kPickupStatusRu[key];
    if (override != null) return override;
  }
  return kOrderStatusRu[key] ?? code;
}

/// Valid admin status transitions, mirrored from the backend
/// `StatusMachine.ADMIN_ALLOWED` (order-service status_machine.py).
/// The status dropdown filters to these so an admin can't pick an
/// invalid transition (e.g. completed -> pending-payment) and get a
/// silent backend rejection.
///
/// Refund targets ('refunded', 'partially-refunded') are intentionally
/// NOT listed here. Refunds can ONLY be applied through the refund
/// modal (_openRefundSheet → writes order_refunds row + moves money via
/// payment-service). Letting the admin pick "Частичный возврат" from
/// this dropdown changed only the status — no money moved, no refund
/// row recorded — and trapped the order in a terminal-looking state.
/// Caught 2026-05-20 during Kiril's live order test.
///
/// 'partially-refunded' allows forward progress so the admin can still
/// fulfill the remaining (non-refunded) items of the order.
///
/// 07.11 (HIGH-1): 'pending-payment' NEVER offers 'paid'. Only the bank (the
/// payment webhook, auto-heal, the ops «✅ Оплачен» button) may say money
/// landed. A manager who picked «Оплачен» on an order whose Halyk sheet was
/// abandoned sent goods out with no money. The only manual move INTO 'paid'
/// left is releasing a 'scheduled' order, which was paid before it was parked.
const Map<String, Set<String>> kAdminAllowedTransitions = {
  'pending-payment': {'payment-failed', 'canceled'},
  'paid': {'processing', 'canceled'},
  'processing': {'ready-for-delivery', 'canceled'},
  'ready-for-delivery': {'delivering'},
  'delivering': {'completed'},
  'completed': {},
  'payment-failed': {'canceled'},
  'payment-timeout': {'canceled'},
  'canceled': {},
  'partially-refunded': {'processing', 'ready-for-delivery', 'delivering', 'completed'},
  'refunded': {},
  // Release a scheduled order: manager picks "Оплачен" → backend fires
  // the normal PAID push to customer + picking flow starts. Cancel is
  // also allowed in case customer rings to back out overnight.
  'scheduled': {'paid', 'canceled'},
};

/// The single forward step a manager can take on a самовывоз order right now.
///
/// Pure data, no Flutter types, so the decision is unit-testable and the widget
/// only renders it. The alternative — an if/else chain inside a 2,000-line
/// build method — is how the wrong button ends up on the wrong status.
class PickupHandoverStep {
  final String toStatus;
  final String label;

  /// One line under the button saying what will happen. A manager pressing a
  /// button that messages the customer should know it does that BEFORE tapping.
  final String hint;

  /// Empty title = no confirmation dialog.
  final String confirmTitle;
  final String confirmBody;
  final String confirmAction;
  final String successText;

  const PickupHandoverStep({
    required this.toStatus,
    required this.label,
    required this.hint,
    required this.confirmTitle,
    required this.confirmBody,
    required this.confirmAction,
    required this.successText,
  });
}

/// Legal age for alcohol in Kazakhstan; the customer app gates the same
/// products as «21+».
const int kAlcoholLegalAge = 21;

/// 1.3.3 (76), UX review G6: the ID check line in the «Выдать заказ» confirm.
String alcoholIdCheckText() =>
    'В заказе алкоголь. Проверьте документ: покупателю должно быть не меньше '
    '$kAlcoholLegalAge года. Если документа нет или покупателю меньше '
    '$kAlcoholLegalAge года, алкоголь не выдавайте.';

/// The one-tap step for a pickup order at [status], or null if there isn't one.
///
/// Returns null for delivery orders by design: this button is pickup-only. The
/// same shortcut would help delivery too, but adding it there would be an
/// unrequested change to the live path that 446 real orders travel.
/// [ignoreOpenSubstitution] answers a different question: "would there be a
/// step here if the substitution were settled?". The UI needs it to tell two
/// cases apart that otherwise both return null — an order WAITING on the
/// customer's substitution answer, which deserves an explanation, and an order
/// where a handover simply does not apply (canceled, already collected), where
/// any message at all would be noise. Never pass true to decide whether the
/// button may be TAPPED.
PickupHandoverStep? pickupHandoverStep(
  Order o, {
  bool ignoreOpenSubstitution = false,
}) {
  if (o.fulfillmentType.toLowerCase().trim() != 'pickup') return null;

  // An open substitution freezes the order server-side; the caller also
  // disables the button, but returning a step here would still be a lie.
  if (o.substitutionBlocksHandover && !ignoreOpenSubstitution) return null;

  switch (o.status.toLowerCase().trim()) {
    case 'processing':
      return PickupHandoverStep(
        toStatus: 'ready-for-delivery',
        label: 'Заказ собран',
        hint: 'Покупатель получит уведомление, что заказ можно забирать.',
        // 1.3.8 (4b): «Готов» only when the bags are at the counter, the same
        // question as on delivery (it used to go without a confirmation).
        confirmTitle: kPackedQuestion,
        confirmBody: 'Заказ №${o.id}. Покупатель получит уведомление, что заказ можно забирать.',
        confirmAction: 'Да, на выдаче',
        successText: 'Заказ №${o.id} готов к выдаче',
      );
    // `partially-refunded` is NOT terminal, and on pickup it is the COMMON
    // case, not an edge case: ~10% of orders at this store lose an item to
    // phantom stock, so a bag waiting at the counter has often already had one
    // line refunded. Without this branch the green button vanished at exactly
    // the moment the customer was standing there, and the only remaining route
    // was the dropdown — three screens below «Отменить», which refunds in full.
    // The transition table already permits partially-refunded -> completed.
    case 'ready-for-delivery':
    case 'partially-refunded':
      // 1.3.3 (76), UX review G6: an alcohol order is handed over only after
      // the ID check. Text only: the server has no age field to verify.
      final alcohol = o.hasAlcohol;
      return PickupHandoverStep(
        toStatus: 'completed',
        label: 'Выдать заказ',
        hint: alcohol
            ? 'Алкоголь: проверьте документ, покупателю должно быть не меньше '
                '$kAlcoholLegalAge года. Сверьте имя и последние 4 цифры телефона выше.'
            : 'Сверьте имя и последние 4 цифры телефона выше.',
        // Confirmed: terminal, and it pushes «Заказ выдан» to the customer.
        confirmTitle: 'Выдать заказ №${o.id}?',
        confirmBody: '${alcohol ? '${alcoholIdCheckText()}\n\n' : ''}'
            'Покупатель получит уведомление, что заказ выдан. '
            'Отменить это действие нельзя.',
        confirmAction: alcohol ? 'Документ проверен, выдать' : 'Выдать',
        successText: 'Заказ №${o.id} выдан',
      );
    default:
      return null;
  }
}

/// Store app 1.3.0 S1: the ONE next step for any order, shown as a big button
/// under the status. Pickup keeps exactly [pickupHandoverStep]; this only adds
/// the two steps a delivery order (and a pickup order not yet accepted) never
/// had a button for. Every move goes through the server's own rules (weights,
/// open substitutions, alcohol hours) and a refusal is shown, not hidden.
PickupHandoverStep? orderNextStep(Order o, {bool ignoreOpenSubstitution = false}) {
  final st = o.status.toLowerCase().trim();
  if (st == 'paid') {
    return PickupHandoverStep(
      toStatus: 'processing',
      label: 'Принять заказ',
      hint: 'Покупатель увидит, что заказ собирают.',
      // No confirmation: accepting is the expected first tap on every order.
      confirmTitle: '',
      confirmBody: '',
      confirmAction: '',
      successText: 'Заказ №${o.id} принят',
    );
  }
  if (o.fulfillmentType.toLowerCase().trim() == 'pickup') {
    return pickupHandoverStep(o, ignoreOpenSubstitution: ignoreOpenSubstitution);
  }
  if (st == 'processing') {
    if (o.substitutionBlocksHandover && !ignoreOpenSubstitution) return null;
    return PickupHandoverStep(
      toStatus: 'ready-for-delivery',
      label: 'Заказ собран, вызвать курьера',
      hint: 'Курьер Яндекс приедет за заказом в магазин, покупатель получит уведомление.',
      // Confirmed: this books (and pays for) a Yandex courier.
      // 1.3.8 (4b): «Готов» means the bags are at the counter.
      confirmTitle: kPackedQuestion,
      confirmBody: 'Заказ №${o.id}. Курьер Яндекс приедет за ним в магазин.',
      confirmAction: 'Да, вызвать курьера',
      successText: 'Курьер вызывается',
    );
  }
  return null;
}

/// Why the handover button is absent, for a pickup order that has no step.
///
/// Returning null from [pickupHandoverStep] used to make the whole block
/// disappear with no trace, and the explanation lived four controls below the
/// fold. A manager who had used the button ten minutes earlier concluded the
/// app was broken. This lets the caller render the button DISABLED with the
/// reason directly under it, which is where an error belongs.
///
/// Null means "no explanation needed" — either this is a delivery order, or the
/// status genuinely has no handover step (e.g. `canceled`).
String? pickupHandoverBlockedReason(Order o) {
  if (o.fulfillmentType.toLowerCase().trim() != 'pickup') return null;
  if (o.substitutionBlocksHandover) {
    return 'Ждём ответ покупателя по замене. '
        'Выдать заказ можно будет после ответа.';
  }
  return null;
}

/// 1.3.0 S1: why the next-step button is absent, for ANY order: pickup keeps
/// [pickupHandoverBlockedReason]; a delivery order being picked says the
/// courier waits for the customer's answer on a replacement.
String? orderStepBlockedReason(Order o) {
  final pickup = pickupHandoverBlockedReason(o);
  if (pickup != null) return pickup;
  // Critic round 2 HIGH: the big step sits ABOVE the items, so it gets tapped
  // first. Moving on while weighed lines have no reading locks the weight
  // fields and strands the buffer refund (the server refuses it anyway).
  final unweighed = unweighedWeightLines(o);
  if (unweighed > 0 && o.status.toLowerCase().trim() == 'processing') {
    return 'Сначала взвесьте весовые товары (осталось $unweighed), '
        '${o.fulfillmentType.toLowerCase().trim() == 'pickup' ? 'потом нажмите «Заказ собран»' : 'потом вызывайте курьера'}.';
  }
  if (o.fulfillmentType.toLowerCase().trim() != 'pickup' &&
      o.status.toLowerCase().trim() == 'processing' &&
      o.substitutionBlocksHandover) {
    return 'Ждём ответ покупателя по замене. '
        'Вызвать курьера можно будет после ответа.';
  }
  return null;
}

/// What an orders-list row should show for a given order.
///
/// Pulled out of the widget tree deliberately. The rule "a самовывоз row must
/// not present the STORE's address as the customer's, and must not show a
/// delivery fee" is a decision, and a decision buried inside a ListTile builder
/// cannot be tested without standing up a bloc, a cubit and a scroll view. As a
/// pure function it is three assertions.
class OrderRowDisplay {
  /// Show `deliveryAddress` as the customer's address.
  ///
  /// False for pickup: on those orders that column holds the STORE's own
  /// address, so rendering it in the customer-address slot tells a manager the
  /// customer lives at the shop.
  final bool showsCustomerAddress;

  /// Show the «дост:» line.
  ///
  /// False for pickup: `delivery_sum` is 0 there, and «дост: 0 ₸» sitting under
  /// a total reads as a discount that was applied, not as an absence of
  /// delivery.
  final bool showsDeliveryFee;

  /// Show the САМОВЫВОЗ marker.
  ///
  /// True at EVERY pickup status, not only once the order is ready. `paid` and
  /// `processing` are exactly when a picker triages the day's work, and that is
  /// when the two kinds of order need to be told apart.
  final bool showsPickupChip;

  const OrderRowDisplay({
    required this.showsCustomerAddress,
    required this.showsDeliveryFee,
    required this.showsPickupChip,
  });
}

OrderRowDisplay orderRowDisplay(Order o) {
  // Normalized exactly like `adminAllowedTransitions` and `orderStatusRu`.
  // Order.fromJson already collapses the field to 'pickup' or 'delivery', so an
  // exact match is correct today — but three helpers keying the same concept
  // three different ways is how a raw value later sends the ROW down one branch
  // and the TRANSITIONS down another. Same rule, written the same way, in all
  // three places.
  final isPickup = o.fulfillmentType.toLowerCase().trim() == 'pickup';
  return OrderRowDisplay(
    showsCustomerAddress: !isPickup,
    showsDeliveryFee: !isPickup,
    showsPickupChip: isPickup,
  );
}

/// Transitions REMOVED for a given fulfillment type.
///
/// ⚠️ This does NOT mirror `FULFILLMENT_TRANSITION_DENY` in order-service
/// `app/domain/fulfillment_policy.py`, and that asymmetry is deliberate. The
/// backend's pickup deny map is EMPTY on purpose: the admin app ships through
/// TestFlight, so old and new iPads run against one backend, and a backend
/// that denied these transitions would freeze orders for anyone still on the
/// old build. Emptying it is what removed that deploy coupling.
///
/// The client stays stricter, which is the safe direction — it hides an option
/// the backend would have accepted, so no 409 can result. Do NOT "sync" these
/// two by copying the backend's empty map here: that puts «В пути» back on a
/// самовывоз dropdown. If you change either side, change this comment too.
const Map<String, Map<String, Set<String>>> kFulfillmentTransitionDeny = {
  'delivery': {},
  'pickup': {
    'ready-for-delivery': {'delivering'},
    'partially-refunded': {'delivering'},
  },
};

/// Transitions ADDED for a given fulfillment type.
///
/// Mirrors `FULFILLMENT_TRANSITION_ALLOW`. Pickup collapses
/// `ready-for-delivery -> delivering -> completed` into
/// `ready-for-delivery -> completed`, because for самовывоз the handover IS the
/// completion. There is no courier leg to represent.
const Map<String, Map<String, Set<String>>> kFulfillmentTransitionAllow = {
  'delivery': {},
  'pickup': {
    'ready-for-delivery': {'completed'},
  },
};

/// The transitions this order may actually take, `(base - deny) | allow`.
///
/// WHY THIS EXISTS AT ALL, AND WHY IT IS URGENT
/// Before this, the map above was fulfillment-blind and offered exactly one
/// forward move at `ready-for-delivery`: «В пути». On a самовывоз order the
/// backend now refuses that transition, and `completed` was never offered — so
/// a manager holding a bag the customer had already collected had NO legal
/// button. The only thing that still worked was «Отменить», which refunds the
/// full remaining amount and releases the stock: a full refund handed to
/// someone who already walked out with the goods.
///
/// For 'delivery' both masks are empty, so this reduces to
/// `kAdminAllowedTransitions[status]` by set algebra. That is the safety
/// argument, and a test pins it across the whole status cross-product.
/// 1.3.0 S3 (incident #100023): weighed lines still without a scale reading,
/// while weighing is still possible (paid / processing, not yet settled).
int unweighedWeightLines(Order o) {
  final st = o.status.toLowerCase().trim();
  if (st != 'paid' && st != 'processing') return 0;
  if (o.weightSettled == true) return 0;
  return o.items.where((i) => i.isWeightLine && !i.isWeighed).length;
}

/// 1.3.8 (4b): the question before «Готов».
const String kPackedQuestion = 'Пакеты упакованы и стоят на выдаче?';

/// 1.3.8 (4b) ready gate: lines not yet ticked «Собрано» while the order is
/// being picked. A removed or out-of-stock line is deleted from the order by
/// the server, so it no longer counts: it is done. Mirrors order-service
/// `count_picked_items` (order_items with picked_at null), which is what its
/// 409 `lines_not_picked` counts.
int unpickedLines(Order o) {
  if (o.status.toLowerCase().trim() != 'processing') return 0;
  return o.items.where((i) => !i.isPicked).length;
}

String readyGateText(int n) => 'Отметьте все товары (осталось $n)';

/// Why «Заказ собран» is disabled, or null. Only the processing to ready step,
/// and only when the server asks for it ([Order.readyRequiresPicked]).
String? readyGateReason(Order o, PickupHandoverStep? step) {
  if (!o.readyRequiresPicked) return null;
  if (step == null || step.toStatus != 'ready-for-delivery') return null;
  final n = unpickedLines(o);
  return n > 0 ? readyGateText(n) : null;
}

/// Stores without the block: «Отмечено N из M» under the button while lines
/// are unticked, a hint only. Null when all are ticked or it does not apply.
String? readyProgressHint(Order o, PickupHandoverStep? step) {
  if (o.readyRequiresPicked) return null;
  if (step == null || step.toStatus != 'ready-for-delivery') return null;
  final n = unpickedLines(o);
  if (n == 0) return null;
  final total = o.items.length;
  return 'Отмечено ${total - n} из $total';
}

/// 1.3.8 (4b): the server's 409 for «Готов» while lines are unticked.
const String kLinesNotPickedCode = 'lines_not_picked';

/// 1.3.8 (2a): why the line is missing, sent with the out-of-stock removal.
enum MissingReason {
  shelfEmpty('shelf_empty'),
  notFound('not_found');

  const MissingReason(this.wire);
  final String wire;
}

/// 1.3.8 (2a): «Не нашёл» on a product the till sold in the last 2 days asks
/// once to look in the store room or on another shelf.
bool shouldAskCheckElsewhere(MissingReason reason, OrderItem item) =>
    reason == MissingReason.notFound && item.tillSoldRecently;

/// 1.3.8 (4b) pick order: by catalog category (a stand-in for the aisle), so
/// one walk down the store picks the order. Stable: lines of one category,
/// and every line without a category, keep the server's order. Lines without
/// a category go last. With no category on any line this is the server's
/// order unchanged.
List<OrderItem> pickOrder(List<OrderItem> items) {
  String? key(OrderItem i) {
    final n = i.product.categoryName;
    if (n != null) return n.toLowerCase();
    final id = i.product.categoryId;
    return id == null ? null : '\uffff$id';
  }

  final indexed = [for (var k = 0; k < items.length; k++) (k, items[k])];
  indexed.sort((a, b) {
    final ka = key(a.$2), kb = key(b.$2);
    if (ka == null && kb == null) return a.$1.compareTo(b.$1);
    if (ka == null) return 1;
    if (kb == null) return -1;
    final c = ka.compareTo(kb);
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  return [for (final e in indexed) e.$2];
}

/// The store's text, the same words the server's 409 uses.
String unweighedRefundHint(int n) =>
    'Сначала взвесьте весовые товары (осталось $n). Если товара нет, нажмите '
    '«Нет в наличии» на самом товаре: деньги вернутся сами.';

/// [adminAllowedTransitions] for THIS order: while weighed lines are unweighed,
/// a move to partially-refunded / refunded would close weighing for good (the
/// lines could never be weighed again), so the dropdown does not offer it.
Set<String> adminAllowedTransitionsFor(Order o) {
  final base = adminAllowedTransitions(o.status, fulfillmentType: o.fulfillmentType);
  if (unweighedWeightLines(o) == 0) return base;
  return {...base}..removeAll(const {'partially-refunded', 'refunded'});
}

Set<String> adminAllowedTransitions(
  String status, {
  String fulfillmentType = 'delivery',
}) {
  final key = status.toLowerCase().trim();
  final base = kAdminAllowedTransitions[key];
  // Unknown status denies everything, including the ALLOW half. Otherwise a
  // typo'd status would come back with `{'completed'}` for pickup and offer a
  // manager a transition the backend has never heard of.
  if (base == null) return const <String>{};

  // Anything that is not exactly 'pickup' is a courier delivery. Never guess
  // pickup: a wrongly-pickup order loses its courier controls and is simply
  // never delivered, which is silent. A wrongly-delivery order books a courier,
  // which is visible and refundable.
  final fulfillment = fulfillmentType.toLowerCase().trim() == 'pickup'
      ? 'pickup'
      : 'delivery';

  final deny = kFulfillmentTransitionDeny[fulfillment]?[key] ?? const <String>{};
  final allow = kFulfillmentTransitionAllow[fulfillment]?[key] ?? const <String>{};
  final out = {...base.where((t) => !deny.contains(t)), ...allow};
  // Belt and braces for HIGH-1: whatever the maps above say now or after a
  // future edit, no status but 'scheduled' (already paid, only parked) may be
  // moved to 'paid' by hand.
  if (!kManualPaidFrom.contains(key)) out.remove('paid');
  return out;
}

/// The only statuses a person may move to 'paid' by hand. A 'scheduled' order
/// was paid before it was parked for the morning; nothing else may be marked
/// paid without the bank saying so.
const Set<String> kManualPaidFrom = {'scheduled'};

/// True when the app may send this status change at all. The dropdown already
/// filters to [adminAllowedTransitions]; this is the same rule checked again
/// at the moment of sending, so a stale selection cannot slip through.
bool isAdminTransitionAllowed(
  String from,
  String to, {
  String fulfillmentType = 'delivery',
}) =>
    adminAllowedTransitions(from, fulfillmentType: fulfillmentType)
        .contains(to.toLowerCase().trim());


class OrderEvent {
  final int id;
  final String? fromStatus;
  final String toStatus;
  final String? fromStatusDisplay;
  final String toStatusDisplay;
  final int changedBy;
  final String? comment;
  final DateTime createdAt;

  OrderEvent({
    required this.id,
    required this.fromStatus,
    required this.toStatus,
    required this.fromStatusDisplay,
    required this.toStatusDisplay,
    required this.changedBy,
    required this.comment,
    required this.createdAt,
  });

  factory OrderEvent.fromJson(Map<String, dynamic> j) => OrderEvent(
        id: j['id'] as int? ?? 0,
        fromStatus: (j['from_status'] as String?)?.trim(),
        toStatus: (j['to_status'] as String? ?? '').trim(),
        fromStatusDisplay: (j['from_status_display'] as String?)?.trim(),
        toStatusDisplay: (j['to_status_display'] as String? ?? '').trim(),
        changedBy: j['changed_by'] as int? ?? 0,
        comment: (j['comment'] as String?)?.trim(),
        createdAt: DateTime.tryParse(j['created_at']?.toString() ?? '') ??
            DateTime.now(),
      );
}

class OrderItemEditResult {
  final bool ok;
  final int orderId;
  final int itemId;
  final int? newQty;
  final double newTotal;
  final double subtotal;
  final double deliverySum;
  // Authoritative discounted order total from the backend. Use this, not
  // subtotal + deliverySum — that re-derivation dropped the promo
  // discount and inflated the displayed order total after an edit.
  final double totalAmount;
  final bool removed;

  OrderItemEditResult({
    required this.ok,
    required this.orderId,
    required this.itemId,
    required this.newQty,
    required this.newTotal,
    required this.subtotal,
    required this.deliverySum,
    required this.totalAmount,
    required this.removed,
  });

  static double _toDouble(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString()) ?? 0.0;
  }

  factory OrderItemEditResult.fromJson(Map<String, dynamic> j) =>
      OrderItemEditResult(
        ok: j['ok'] as bool? ?? false,
        orderId: j['order_id'] as int? ?? 0,
        itemId: j['item_id'] as int? ?? 0,
        newQty: j['new_qty'] as int?,
        newTotal: _toDouble(j['new_total']),
        subtotal: _toDouble(j['subtotal']),
        deliverySum: _toDouble(j['delivery_sum']),
        totalAmount: _toDouble(j['total_amount']),
        removed: j['removed'] as bool? ?? false,
      );
}

class PackagingEditResult {
  final bool ok;
  final int orderId;
  final int bigBagCount;
  final int mediumBagCount;
  final double packagingSum;
  final double totalAmount;

  PackagingEditResult({
    required this.ok,
    required this.orderId,
    required this.bigBagCount,
    required this.mediumBagCount,
    required this.packagingSum,
    required this.totalAmount,
  });

  static double _toDouble(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString()) ?? 0.0;
  }

  factory PackagingEditResult.fromJson(Map<String, dynamic> j) =>
      PackagingEditResult(
        ok: j['ok'] as bool? ?? false,
        orderId: j['order_id'] as int? ?? 0,
        bigBagCount: j['big_bag_count'] as int? ?? 0,
        mediumBagCount: j['medium_bag_count'] as int? ?? 0,
        packagingSum: _toDouble(j['packaging_sum']),
        totalAmount: _toDouble(j['total_amount']),
      );
}

class SalesByDayRow {
  final DateTime date;
  final int orderCount;
  final double revenue;

  SalesByDayRow({
    required this.date,
    required this.orderCount,
    required this.revenue,
  });

  factory SalesByDayRow.fromJson(Map<String, dynamic> j) {
    final raw = j['date']?.toString() ?? '';
    return SalesByDayRow(
      date: DateTime.tryParse(raw) ?? DateTime.fromMillisecondsSinceEpoch(0),
      orderCount: j['order_count'] as int? ?? 0,
      revenue: (j['revenue'] is num)
          ? (j['revenue'] as num).toDouble()
          : double.tryParse(j['revenue']?.toString() ?? '') ?? 0.0,
    );
  }
}

class SalesByDayResponse {
  final int storeId;
  final List<SalesByDayRow> rows;

  SalesByDayResponse({required this.storeId, required this.rows});

  factory SalesByDayResponse.fromJson(Map<String, dynamic> j) =>
      SalesByDayResponse(
        storeId: j['store_id'] as int? ?? 0,
        rows: ((j['rows'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => SalesByDayRow.fromJson(m.cast<String, dynamic>()))
            .toList(),
      );
}

class TopProductRow {
  final int productId;
  final int qty;
  final double revenue;
  final String name;
  final String? sku;
  final String? imageUrl;

  TopProductRow({
    required this.productId,
    required this.qty,
    required this.revenue,
    required this.name,
    this.sku,
    this.imageUrl,
  });

  factory TopProductRow.fromJson(Map<String, dynamic> j) => TopProductRow(
        productId: j['product_id'] as int? ?? 0,
        qty: j['qty'] as int? ?? 0,
        revenue: (j['revenue'] is num)
            ? (j['revenue'] as num).toDouble()
            : double.tryParse(j['revenue']?.toString() ?? '') ?? 0.0,
        name: (j['name'] as String?)?.trim().isNotEmpty == true
            ? j['name'] as String
            : 'Товар #${j['product_id']}',
        sku: j['sku'] as String?,
        imageUrl: j['image_url'] as String?,
      );
}

class TopProductsResponse {
  final int storeId;
  final List<TopProductRow> rows;

  TopProductsResponse({required this.storeId, required this.rows});

  factory TopProductsResponse.fromJson(Map<String, dynamic> j) =>
      TopProductsResponse(
        storeId: j['store_id'] as int? ?? 0,
        rows: ((j['rows'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => TopProductRow.fromJson(m.cast<String, dynamic>()))
            .toList(),
      );
}

class ReviewItem {
  final int id;
  final int orderId;
  final int customerId;
  final int storeId;
  final int rating;
  final String? comment;
  final List<String> photoUrls;
  final String? replyText;
  final String? replyTag;
  final DateTime? repliedAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  ReviewItem({
    required this.id,
    required this.orderId,
    required this.customerId,
    required this.storeId,
    required this.rating,
    this.comment,
    this.photoUrls = const [],
    this.replyText,
    this.replyTag,
    this.repliedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  bool get isAnswered => (replyText ?? '').trim().isNotEmpty;

  factory ReviewItem.fromJson(Map<String, dynamic> j) => ReviewItem(
        id: j['id'] as int? ?? 0,
        orderId: j['order_id'] as int? ?? 0,
        customerId: j['customer_id'] as int? ?? 0,
        storeId: j['store_id'] as int? ?? 0,
        rating: j['rating'] as int? ?? 0,
        comment: j['comment'] as String?,
        photoUrls: ((j['photo_urls'] as List?) ?? const [])
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList(),
        replyText: j['reply_text'] as String?,
        replyTag: j['reply_tag'] as String?,
        repliedAt: DateTime.tryParse(j['replied_at']?.toString() ?? ''),
        createdAt: DateTime.tryParse(j['created_at']?.toString() ?? '') ??
            DateTime.now(),
        updatedAt: DateTime.tryParse(j['updated_at']?.toString() ?? '') ??
            DateTime.now(),
      );
}

class ReviewsListResponse {
  final List<ReviewItem> items;
  final bool hasMore;

  ReviewsListResponse({required this.items, required this.hasMore});

  factory ReviewsListResponse.fromJson(Map<String, dynamic> j) =>
      ReviewsListResponse(
        items: ((j['items'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => ReviewItem.fromJson(m.cast<String, dynamic>()))
            .toList(),
        hasMore: j['has_more'] as bool? ?? false,
      );
}

class ReviewStats {
  final int storeId;
  final int count;
  final double average;
  // {1: n, 2: n, ...5: n}
  final Map<int, int> distribution;

  ReviewStats({
    required this.storeId,
    required this.count,
    required this.average,
    required this.distribution,
  });

  factory ReviewStats.fromJson(Map<String, dynamic> j) {
    final raw = (j['distribution'] as Map?) ?? const {};
    final dist = <int, int>{1: 0, 2: 0, 3: 0, 4: 0, 5: 0};
    raw.forEach((k, v) {
      final star = int.tryParse(k.toString());
      if (star != null && star >= 1 && star <= 5) {
        dist[star] = (v is num) ? v.toInt() : int.tryParse(v.toString()) ?? 0;
      }
    });
    return ReviewStats(
      storeId: j['store_id'] as int? ?? 0,
      count: j['count'] as int? ?? 0,
      average: (j['average'] is num)
          ? (j['average'] as num).toDouble()
          : double.tryParse(j['average']?.toString() ?? '') ?? 0.0,
      distribution: dist,
    );
  }
}

class OrderItemPickedResult {
  final int orderId;
  final int itemId;
  final DateTime? pickedAt;
  final int pickedCount;
  final int totalCount;

  OrderItemPickedResult({
    required this.orderId,
    required this.itemId,
    required this.pickedAt,
    required this.pickedCount,
    required this.totalCount,
  });

  factory OrderItemPickedResult.fromJson(Map<String, dynamic> j) =>
      OrderItemPickedResult(
        orderId: j['order_id'] as int? ?? 0,
        itemId: j['item_id'] as int? ?? 0,
        pickedAt: j['picked_at'] == null
            ? null
            : DateTime.tryParse(j['picked_at'].toString()),
        pickedCount: j['picked_count'] as int? ?? 0,
        totalCount: j['total_count'] as int? ?? 0,
      );
}

class OrderEventsResponse {
  final int orderId;
  final List<OrderEvent> events;

  OrderEventsResponse({required this.orderId, required this.events});

  factory OrderEventsResponse.fromJson(Map<String, dynamic> j) =>
      OrderEventsResponse(
        orderId: j['order_id'] as int? ?? 0,
        events: ((j['events'] as List?) ?? [])
            .cast<Map<String, dynamic>>()
            .map(OrderEvent.fromJson)
            .toList(),
      );
}

class CustomerInfo {
  final int id;
  final String phone;
  final String? email;
  final String? firstName;
  final String? lastName;
  final String role;
  final String onesignalUserId;

  CustomerInfo({
    required this.id,
    required this.phone,
    this.email,
    this.firstName,
    this.lastName,
    required this.role,
    required this.onesignalUserId,
  });

  String get fullName {
    final fn = (firstName ?? '').trim();
    final ln = (lastName ?? '').trim();
    final combined = ('$fn $ln').trim();
    return combined.isNotEmpty ? combined : '—';
  }

  factory CustomerInfo.fromJson(Map<String, dynamic> j) => CustomerInfo(
    id: j['id'] as int? ?? 0,
    phone: (j['phone'] as String? ?? '').trim(),
    email: (j['email'] as String?)?.trim(),
    firstName: (j['first_name'] as String?)?.trim(),
    lastName: (j['last_name'] as String?)?.trim(),
    role: (j['role'] as String? ?? '').trim(),
    onesignalUserId: (j['onesignal_user_id'] as String? ?? '').trim(),
  );
}

/// One refund row from /admin/orders/{id}/refunds — append-only history
/// of every refund applied to an order.
class RefundHistoryEntry {
  final int id;
  final double amount;
  final String reason;
  final int? createdBy; // admin/manager user id, nullable for legacy rows
  final DateTime createdAt;

  const RefundHistoryEntry({
    required this.id,
    required this.amount,
    required this.reason,
    required this.createdBy,
    required this.createdAt,
  });

  factory RefundHistoryEntry.fromJson(Map<String, dynamic> j) =>
      RefundHistoryEntry(
        // Guarded parse — every other model in this file defends these;
        // this one didn't. A legacy refund row with a null amount or odd
        // created_at threw inside getRefundHistory(), and because the
        // throw was swallowed the refund history silently never appeared
        // even when refunds existed (a money-audit surface).
        id: (j['id'] as num?)?.toInt() ?? 0,
        amount: (j['amount'] as num?)?.toDouble() ?? 0.0,
        reason: (j['reason'] as String? ?? '').trim(),
        createdBy: (j['created_by'] as num?)?.toInt(),
        createdAt:
            DateTime.tryParse(j['created_at'] as String? ?? '') ??
                DateTime.now(),
      );
}


/// Result of PUT .../items/{item_id}/weight — the picker's scale reading.
///
/// Response of `set_item_weight` (order-service `order_service.py:3248`). It
/// moves NO money; the refund happens once per order at settlement. The echoes
/// exist so the UI can render the line and the live hint without re-fetching.
class OrderItemWeightResult {
  final int orderId;
  final int itemId;
  final int actualG;
  final int orderedG;
  final int chargedGCap;
  final DateTime? weighedAt;

  /// What THIS line alone would return at settlement — the number behind the
  /// live «Вернём клиенту N ₸» hint.
  ///
  /// Deliberately NOT the final refund: the order-level ceiling and any earlier
  /// refunds are applied only at settlement. The server says so in as many
  /// words, so the UI must present this as an estimate, never as a promise.
  final double refundPreview;

  OrderItemWeightResult({
    required this.orderId,
    required this.itemId,
    required this.actualG,
    required this.orderedG,
    required this.chargedGCap,
    required this.weighedAt,
    required this.refundPreview,
  });

  factory OrderItemWeightResult.fromJson(Map<String, dynamic> j) =>
      OrderItemWeightResult(
        orderId: j['order_id'] as int? ?? 0,
        itemId: j['item_id'] as int? ?? 0,
        actualG: (j['actual_g'] as num?)?.toInt() ?? 0,
        orderedG: (j['ordered_g'] as num?)?.toInt() ?? 0,
        chargedGCap: (j['charged_g_cap'] as num?)?.toInt() ?? 0,
        weighedAt: j['weighed_at'] == null
            ? null
            : DateTime.tryParse(j['weighed_at'].toString()),
        refundPreview: (j['refund_preview'] as num?)?.toDouble() ?? 0,
      );
}

/// Result of POST .../weight-settle — «Сборка завершена».
///
/// Response of `settle_weight` (order-service `order_service.py:3404`).
/// Idempotent by design: a repeat call refunds nothing new, and the server
/// reports the already-refunded figure rather than pretending to send again.
class WeightSettleResult {
  final int orderId;
  final int weightLines;

  /// The total the weighing owes, per the server's own netting.
  final double due;

  /// What a PREVIOUS settlement already returned. Non-zero means this call was
  /// a repeat and nothing new was paid — the UI must say so rather than show
  /// the same refund twice.
  final double alreadySettled;

  /// What was actually sent back in this call (0 when nothing was published).
  final double refundAmount;

  /// False when the ledger refused the row because it already holds this key.
  final bool refundPublished;

  /// Per-line breakdown from the server, for the summary.
  final List<WeightSettleLine> lines;

  WeightSettleResult({
    required this.orderId,
    required this.weightLines,
    required this.due,
    required this.alreadySettled,
    required this.refundAmount,
    required this.refundPublished,
    required this.lines,
  });

  /// True when a previous settlement had already returned the money.
  bool get wasAlreadySettled => alreadySettled > 0.005;

  factory WeightSettleResult.fromJson(Map<String, dynamic> j) =>
      WeightSettleResult(
        orderId: j['order_id'] as int? ?? 0,
        weightLines: (j['weight_lines'] as num?)?.toInt() ?? 0,
        due: (j['due'] as num?)?.toDouble() ?? 0,
        alreadySettled: (j['already_settled'] as num?)?.toDouble() ?? 0,
        refundAmount: (j['refund_amount'] as num?)?.toDouble() ?? 0,
        refundPublished: j['refund_published'] == true,
        lines: ((j['lines'] as List?) ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(WeightSettleLine.fromJson)
            .toList(),
      );
}

/// One line of a settlement breakdown.
class WeightSettleLine {
  final int itemId;
  final int productId;
  final int orderedG;
  final int actualG;
  final int chargedGCap;
  final double refund;

  WeightSettleLine({
    required this.itemId,
    required this.productId,
    required this.orderedG,
    required this.actualG,
    required this.chargedGCap,
    required this.refund,
  });

  factory WeightSettleLine.fromJson(Map<String, dynamic> j) => WeightSettleLine(
        itemId: (j['item_id'] as num?)?.toInt() ?? 0,
        productId: (j['product_id'] as num?)?.toInt() ?? 0,
        orderedG: (j['ordered_g'] as num?)?.toInt() ?? 0,
        actualG: (j['actual_g'] as num?)?.toInt() ?? 0,
        chargedGCap: (j['charged_g_cap'] as num?)?.toInt() ?? 0,
        refund: (j['refund'] as num?)?.toDouble() ?? 0,
      );
}
