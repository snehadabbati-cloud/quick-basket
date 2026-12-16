/// Ticket resolutions: replacement and refund (staff only).
/// Rules live in supabase/migrations/20261210000000_ticket_resolutions.sql.
library;

int _int(Object? v) => (v as num?)?.toInt() ?? 0;
double _num(Object? v) => (v as num?)?.toDouble() ?? double.tryParse('$v') ?? 0;

String rupeesFromPaise(int paise) =>
    paise % 100 == 0 ? '₹${paise ~/ 100}' : '₹${(paise / 100).toStringAsFixed(2)}';

/// One line of the ticket's order, with what can still be resolved.
class ResolutionItem {
  final String orderItemId;
  final String productName;
  final String variantUnit;
  final double unitPrice;
  final int quantity;
  final int resolvedQty;
  final int remaining;
  final int refundEachPaise; // price minus its share of the coupon
  final int inStock;

  const ResolutionItem({
    required this.orderItemId,
    required this.productName,
    required this.variantUnit,
    required this.unitPrice,
    required this.quantity,
    required this.resolvedQty,
    required this.remaining,
    required this.refundEachPaise,
    required this.inStock,
  });

  factory ResolutionItem.fromJson(Map<String, dynamic> j) => ResolutionItem(
        orderItemId: '${j['order_item_id']}',
        productName: '${j['product_name'] ?? 'Item'}',
        variantUnit: '${j['variant_unit'] ?? ''}',
        unitPrice: _num(j['unit_price']),
        quantity: _int(j['quantity']),
        resolvedQty: _int(j['resolved_qty']),
        remaining: _int(j['remaining']),
        refundEachPaise: _int(j['refund_each_paise']),
        inStock: _int(j['in_stock']),
      );
}

class TicketResolution {
  final String id;
  final String kind; // replacement | refund
  final String status; // pending | completed | cancelled
  final int amountPaise;
  final bool isRealMoney;
  final String? payoutMethod; // upi | cash | bank | simulated
  final String? payoutReference;
  final String? note;
  final String? cancelledReason;
  final String? itemsText;
  final String? replacementOrderId;
  final String? replacementOrderNumber;
  final String? replacementOrderStatus;
  final String? createdByName;
  final DateTime createdAt;

  const TicketResolution({
    required this.id,
    required this.kind,
    required this.status,
    required this.createdAt,
    this.amountPaise = 0,
    this.isRealMoney = false,
    this.payoutMethod,
    this.payoutReference,
    this.note,
    this.cancelledReason,
    this.itemsText,
    this.replacementOrderId,
    this.replacementOrderNumber,
    this.replacementOrderStatus,
    this.createdByName,
  });

  bool get isRefund => kind == 'refund';
  bool get isPending => status == 'pending';

  /// Short status for the admin list.
  String get statusLabel {
    if (status == 'cancelled') return isRefund ? 'Withdrawn' : 'Cancelled';
    if (isRefund) {
      if (status == 'completed') {
        return switch (payoutMethod) {
          'upi' => 'Paid by UPI',
          'cash' => 'Paid in cash',
          'bank' => 'Paid by bank transfer',
          _ => 'Recorded (Test Mode)',
        };
      }
      return isRealMoney ? 'Refund due' : 'Due (Test Mode)';
    }
    return status == 'completed' ? 'Delivered' : 'On its way';
  }

  factory TicketResolution.fromJson(Map<String, dynamic> j) => TicketResolution(
        id: '${j['id']}',
        kind: '${j['kind'] ?? 'refund'}',
        status: '${j['status'] ?? 'pending'}',
        amountPaise: _int(j['amount_paise']),
        isRealMoney: j['is_real_money'] == true,
        payoutMethod: j['payout_method']?.toString(),
        payoutReference: j['payout_reference']?.toString(),
        note: j['note']?.toString(),
        cancelledReason: j['cancelled_reason']?.toString(),
        itemsText: j['items_text']?.toString(),
        replacementOrderId: j['replacement_order_id']?.toString(),
        replacementOrderNumber: j['replacement_order_number']?.toString(),
        replacementOrderStatus: j['replacement_order_status']?.toString(),
        createdByName: j['created_by_name']?.toString(),
        createdAt: DateTime.tryParse('${j['created_at']}')?.toLocal() ?? DateTime.now(),
      );
}

