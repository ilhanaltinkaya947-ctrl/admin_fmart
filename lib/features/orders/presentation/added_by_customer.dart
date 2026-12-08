// 1.3.6 «Добавлено клиентом» (order-service ao08, «Забыли что-то? Добавьте в
// заказ» in customer app 2.3.0). The customer added products to a PAID order
// and paid for them separately; the server adds the lines only after that
// payment, all at once, and sends items[].added_qty. The picker must not miss
// them: a highlighted block above the lines, a chip on each such line, and a
// warning before «Собран» while one of them is not ticked.
import 'package:flutter/material.dart';

import '_sub_tokens.dart';
import '../models/order_models.dart';

/// Lines the customer added that are not ticked «собрано» yet.
List<OrderItem> addedUnpicked(Iterable<OrderItem> items) =>
    [for (final it in items) if (it.isAddedByCustomer && !it.isPicked) it];

String _name(OrderItem it) => it.product.name ?? 'Товар ${it.productId}';

/// The block above the order lines. Nothing when no line was added.
class AddedByCustomerBlock extends StatelessWidget {
  const AddedByCustomerBlock({super.key, required this.items});
  final List<OrderItem> items;

  @override
  Widget build(BuildContext context) {
    final added = [for (final it in items) if (it.isAddedByCustomer) it];
    if (added.isEmpty) return const SizedBox.shrink();
    final open = added.where((it) => !it.isPicked).length;
    return Container(
      key: const ValueKey('added-by-customer-block'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF4E5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ST.brand, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.add_shopping_cart, size: 22, color: ST.brand),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Добавлено клиентом',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Colors.brown.shade900),
                ),
              ),
              if (open > 0)
                Container(
                  key: const ValueKey('added-open-count'),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(color: ST.brand, borderRadius: BorderRadius.circular(20)),
                  child: Text('не собрано: $open',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 13)),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Клиент оплатил эти товары отдельно. Соберите их вместе с заказом.',
            style: TextStyle(fontSize: 14, color: Colors.brown.shade800),
          ),
          const SizedBox(height: 8),
          for (final it in added)
            Padding(
              key: ValueKey('added-line-${it.id}'),
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  Icon(it.isPicked ? Icons.check_circle : Icons.radio_button_unchecked,
                      size: 20, color: it.isPicked ? Colors.green.shade700 : ST.brand),
                  const SizedBox(width: 8),
                  Expanded(child: Text(_name(it), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600))),
                  Text('+${it.addedQty} шт', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// The chip on a line the customer added.
class AddedByCustomerChip extends StatelessWidget {
  const AddedByCustomerChip({super.key, required this.addedQty});
  final int addedQty;

  @override
  Widget build(BuildContext context) {
    if (addedQty <= 0) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('added-by-customer-chip'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF4E5),
        borderRadius: BorderRadius.circular(ST.rChip),
        border: Border.all(color: ST.brand),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.add_shopping_cart, size: 18, color: ST.brand),
          const SizedBox(width: 6),
          Text('Добавлено клиентом: +$addedQty шт',
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ST.brand)),
        ],
      ),
    );
  }
}

/// Before «Собран»: true = go on. Asks only when an added line is unticked.
Future<bool> confirmAddedBeforePacked(BuildContext context, List<OrderItem> items) async {
  final open = addedUnpicked(items);
  if (open.isEmpty) return true;
  final names = open.map((it) => '• ${_name(it)} (+${it.addedQty} шт)').join('\n');
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      key: const ValueKey('added-unpicked-dialog'),
      scrollable: true,
      title: const Text('Клиент добавил товары'),
      content: Text('Эти товары клиент оплатил отдельно, они ещё не отмечены собранными:\n\n$names\n\n'
          'Если товара нет, отметьте «Нет в наличии» на его строке: деньги вернутся клиенту.\n\n'
          'Отметить заказ «Собран» без них?'),
      actions: [
        ElevatedButton(
          key: const ValueKey('added-unpicked-back'),
          onPressed: () => Navigator.of(c).pop(false),
          child: const Text('Вернуться к сборке'),
        ),
        TextButton(
          key: const ValueKey('added-unpicked-go'),
          onPressed: () => Navigator.of(c).pop(true),
          child: const Text('Да, собран'),
        ),
      ],
    ),
  );
  return ok == true;
}
