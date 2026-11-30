import 'package:flutter/foundation.dart';

/// 1.3.3 (76), UX review G1: «Клиент не отвечает» (staff push
/// `kind=customer_unreachable`) stays on screen until someone opens the order.
///
/// Before 76 it was a 4 s snackbar with no sound: a picker at the shelf missed
/// the one moment a call still saves the delivery. Now iOS shows the push
/// itself (banner + the default sound, never the siren: notification-service
/// gives the siren only to new_order) AND the app keeps an amber bar above
/// every screen, one line per order, until that order's screen opens.
class UnreachableAlert {
  final int orderId;
  final String text;
  /// 1.3.4 (77): added from server state (ReturnedOrdersSync), not a push.
  /// Only these are taken away by the next sync when the server no longer
  /// has the order waiting; a push alert can be for the courier still on his
  /// way back (no `returned_to_store` yet) and stays until the order opens.
  final bool fromServer;
  const UnreachableAlert(this.orderId, this.text, {this.fromServer = false});
}

class UnreachableAlerts extends ValueNotifier<List<UnreachableAlert>> {
  UnreachableAlerts({DateTime Function()? clock})
      : _now = clock ?? DateTime.now,
        super(const []);

  final DateTime Function() _now;

  /// 1.3.4 (77) critic MED-2: once someone opened the order, the server sync
  /// does not put it back on the bar for this long (they are calling, or the
  /// customer said «привезите в 18:00»). A new push still shows at once.
  static const Duration serverQuiet = Duration(minutes: 15);
  final Map<int, DateTime> _openedAt = {};

  /// Adds (or refreshes the text of) the alert for [orderId], oldest first.
  /// A repeat push for the same order keeps its place in the queue.
  void add(int orderId, String text) {
    final list = [...value];
    final i = list.indexWhere((a) => a.orderId == orderId);
    if (i >= 0) {
      list[i] = UnreachableAlert(orderId, text);
    } else {
      list.add(UnreachableAlert(orderId, text));
    }
    value = List.unmodifiable(list);
  }

  /// 1.3.4 (77): server state says [orderId] came back and waits for a
  /// decision. Never replaces an alert already up (the push's own words win).
  void addFromServer(int orderId, String text) {
    if (value.any((a) => a.orderId == orderId)) return;
    final opened = _openedAt[orderId];
    if (opened != null && _now().difference(opened) < serverQuiet) return;
    value = List.unmodifiable([...value, UnreachableAlert(orderId, text, fromServer: true)]);
  }

  /// 1.3.4 (77): drop alerts the server no longer backs. [noLongerWaiting]:
  /// orders read just now without `returned_to_store` (a decision was taken
  /// or a new courier is on it); only alerts the sync itself added go. [left]:
  /// orders no longer in «Готов к доставке» / «Доставляется» (done,
  /// cancelled): those go whatever added them.
  void retainFromServer({required Set<int> noLongerWaiting, required Set<int> left}) {
    final next = value
        .where((a) => !left.contains(a.orderId))
        .where((a) => !(a.fromServer && noLongerWaiting.contains(a.orderId)))
        .toList();
    if (next.length != value.length) value = List.unmodifiable(next);
  }

  /// The order's screen opened: its alert is done.
  void dismiss(int orderId) {
    _openedAt[orderId] = _now();
    if (_openedAt.length > 200) _openedAt.remove(_openedAt.keys.first);
    if (!value.any((a) => a.orderId == orderId)) return;
    value = List.unmodifiable(value.where((a) => a.orderId != orderId));
  }

  void clear() {
    _openedAt.clear();
    if (value.isNotEmpty) value = const [];
  }
}

final UnreachableAlerts unreachableAlerts = UnreachableAlerts();
