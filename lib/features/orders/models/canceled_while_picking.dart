// 1.3.4 (77), UX review G8: the order was cancelled while someone picks it.
//
// The customer (or another iPad, or the payment timeout) cancels; nothing told
// the picker, who kept filling the bag. The order screen polls every 8 s, and a
// status change it SEES was made elsewhere: this iPad's own cancel and refund
// set the new status on screen first, so the poll finds no difference.

/// Statuses in which goods may be on their way into a bag.
const Set<String> kPickingStatuses = {
  'paid',
  'processing',
  'ready-for-delivery',
  'partially-refunded',
};

/// Statuses that mean "do not hand this order over".
const Set<String> kCanceledStatuses = {'canceled', 'refunded'};

String _norm(String s) => s.trim().toLowerCase();

/// Whether a poll that moved the order from [before] to [after] must stop
/// the picker.
bool canceledWhilePicking(String before, String after) =>
    kPickingStatuses.contains(_norm(before)) && kCanceledStatuses.contains(_norm(after));

String canceledWhilePickingText(int orderId) =>
    'Заказ №$orderId отменён. Не собирайте его, верните товары на полку.';
