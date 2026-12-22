// 1.3.6 «Добавлено клиентом» (order-service ao08): items[].added_qty is parsed,
// the added lines are shown on top and on each line, and «Собран» warns while
// one of them is not ticked. Older servers (no key) look exactly as 1.3.5.
//
// Render (off by default, PNGs for the coordinator):
//   AO08_SHOTS=1 AO08_SHOTS_DIR=/abs/dir flutter test test/added_by_customer_136_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:admin_fmart/features/orders/models/order_models.dart';
import 'package:admin_fmart/features/orders/presentation/added_by_customer.dart';
import 'package:admin_fmart/features/orders/presentation/widgets/order_item_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _line(int id, String name, {Object? added, bool picked = false, bool withKey = true}) => {
      'id': id,
      'product_id': 66000 + id,
      'qty': 2,
      'price': '450.00',
      'total': '900.00',
      'picked_at': picked ? '2026-12-08T10:00:00Z' : null,
      'product': {'name': name, 'sku': '487000$id', 'image_url': null, 'in_stock': true, 'on_sale': false},
      if (withKey) 'added_qty': added,
    };

OrderItem _item(int id, String name, {Object? added, bool picked = false, bool withKey = true}) =>
    OrderItem.fromJson(_line(id, name, added: added, picked: picked, withKey: withKey));

Widget _app(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFFEE6F00)),
      home: Scaffold(body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: child)),
    );

