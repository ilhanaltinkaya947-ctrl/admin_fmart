import 'package:flutter/material.dart';

import '../services/connection_health.dart';

/// 1.3.4 (77), UX review G11: a dark bar above every screen while the app
/// cannot reach the server, with the time of the last good answer, so staff
/// know the statuses on screen may be old. Same frame pattern as the red
/// «Не приняты» bar: one structure whether it shows or not (no re-parenting).
class OfflineBarFrame extends StatelessWidget {
  const OfflineBarFrame({super.key, required this.child, ConnectionHealth? health})
      : _health = health;

  final Widget child;
  final ConnectionHealth? _health;

  @override
  Widget build(BuildContext context) {
    final health = _health ?? connectionHealth;
    return ValueListenableBuilder<ConnectionHealthState>(
      valueListenable: health,
      builder: (context, st, _) {
        final show = st.offline;
        final top = MediaQuery.of(context).padding.top;
        return Column(children: [
          if (!show)
            const SizedBox.shrink()
          else
            Material(
              key: const ValueKey('offline-bar'),
              color: const Color(0xFF37474F),
              child: Padding(
                padding: EdgeInsets.fromLTRB(16, top + 8, 16, 10),
                child: Row(children: [
                  const Icon(Icons.wifi_off_rounded, color: Colors.white, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      offlineBarText(st.lastOkAt, serverDown: st.serverDown),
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
