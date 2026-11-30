// 29.11 (nr29) «Клиент не ответил»: order-service's `returned_to_store` block.
//
// The server decides (thin client): it is non-null only for a DELIVERY order
// whose courier brought the goods back (Yandex return, customer did not
// answer) and that no new courier is on yet. The key is absent on an older
// server or while the switch is off, and then nothing here shows.

/// The statuses in which the «Клиент не ответил» card may show. A local
/// optimistic status change (cancel, refund) hides it at once.
const Set<String> kReturnedCardStatuses = {'ready-for-delivery', 'delivering'};

class ReturnedToStore {
  final DateTime? at;
  /// Yandex's return reason («Нет связи с получателем»); null = none given.
  final String? reason;
  /// The server read the reason as "could not reach the customer". Only then
  /// the card says «Клиент не ответил»; a refusal or no reason reads
  /// «Курьер вернул заказ» (payment review M1: never blame on a guess).
  final bool noContact;
  final bool reminded;
  final bool canSwitchToPickup;

  const ReturnedToStore({
    required this.at,
    required this.reason,
    required this.noContact,
    required this.reminded,
    required this.canSwitchToPickup,
  });

  /// `is` checks, never casts: a malformed value reads as "no card" and must
  /// never be the reason an order screen fails to open.
  static ReturnedToStore? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final reason = raw['reason'];
    return ReturnedToStore(
      at: raw['at'] is String ? DateTime.tryParse(raw['at'] as String)?.toLocal() : null,
      reason: reason is String && reason.trim().isNotEmpty ? reason.trim() : null,
      noContact: raw['no_contact'] == true,
      reminded: raw['reminded'] == true,
      canSwitchToPickup: raw['can_switch_to_pickup'] == true,
    );
  }
}

/// Whether the card shows for [status] (the order's current, possibly
/// optimistic, status) and the server block [r].
bool showReturnedCard(String status, ReturnedToStore? r) =>
    r != null && kReturnedCardStatuses.contains(status.trim().toLowerCase());

/// «Отменить» for a DELIVERING order is offered only when the server says the
/// goods are back in the store (100573: the order sat in «Доставляется» with a
/// returned claim). order-service accepts the cancel either way; this only
/// decides whether the store app shows the button.
bool returnedAllowsCancel(String status, ReturnedToStore? r) =>
    r != null && status.trim().toLowerCase() == 'delivering';

/// «09:45» today, «28.11 21:50» on another day.
String returnedAtLabel(DateTime? at, {DateTime? now}) {
  if (at == null) return '';
  final n = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(at.hour)}:${two(at.minute)}';
  final sameDay = at.year == n.year && at.month == n.month && at.day == n.day;
  return sameDay ? hm : '${two(at.day)}.${two(at.month)} $hm';
}

/// 1.3.3 (76), UX review G2: «Доставить повторно» while Yandex has not closed
/// the return yet (return_arrived can last hours, 100573). Tell staff what to
/// do now instead of «попробуйте через пару минут»: take the bag, refresh,
/// and that cancel (and the pickup switch, when the server offers it) work
/// already. [statusRu] is Yandex's status in Russian.
String returnNotClosedText(String statusRu, {required bool canSwitchToPickup}) {
  final now = canSwitchToPickup
      ? '«Отменить и вернуть деньги» и «Перевести в самовывоз» работают уже сейчас.'
      : '«Отменить и вернуть деньги» работает уже сейчас.';
  return 'Яндекс ещё не закрыл возврат (статус: $statusRu). '
      'Заберите пакет у курьера, затем нажмите «Обновить статус» '
      'в блоке «Яндекс.Доставка» и попробуйте снова. $now';
}
