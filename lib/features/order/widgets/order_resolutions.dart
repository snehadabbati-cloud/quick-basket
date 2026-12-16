import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/order_model.dart';
import '../../../models/resolution_models.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import '../../support/support_widgets.dart';

/// Customer wording for a replacement delivery.
String replacementStatusText(OrderModel r) => switch (r.status) {
      OrderStatus.delivered => 'Replacement delivered',
      OrderStatus.cancelled => 'Replacement cancelled',
      OrderStatus.outForDelivery => 'Replacement on the way',
      OrderStatus.partnerAssigned => 'Replacement · delivery partner assigned',
      _ => 'Replacement being packed',
    };

bool _isOpen(OrderModel o) => o.status != OrderStatus.delivered && o.status != OrderStatus.cancelled;

Color _replacementColor(OrderModel r) =>
    r.status == OrderStatus.cancelled ? AppColors.textSecondary : AppColors.primaryDeep;

(IconData, Color) _refundStyle(OrderRefund r) => switch (r.state) {
      'refunded' => (Icons.check_circle_outline_rounded, AppColors.primaryDeep),
      'due' => (Icons.schedule_rounded, AppColors.accentInk),
      _ => (Icons.info_outline_rounded, AppColors.textSecondary),
    };

/// One line per replacement / refund on the My Orders card.
class OrderResolutionSummary extends StatelessWidget {
  final String orderId;
  final List<OrderModel> replacements;
  final void Function(OrderModel replacement) onTrack;

  const OrderResolutionSummary({super.key, required this.orderId, required this.replacements, required this.onTrack});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<String, List<OrderRefund>>>(
      valueListenable: SupabaseService().orderRefundsNotifier,
      builder: (context, all, _) {
        final refunds = (all[orderId] ?? const <OrderRefund>[]).where((r) => !r.isWithdrawn).toList();
        if (replacements.isEmpty && refunds.isEmpty) return const SizedBox.shrink();
        return Container(
          margin: const EdgeInsets.only(top: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(color: AppColors.surfaceMuted, borderRadius: BorderRadius.circular(12)),
          child: Column(
            children: [
              for (final r in replacements)
                _line(
                  Icons.autorenew_rounded,
                  _replacementColor(r),
                  replacementStatusText(r),
                  trackKey: Key('track-replacement-${r.id}'),
                  onTrack: _isOpen(r) ? () => onTrack(r) : null,
                ),
              for (final r in refunds) _line(_refundStyle(r).$1, _refundStyle(r).$2, r.title),
            ],
          ),
        );
      },
    );
  }

  Widget _line(IconData icon, Color color, String text, {Key? trackKey, VoidCallback? onTrack}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: color))),
            if (onTrack != null)
              TextButton(
                key: trackKey,
                onPressed: onTrack,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
                ),
                child: const Text('Track'),
              ),
          ],
        ),
      );
}

/// "Help with this order": what support did, inside the original order.
class OrderResolutionSection extends StatelessWidget {
  final String orderId;
  final String orderNumber;
  final List<OrderModel> replacements;
  final void Function(OrderModel replacement) onTrack;

  /// Space around the section. Nothing at all is shown when there is nothing to list.
  final EdgeInsets padding;

  const OrderResolutionSection({
    super.key,
    required this.orderId,
    required this.orderNumber,
    required this.replacements,
    required this.onTrack,
    this.padding = const EdgeInsets.only(top: 16),
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<String, List<OrderRefund>>>(
      valueListenable: SupabaseService().orderRefundsNotifier,
      builder: (context, all, _) {
        final refunds = all[orderId] ?? const <OrderRefund>[];
        if (replacements.isEmpty && refunds.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: padding,
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: qbCard(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('Help with this order', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
                for (final r in replacements) _replacement(context, r),
                for (final r in refunds) _refund(r),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _replacement(BuildContext context, OrderModel r) {
    final items = r.items.map((i) => '${i.quantity} × ${i.product.name} (${i.variant.unit})').join(', ');
    return _row(
      Icons.autorenew_rounded,
      _replacementColor(r),
      replacementStatusText(r),
      [if (items.isNotEmpty) items, 'Free of charge · ${qbFriendlyDate(r.createdAt)}'],
      action: _isOpen(r)
          ? OutlinedButton(onPressed: () => onTrack(r), child: const Text('Track replacement'))
          : r.status == OrderStatus.delivered
              ? TextButton(
                  style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                  onPressed: () => CustomerSupport.openForOrder(context, orderId: r.id, orderNumber: orderNumber),
                  child: const Text('Problem with this replacement?'),
                )
              : null,
    );
  }

  Widget _refund(OrderRefund r) {
    final (icon, color) = _refundStyle(r);
    return _row(icon, color, r.title, [
      if ((r.itemsText ?? '').isNotEmpty) r.itemsText!,
      if (r.isRefunded && r.payoutReference != null) 'Reference ${r.payoutReference}',
      if (r.isRefunded && r.completedAt != null) qbFriendlyDate(r.completedAt!),
      if (r.state == 'due') 'We will confirm here once the payment is made.',
    ]);
  }

  Widget _row(IconData icon, Color color, String title, List<String> lines, {Widget? action}) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: color)),
                  for (final l in lines)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(l, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                    ),
                  if (action != null) Padding(padding: const EdgeInsets.only(top: 6), child: action),
                ],
              ),
            ),
          ],
        ),
      );
}
