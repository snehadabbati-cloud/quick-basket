import 'package:flutter/material.dart';
import '../core/constants/app_colors.dart';
import '../models/order_model.dart';
import 'qb_ui.dart';

/// "Replacement for QB-833409" for staff and riders, who handle a replacement
/// as its own order. Takes no space on ordinary orders.
class ReplacementTag extends StatelessWidget {
  final OrderModel order;
  final EdgeInsets padding;
  const ReplacementTag(this.order, {super.key, this.padding = const EdgeInsets.only(top: 6)});

  @override
  Widget build(BuildContext context) {
    final label = order.replacementLabel;
    if (label == null) return const SizedBox.shrink();
    return Padding(
      padding: padding,
      child: QbPill(
        label: label,
        background: AppColors.accentLight,
        foreground: AppColors.accentInk,
      ),
    );
  }
}
