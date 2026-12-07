// «Если товара нет в наличии» (257): what the customer chose at checkout, for
// the picker. order-service also acts on it: «Заменить без звонка» applies a
// replacement at once; «Позвонить мне» applies it when the store could not get
// through (switch in the picker) or when the 20-minute answer window ends.
//
// mi07 (1.3.5): the customer can also choose PER LINE (items[].missing_choice
// 'replace' | 'remove') and the order-level «offer»: propose a replacement in
// the app, the customer answers with the photo and price; no answer in 20
// minutes and the line says replace, the server applies it.
import 'package:flutter/material.dart';

import '_sub_tokens.dart';

/// The three values order-service stores; null on orders from older apps.
class MissingItemChoice {
  static const callThenReplace = 'call_then_replace';
  static const replace = 'replace';
  static const remove = 'remove';
  static const offer = 'offer';

  /// One line for the picker, or null when the customer made no choice.
  static String? label(String? v) => switch (v) {
        callThenReplace =>
          'Позвонить. Если не дозвонитесь, заменить на похожий',
        replace => 'Заменить на похожий без звонка',
        remove => 'Не звонить и не заменять: убрать товар',
        offer => 'Предложите замену в приложении: клиент ответит за 20 минут',
        _ => null,
      };

  static IconData icon(String? v) => switch (v) {
        callThenReplace => Icons.phone_in_talk_outlined,
        replace || offer => Icons.swap_horiz,
        _ => Icons.remove_circle_outline,
      };
}

/// «Если товара нет: …» — shown on the order and at the top of the picker.
class MissingItemChoiceBanner extends StatelessWidget {
  const MissingItemChoiceBanner({super.key, required this.choice});
  final String? choice;

  @override
  Widget build(BuildContext context) {
    final text = MissingItemChoice.label(choice);
    if (text == null) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('missing-item-choice-banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: ST.milk,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(MissingItemChoice.icon(choice), size: 18, color: ST.brand),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                const TextSpan(
                    text: 'Если нет товара: ',
                    style: TextStyle(fontWeight: FontWeight.w700)),
                TextSpan(text: text),
              ]),
              style: const TextStyle(fontSize: 14, height: 1.3),
            ),
          ),
        ],
      ),
    );
  }
}

/// mi07: what «Нет в наличии» on a line does.
enum MissingAction {
  /// Remove the line with its refund (its usual confirmation).
  remove,

  /// Open the substitute picker (the store proposes, the server decides
  /// whether it applies at once or waits for the customer).
  pickSubstitute,
}

/// mi07: the decision behind «Нет в наличии» on one line, kept pure so it is
/// tested on its own.
///
///   * the line's own choice wins: 'remove' always removes; 'replace' opens
///     the picker when this manager has the substitution flow, else removes;
///   * no line choice (old orders, old server, switch off): exactly 1.3.4,
///     order-level 'remove' removes, anything else picks when the flag is on.
MissingAction missingActionFor({
  required String? orderChoice,
  required String? lineChoice,
  required bool substitutionFlag,
}) {
  if (lineChoice == MissingItemChoice.remove) return MissingAction.remove;
  if (lineChoice == MissingItemChoice.replace) {
    return substitutionFlag ? MissingAction.pickSubstitute : MissingAction.remove;
  }
  if (orderChoice == MissingItemChoice.remove) return MissingAction.remove;
  return substitutionFlag ? MissingAction.pickSubstitute : MissingAction.remove;
}

/// mi07: the customer's choice for ONE line, on the line itself, so the
/// picker sees it at a glance on the iPad. Nothing at all when the line has
/// no choice (the order looks exactly as in 1.3.4).
class LineMissingChoiceChip extends StatelessWidget {
  const LineMissingChoiceChip({super.key, required this.choice});
  final String? choice;

  static String? label(String? v) => switch (v) {
        MissingItemChoice.replace => 'Нет: заменить похожим',
        MissingItemChoice.remove => 'Нет: убрать, не заменять',
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final text = label(choice);
    if (text == null) return const SizedBox.shrink();
    final isRemove = choice == MissingItemChoice.remove;
    final fg = isRemove ? const Color(0xFFB3261E) : ST.brand;
    final bg = isRemove ? const Color(0xFFFDECEA) : ST.milk;
    return Container(
      key: ValueKey('line-missing-choice-$choice'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(ST.rChip),
        border: Border.all(color: fg.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(isRemove ? Icons.remove_circle_outline : Icons.swap_horiz,
              size: 18, color: fg),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w700, color: fg),
            ),
          ),
        ],
      ),
    );
  }
}
