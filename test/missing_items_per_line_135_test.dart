// mi07 (1.3.5): the customer's per-line «если не будет» (items[].missing_choice)
// is parsed, shown on the line, and decides what «Нет в наличии» does.
//
// Render (off by default):
//   MI07_SHOTS=1 flutter test test/missing_items_per_line_135_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:admin_fmart/features/orders/models/order_models.dart';
import 'package:admin_fmart/features/orders/presentation/missing_item_choice_banner.dart';
import 'package:admin_fmart/features/orders/presentation/widgets/order_item_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _line(int id, String name, Object? choice, {bool withKey = true}) => {
      'id': id,
      'product_id': 66000 + id,
      'qty': 2,
      'price': '990.00',
      'total': '1980.00',
      'product': {'name': name, 'sku': '487000$id', 'image_url': null, 'in_stock': true, 'on_sale': false},
      if (withKey) 'missing_choice': choice,
    };

Future<void> _loadFonts() async {
  final text = FontLoader('Roboto');
  for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
    final bytes = File('test/fonts/NotoSans-$w-subset.ttf').readAsBytesSync();
    text.addFont(Future.value(ByteData.view(bytes.buffer)));
  }
  await text.load();
  // Material icons and any bundled family, as in weight_admin_screenshots_test.
  final manifest = json.decode(await rootBundle.loadString('FontManifest.json'))
      as List<dynamic>;
  for (final entry in manifest.cast<Map<String, dynamic>>()) {
    final family = entry['family'] as String;
    if (family == 'Roboto') continue;
    final loader = FontLoader(family);
    for (final f in (entry['fonts'] as List).cast<Map<String, dynamic>>()) {
      loader.addFont(rootBundle.load(f['asset'] as String));
    }
    await loader.load();
  }
  // Monospace (the barcode chip) falls back to the same Noto subset.
  for (final fam in ['monospace', 'Courier', 'RobotoMono']) {
    final l = FontLoader(fam);
    l.addFont(Future.value(ByteData.view(
        File('test/fonts/NotoSans-Medium-subset.ttf').readAsBytesSync().buffer)));
    await l.load();
  }
}

Widget _list(List<OrderItem> items) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFFEE6F00)),
      home: Scaffold(
        appBar: AppBar(title: const Text('Заказ №100700 · Сборка')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const MissingItemChoiceBanner(choice: MissingItemChoice.offer),
            const SizedBox(height: 8),
            for (final it in items) OrderItemCard(item: it),
          ],
        ),
      ),
    );