class ResolutionOptions {
  final bool canResolve;
  final String? reason;
  final String? orderNumber;
  final bool isRealMoney; // cash on delivery
  final int refundCapPaise;
  final int refundedPaise;
  final List<ResolutionItem> items;
  final List<TicketResolution> resolutions;

  const ResolutionOptions({
    required this.canResolve,
    required this.items,
    required this.resolutions,
    this.reason,
    this.orderNumber,
    this.isRealMoney = false,
    this.refundCapPaise = 0,
    this.refundedPaise = 0,
  });

  int get refundLeftPaise => (refundCapPaise - refundedPaise).clamp(0, 1 << 31);
  bool get anyRemaining => items.any((i) => i.remaining > 0);

  factory ResolutionOptions.fromJson(Map<String, dynamic> j) {
    final o = Map<String, dynamic>.from(j['order'] as Map? ?? const {});
    return ResolutionOptions(
      canResolve: j['can_resolve'] == true,
      reason: j['reason']?.toString(),
      orderNumber: o['order_number']?.toString(),
      isRealMoney: o['is_real_money'] == true,
      refundCapPaise: _int(o['refund_cap_paise']),
      refundedPaise: _int(o['refunded_paise']),
      items: [
        for (final i in (j['items'] as List? ?? const [])) ResolutionItem.fromJson(Map<String, dynamic>.from(i as Map)),
      ],
      resolutions: [
        for (final r in (j['resolutions'] as List? ?? const []))
          TicketResolution.fromJson(Map<String, dynamic>.from(r as Map)),
      ],
    );
  }
}

/// A refund as the customer sees it (my_order_refunds). The server decides the
/// state; "refunded" means staff recorded the actual payment.
class OrderRefund {
  final String id;
  final String orderId;
  final int amountPaise;
  final String state; // due | refunded | test_recorded | withdrawn
  final String? payoutMethod;
  final String? payoutReference;
  final String? itemsText;
  final DateTime? completedAt;

  const OrderRefund({
    required this.id,
    required this.orderId,
    required this.amountPaise,
    required this.state,
    this.payoutMethod,
    this.payoutReference,
    this.itemsText,
    this.completedAt,
  });

  bool get isRefunded => state == 'refunded';
  bool get isWithdrawn => state == 'withdrawn';
  String get amount => rupeesFromPaise(amountPaise);

  String get title => switch (state) {
        'refunded' => 'Refund of $amount sent${switch (payoutMethod) {
            'upi' => ' by UPI',
            'cash' => ' in cash',
            'bank' => ' by bank transfer',
            _ => '',
          }}',
        'test_recorded' => 'Test Mode refund of $amount · no real money moved',
        'withdrawn' => 'Refund of $amount withdrawn',
        _ => 'Refund of $amount approved · not sent yet',
      };

  factory OrderRefund.fromJson(Map<String, dynamic> j) => OrderRefund(
        id: '${j['id']}',
        orderId: '${j['order_id']}',
        amountPaise: _int(j['amount_paise']),
        state: '${j['state'] ?? 'due'}',
        payoutMethod: j['payout_method']?.toString(),
        payoutReference: j['payout_reference']?.toString(),
        itemsText: j['items_text']?.toString(),
        completedAt: DateTime.tryParse('${j['completed_at']}')?.toLocal(),
      );
}

/// Staff's choice in the Resolve dialog.
class ResolutionPick {
  final String orderItemId;
  final int quantity;
  const ResolutionPick(this.orderItemId, this.quantity);
  Map<String, dynamic> toJson() => {'order_item_id': orderItemId, 'quantity': quantity};
}
