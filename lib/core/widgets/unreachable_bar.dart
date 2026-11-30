import 'package:flutter/material.dart';

import '../services/order_watcher.dart' show alarmShowing;
import '../services/unreachable_alerts.dart';

/// The bar's text: the push's own text, plus how many more orders wait.
String unreachableBarText(List<UnreachableAlert> list) {
  if (list.isEmpty) return '';
  final more = list.length - 1;
  return more > 0 ? '${list.first.text} (ещё заказов: $more)' : list.first.text;
}

/// 1.3.3 (76), UX review G1: an amber bar above EVERY screen while a
/// «Клиент не отвечает» push waits for someone to open its order. Same frame
/// pattern as the red «Не приняты» bar ([UnacceptedBarFrame]), and it steps
/// aside while a new-order alarm dialog is up.
class UnreachableBarFrame extends StatelessWidget {
  const UnreachableBarFrame({
    super.key,
    required this.child,
    required this.onOpen,
    UnreachableAlerts? alerts,
  }) : _alerts = alerts;

  final Widget child;
  final void Function(int orderId) onOpen;
  final UnreachableAlerts? _alerts;

  @override
  Widget build(BuildContext context) {
    final alerts = _alerts ?? unreachableAlerts;
    return AnimatedBuilder(
      animation: Listenable.merge([alerts, alarmShowing]),
      builder: (context, _) {
        final list = alerts.value;
        final show = list.isNotEmpty && !alarmShowing.value;
        final top = MediaQuery.of(context).padding.top;
        // ONE structure whether the bar shows or not (no re-parenting).
        return Column(children: [
          if (!show) const SizedBox.shrink() else Material(
            color: const Color(0xFFFFE0B2),
            child: InkWell(
              key: const ValueKey('unreachable-bar'),
              onTap: () => onOpen(list.first.orderId),
              child: Padding(
                padding: EdgeInsets.fromLTRB(16, top + 8, 16, 10),
                child: Row(children: [
                  const Icon(Icons.phone_in_talk_rounded, color: Color(0xFFBF360C), size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      unreachableBarText(list),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Color(0xFF3E2723), fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                  ),
                  const Text('Открыть',
                      style: TextStyle(color: Color(0xFFBF360C), fontWeight: FontWeight.w600)),
                  const Icon(Icons.chevron_right_rounded, color: Color(0xFFBF360C)),
                ]),
              ),
            ),
          ),
          Expanded(child: MediaQuery.removePadding(context: context, removeTop: show, child: child)),
        ]);
      },
    );
  }
}