void main() {
  group('parse items[].missing_choice', () {
    test('replace / remove read as is', () {
      expect(OrderItem.fromJson(_line(1, 'a', 'replace')).missingChoice, 'replace');
      expect(OrderItem.fromJson(_line(1, 'a', 'remove')).missingChoice, 'remove');
    });
    test('absent key (old server, switch off) is null', () {
      expect(OrderItem.fromJson(_line(1, 'a', null, withKey: false)).missingChoice, isNull);
    });
    test('null, unknown, wrong type are null, never a guess', () {
      for (final v in [null, 'offer', 'REPLACE', '', 1, true, <String>[], {'a': 1}]) {
        expect(OrderItem.fromJson(_line(1, 'a', v)).missingChoice, isNull, reason: '$v');
      }
    });
    test('copyWith keeps it', () {
      final it = OrderItem.fromJson(_line(1, 'a', 'remove'));
      expect(it.copyWith(qty: 1).missingChoice, 'remove');
      expect(it.copyWith(pickedAt: DateTime(2026)).missingChoice, 'remove');
    });
  });

  group('missingActionFor', () {
    MissingAction f(String? o, String? l, bool flag) =>
        missingActionFor(orderChoice: o, lineChoice: l, substitutionFlag: flag);

    test('line remove always removes', () {
      for (final o in [null, 'replace', 'call_then_replace', 'offer', 'remove']) {
        expect(f(o, 'remove', true), MissingAction.remove);
        expect(f(o, 'remove', false), MissingAction.remove);
      }
    });
    test('line replace picks when the flag is on, even if the order said remove', () {
      expect(f('remove', 'replace', true), MissingAction.pickSubstitute);
      expect(f('offer', 'replace', true), MissingAction.pickSubstitute);
      expect(f(null, 'replace', false), MissingAction.remove);
    });
    test('no line choice = 1.3.4 rules exactly', () {
      expect(f('remove', null, true), MissingAction.remove);
      expect(f('replace', null, true), MissingAction.pickSubstitute);
      expect(f('call_then_replace', null, true), MissingAction.pickSubstitute);
      expect(f('offer', null, true), MissingAction.pickSubstitute);
      expect(f(null, null, true), MissingAction.pickSubstitute);
      expect(f(null, null, false), MissingAction.remove);
      expect(f('replace', null, false), MissingAction.remove);
    });
  });

  test('order-level labels: offer added, old ones kept', () {
    expect(MissingItemChoice.label('offer'),
        'Предложите замену в приложении: клиент ответит за 20 минут');
    expect(MissingItemChoice.label('replace'), 'Заменить на похожий без звонка');
    expect(MissingItemChoice.label('remove'), 'Не звонить и не заменять: убрать товар');
    expect(MissingItemChoice.label('call_then_replace'), isNotNull);
    expect(MissingItemChoice.label(null), isNull);
    for (final v in ['offer', 'replace', 'remove', 'call_then_replace']) {
      expect(MissingItemChoice.label(v)!.contains(' - '), isFalse);
      expect(MissingItemChoice.label(v)!.contains('—'), isFalse);
    }
  });

  testWidgets('chips on lines; nothing on a line without a choice', (t) async {
    t.view.physicalSize = const Size(1024, 1366);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final items = [
      OrderItem.fromJson(_line(1, 'Сыр Брест-Литовск классический 45% 200 г', 'replace')),
      OrderItem.fromJson(_line(2, 'Молоко Lactel ультрапастеризованное 3,2% 1 л очень длинное название для проверки переноса строки на iPad', 'remove')),
      OrderItem.fromJson(_line(3, 'Хлеб Бородинский', null, withKey: false)),
    ];
    await t.pumpWidget(_list(items));
    await t.pump();
    expect(find.text('Нет: заменить похожим'), findsOneWidget);
    expect(find.text('Нет: убрать, не заменять'), findsOneWidget);
    expect(find.byKey(const ValueKey('line-missing-choice-replace')), findsOneWidget);
    expect(find.byKey(const ValueKey('line-missing-choice-remove')), findsOneWidget);
    expect(find.byType(LineMissingChoiceChip), findsNWidgets(2));
    expect(t.takeException(), isNull);
  });

  testWidgets('narrow width (500, the base card already overflows at 360): long chip text does not overflow', (t) async {
    t.view.physicalSize = const Size(500, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(_list([OrderItem.fromJson(_line(1, 'x' * 120, 'remove'))]));
    await t.pump();
    expect(t.takeException(), isNull);
  });

  testWidgets('render PNG (MI07_SHOTS=1)', (t) async {
    if (Platform.environment['MI07_SHOTS'] != '1') return;
    await _loadFonts();
    t.view.physicalSize = const Size(1024, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(_list([
      OrderItem.fromJson(_line(1, 'Сыр Брест-Литовск классический 45% 200 г', 'replace')),
      OrderItem.fromJson(_line(2, 'Молоко Lactel ультрапастеризованное 3,2% 1 л', 'remove')),
      OrderItem.fromJson(_line(3, 'Хлеб Бородинский нарезка 400 г', null, withKey: false)),
    ]));
    await t.pump();
    final view = t.binding.renderViews.first;
    final layer = view.debugLayer! as OffsetLayer;
    await t.runAsync(() async {
      final ui.Image img = await layer.toImage(Offset.zero & view.size);
      final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
      final out = Platform.environment['MI07_SHOTS_OUT'] ??
          '${Platform.environment['HOME']}/Desktop/F-Mart_нет_в_наличии_экраны/store_picking_chips.png';
      File(out)..parent.createSync(recursive: true)..writeAsBytesSync(bytes!.buffer.asUint8List());
    });
  });
}