void main() {
  group('added_qty', () {
    test('parsed when positive, else 0 (old servers look like 1.3.5)', () {
      expect(_item(1, 'Сметана', added: 2).addedQty, 2);
      expect(_item(1, 'Сметана', added: '3').addedQty, 3);
      for (final v in [null, 0, -1, 'x', 2.0]) {
        final n = _item(1, 'Сметана', added: v).addedQty;
        expect(n, v == 2.0 ? 2 : 0, reason: '$v');
      }
      expect(_item(1, 'Сметана', withKey: false).addedQty, 0);
      expect(_item(1, 'Сметана', withKey: false).isAddedByCustomer, isFalse);
    });

    test('copyWith keeps it (a tick must not drop the badge)', () {
      final it = _item(1, 'Сметана', added: 2);
      expect(it.copyWith(pickedAt: DateTime(2026)).addedQty, 2);
    });

    test('unpicked added lines', () {
      final items = [
        _item(1, 'Молоко'),
        _item(2, 'Сметана', added: 2),
        _item(3, 'Хлеб', added: 1, picked: true),
      ];
      expect(addedUnpicked(items).map((i) => i.id), [2]);
    });
  });

  group('screen', () {
    testWidgets('the block lists the added lines with what is still open', (t) async {
      await t.pumpWidget(_app(AddedByCustomerBlock(items: [
        _item(1, 'Молоко'),
        _item(2, 'Сметана 20%', added: 2),
        _item(3, 'Хлеб', added: 1, picked: true),
      ])));
      expect(find.text('Добавлено клиентом'), findsOneWidget);
      expect(find.byKey(const ValueKey('added-line-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('added-line-3')), findsOneWidget);
      expect(find.byKey(const ValueKey('added-line-1')), findsNothing);
      expect(find.text('не собрано: 1'), findsOneWidget);
    });

    testWidgets('no added line: no block', (t) async {
      await t.pumpWidget(_app(AddedByCustomerBlock(items: [_item(1, 'Молоко')])));
      expect(find.byKey(const ValueKey('added-by-customer-block')), findsNothing);
    });

    testWidgets('the line card carries the chip only on added lines', (t) async {
      await t.pumpWidget(_app(Column(children: [
        OrderItemCard(item: _item(2, 'Сметана', added: 2), editable: true, busy: false,
            onQtyChange: (_) {}, onRemove: () {}),
        OrderItemCard(item: _item(1, 'Молоко'), editable: true, busy: false,
            onQtyChange: (_) {}, onRemove: () {}),
      ])));
      expect(find.byKey(const ValueKey('added-by-customer-chip')), findsOneWidget);
      expect(find.text('Добавлено клиентом: +2 шт'), findsOneWidget);
    });

    testWidgets('«Собран» warns while an added line is unticked; back = no', (t) async {
      bool? result;
      final items = [_item(2, 'Сметана', added: 2), _item(1, 'Молоко')];
      await t.pumpWidget(_app(Builder(builder: (c) => ElevatedButton(
            onPressed: () async => result = await confirmAddedBeforePacked(c, items),
            child: const Text('Собран'),
          ))));
      await t.tap(find.text('Собран'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('added-unpicked-dialog')), findsOneWidget);
      expect(find.textContaining('Сметана (+2 шт)'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('added-unpicked-back')));
      await t.pumpAndSettle();
      expect(result, isFalse);
      await t.tap(find.text('Собран'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('added-unpicked-go')));
      await t.pumpAndSettle();
      expect(result, isTrue);
    });

    testWidgets('nothing added or all ticked: no question', (t) async {
      bool? result;
      final items = [_item(2, 'Сметана', added: 2, picked: true), _item(1, 'Молоко')];
      await t.pumpWidget(_app(Builder(builder: (c) => ElevatedButton(
            onPressed: () async => result = await confirmAddedBeforePacked(c, items),
            child: const Text('Собран'),
          ))));
      await t.tap(find.text('Собран'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('added-unpicked-dialog')), findsNothing);
      expect(result, isTrue);
    });
  });

  group('wiring', () {
    test('both «Собран» paths ask first (dropdown and the handover button)', () {
      final src = File('lib/features/orders/presentation/order_details_page.dart').readAsStringSync();
      // 1.3.8: the dropdown path also asks «Пакеты упакованы…» (askPacked).
      expect("status == 'ready-for-delivery' && !await _addedLinesOk(askPacked: true)".allMatches(src).length, 1);
      expect("toStatus == 'ready-for-delivery' && !await _addedLinesOk()".allMatches(src).length, 1);
      // the server's order first (critic MED-1)
      expect(src.contains('await _refetchOrder(timeout: const Duration(seconds: 3));'), isTrue);
      expect(src.contains('AddedByCustomerBlock(items: items)'), isTrue);
    });
  });

  // ── renders (off by default) ───────────────────────────────────────────
  final shots = Platform.environment['AO08_SHOTS'] == '1';
  final outDir = Platform.environment['AO08_SHOTS_DIR'] ?? 'build/ao08_shots';
  testWidgets('render: store order lines with the add-on', (t) async {
    final text = FontLoader('Roboto');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      final bytes = File('test/fonts/NotoSans-$w-subset.ttf').readAsBytesSync();
      text.addFont(Future.value(ByteData.view(bytes.buffer)));
    }
    await text.load();
    final manifest = json.decode(await rootBundle.loadString('FontManifest.json')) as List<dynamic>;
    for (final entry in manifest.cast<Map<String, dynamic>>()) {
      final family = entry['family'] as String;
      if (family == 'Roboto') continue;
      final loader = FontLoader(family);
      for (final f in (entry['fonts'] as List).cast<Map<String, dynamic>>()) {
        loader.addFont(rootBundle.load(f['asset'] as String));
      }
      await loader.load();
    }
    t.view.physicalSize = const Size(1640, 2360);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    final items = [
      _item(1, 'Молоко Петропавловское 2,5% 1 л', picked: true),
      _item(2, 'Сметана Адал 20% 400 г', added: 2),
      _item(3, 'Хлеб Бородинский', added: 1, picked: true),
    ];
    const key = ValueKey('shot');
    await t.pumpWidget(RepaintBoundary(key: key, child: _app(Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AddedByCustomerBlock(items: items),
        const SizedBox(height: 12),
        for (final it in items)
          OrderItemCard(item: it, editable: true, busy: false, onQtyChange: (_) {}, onRemove: () {},
              onPickedToggle: (_) {}),
      ],
    ))));
    await t.pumpAndSettle();
    final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(key));
    await t.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final f = File('$outDir/store_136_added_lines.png');
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync(data!.buffer.asUint8List());
    });
  }, skip: !shots);
}
