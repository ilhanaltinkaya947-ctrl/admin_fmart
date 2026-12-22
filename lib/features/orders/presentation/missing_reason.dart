// 1.3.8 (2a): «Нет в наличии» asks WHY first: «Полка пустая» or «Не нашёл».
// The answer rides on the out-of-stock removal as `reason` (order-service os22
// records it while its switch is on; today's server ignores it). «Не нашёл» on
// a product the till sold in the last 2 days asks once to look in the store
// room or on another shelf. Then today's flow goes on unchanged.
import 'package:flutter/material.dart';

import '../models/order_models.dart';

/// Two big buttons, iPad sized. Null = «Назад» (nothing happens).
Future<MissingReason?> askMissingReason(BuildContext context, OrderItem item) {
  final name = item.product.name ?? 'Товар ${item.productId}';
  Widget big(BuildContext c, String key, String text, IconData icon, MissingReason r) => SizedBox(
        width: double.infinity,
        height: 64,
        child: ElevatedButton.icon(
          key: ValueKey(key),
          onPressed: () => Navigator.of(c).pop(r),
          icon: Icon(icon, size: 26),
          label: Text(text),
          style: ElevatedButton.styleFrom(
            textStyle: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
          ),
        ),
      );
  return showDialog<MissingReason>(
    context: context,
    builder: (c) => AlertDialog(
      key: const ValueKey('missing-reason-dialog'),
      scrollable: true,
      title: const Text('Почему нет товара?'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 360, maxWidth: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 16),
            big(c, 'missing-reason-shelf', 'Полка пустая', Icons.inventory_2_outlined,
                MissingReason.shelfEmpty),
            const SizedBox(height: 12),
            big(c, 'missing-reason-notfound', 'Не нашёл', Icons.search_off, MissingReason.notFound),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('missing-reason-back'),
          onPressed: () => Navigator.of(c).pop(),
          child: const Text('Назад'),
        ),
      ],
    ),
  );
}

/// «Проверьте склад или другую полку». true = «Проверил, нет» (go on).
Future<bool> confirmCheckedElsewhere(BuildContext context, OrderItem item) async {
  final name = item.product.name ?? 'Товар ${item.productId}';
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      key: const ValueKey('check-elsewhere-dialog'),
      scrollable: true,
      title: const Text('Проверьте склад или другую полку'),
      content: Text('$name\n\nЭтот товар продавали на кассе за последние 2 дня. '
          'Скорее всего, он есть в магазине.'),
      actions: [
        TextButton(
          key: const ValueKey('check-elsewhere-back'),
          onPressed: () => Navigator.of(c).pop(false),
          child: const Text('Пойду проверю'),
        ),
        ElevatedButton(
          key: const ValueKey('check-elsewhere-go'),
          onPressed: () => Navigator.of(c).pop(true),
          child: const Text('Проверил, нет'),
        ),
      ],
    ),
  );
  return ok == true;
}
