import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/returned_to_store.dart';

/// 29.11 (nr29) «Клиент не ответил»: the courier brought the order back.
///
/// Sits right under the status, before the items: this is the one thing the
/// store has to decide on this order. Three ways out, each on the existing
/// server path:
///   * «Доставить повторно»      a new Yandex courier (the delivery section's
///                               own «Заново вызвать курьера»)
///   * «Перевести в самовывоз»   order-service switch-to-pickup (only when the
///                               server offers it)
///   * «Отменить и вернуть деньги» the existing cancel (admin_cancel_order,
///                               full refund of what is left)
/// The card never decides who may do what: every button is the server's call,
/// and a refused one shows the server's own words.
class ReturnedToStoreCard extends StatelessWidget {
  final ReturnedToStore info;
  final String? customerPhone;
  final bool busy;
  final VoidCallback? onRedeliver;
  final VoidCallback? onSwitchToPickup;
  final VoidCallback? onCancel;

  const ReturnedToStoreCard({
    super.key,
    required this.info,
    required this.customerPhone,
    required this.busy,
    required this.onRedeliver,
    required this.onSwitchToPickup,
    required this.onCancel,
  });

  static const Color _ink = Color(0xFF7A3E00);
  static const Color _bg = Color(0xFFFFF4E5);
  static const Color _line = Color(0xFFFFD8A8);
  static const Color _brand = Color(0xFFEE6F00);

  @override
  Widget build(BuildContext context) {
    final at = returnedAtLabel(info.at);
    final phone = (customerPhone ?? '').trim();
    return Container(
      key: const ValueKey('returned-to-store-card'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: _bg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.phone_missed_outlined, color: _brand, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  info.noContact ? 'Клиент не ответил' : 'Курьер вернул заказ',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: _ink),
                ),
              ),
              if (busy)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${at.isEmpty ? 'Курьер вернул заказ в магазин.' : 'Курьер вернул заказ в магазин в $at.'} '
            '${info.reason == null ? 'Яндекс не указал причину.' : 'Причина: ${info.reason}.'}',
            style: const TextStyle(fontSize: 14, height: 1.35, color: _ink),
          ),
          const SizedBox(height: 10),
          Text(
            phone.isEmpty
                ? 'Позвоните клиенту и договоритесь, как он получит заказ.'
                : 'Позвоните клиенту и договоритесь, как он получит заказ:',
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _ink),
          ),
          if (phone.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: SelectableText(
                    phone,
                    key: const ValueKey('returned-card-phone'),
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Скопировать номер',
                  icon: const Icon(Icons.copy, size: 18),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: phone));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Номер скопирован'), duration: Duration(seconds: 2)),
                    );
                  },
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          SizedBox(
            height: 48,
            child: FilledButton.icon(
              key: const ValueKey('returned-card-redeliver'),
              style: FilledButton.styleFrom(backgroundColor: _brand, foregroundColor: Colors.white),
              onPressed: busy ? null : onRedeliver,
              icon: const Icon(Icons.local_shipping_outlined, size: 20),
              label: const Text('Доставить повторно'),
            ),
          ),
          if (onSwitchToPickup != null) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 48,
              child: OutlinedButton.icon(
                key: const ValueKey('returned-card-pickup'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: _ink,
                  side: const BorderSide(color: _line, width: 1.5),
                ),
                onPressed: busy ? null : onSwitchToPickup,
                icon: const Icon(Icons.storefront_outlined, size: 20),
                label: const Text('Перевести в самовывоз'),
              ),
            ),
          ],
          if (onCancel != null) ...[
            const SizedBox(height: 4),
            SizedBox(
              height: 44,
              child: TextButton(
                key: const ValueKey('returned-card-cancel'),
                style: TextButton.styleFrom(foregroundColor: Colors.red.shade700),
                onPressed: busy ? null : onCancel,
                child: const Text('Отменить и вернуть деньги'),
              ),
            ),
          ],
          if (info.reminded) ...[
            const SizedBox(height: 4),
            const Text(
              'Заказ давно ждёт решения: магазину отправлено напоминание.',
              key: ValueKey('returned-card-reminded'),
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: _ink),
            ),
          ],
        ],
      ),
    );
  }
}
