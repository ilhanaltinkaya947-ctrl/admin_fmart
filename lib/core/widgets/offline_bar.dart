import 'package:flutter/material.dart';

import '../services/connection_health.dart';

/// 1.3.4 (77), UX review G11: a dark bar above every screen while the app
/// cannot reach the server, with the time of the last good answer, so staff
/// know the statuses on screen may be old. Same frame pattern as the red
/// «Не приняты» bar: one structure whether it shows or not (no re-parenting).
class OfflineBarFrame extends StatelessWidget {
  const OfflineBarFrame({
    super.key,
    required this.child,
    ConnectionHealth? health,
    ValueNotifier<bool>? sessionExpiring,
  })  : _health = health,
        _expiring = sessionExpiring;

  final Widget child;
  final ConnectionHealth? _health;
  final ValueNotifier<bool>? _expiring;

  @override
  Widget build(BuildContext context) {
    final health = _health ?? connectionHealth;
    final expiring = _expiring ?? sessionExpiredNotice;
    return AnimatedBuilder(
      animation: Listenable.merge([health, expiring]),
      builder: (context, _) {
        final st = health.value;
        // 77: «Сессия истекла» wins over «Нет связи»: it needs a person.
        final session = expiring.value;
        final show = st.offline || session;
        final top = MediaQuery.of(context).padding.top;
        return Column(children: [
          if (!show)
            const SizedBox.shrink()
          else
            Material(
              key: ValueKey(session ? 'session-expired-bar' : 'offline-bar'),
              color: session ? const Color(0xFFB71C1C) : const Color(0xFF37474F),
              child: Padding(
                padding: EdgeInsets.fromLTRB(16, top + 8, 16, 10),
                child: Row(children: [
                  Icon(session ? Icons.lock_clock_rounded : Icons.wifi_off_rounded,
                      color: Colors.white, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      session
                          ? kSessionExpiredText
                          : offlineBarText(st.lastOkAt, serverDown: st.serverDown),
                      style: const TextStyle(
                          color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                  ),
                ]),
              ),
            ),
          Expanded(
            child: MediaQuery.removePadding(context: context, removeTop: show, child: child),
          ),
        ]);
      },
    );
  }
}
