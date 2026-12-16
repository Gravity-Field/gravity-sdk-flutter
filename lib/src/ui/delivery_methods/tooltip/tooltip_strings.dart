import 'package:flutter/widgets.dart';

class TooltipStrings {
  static const _close = {'en': 'Close', 'ru': 'Закрыть'};
  static String close(BuildContext context) =>
      _close[Localizations.localeOf(context).languageCode] ?? _close['en']!;
}
