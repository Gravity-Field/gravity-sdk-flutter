import 'package:flutter/widgets.dart';

/// Owned by one showing, so disposable product renderers share its counts.
class ProductImpressionLedger {
  final _scopes = <String, Set<Object>>{};

  Set<Object> forScope(String scope) => _scopes.putIfAbsent(scope, () => {});
}

class ProductImpressionScope extends InheritedWidget {
  const ProductImpressionScope({
    super.key,
    required this.ledger,
    required super.child,
  });

  final ProductImpressionLedger ledger;

  static ProductImpressionLedger? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ProductImpressionScope>()?.ledger;

  @override
  bool updateShouldNotify(ProductImpressionScope oldWidget) => ledger != oldWidget.ledger;
}
