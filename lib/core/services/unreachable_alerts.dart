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
  const UnreachableAlert(this.orderId, this.text);
}

class UnreachableAlerts extends ValueNotifier<List<UnreachableAlert>> {
  UnreachableAlerts() : super(const []);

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

  /// The order's screen opened: its alert is done.
  void dismiss(int orderId) {
    if (!value.any((a) => a.orderId == orderId)) return;
    value = List.unmodifiable(value.where((a) => a.orderId != orderId));
  }

  void clear() {
    if (value.isNotEmpty) value = const [];
  }
}

final UnreachableAlerts unreachableAlerts = UnreachableAlerts();
