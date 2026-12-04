/// Tips and rider earnings (Phase 2). Everything here is read from Supabase;
/// the app never decides whether a payment succeeded.
library;

/// Labels for a tip's transaction mode. Test and simulated money is never real.
class TipModes {
  TipModes._();

  static bool isRealMoney(String mode) => mode == 'live' || mode == 'cash';

  static String label(String mode) => switch (mode) {
        'test' => 'TEST MODE',
        'simulated' => 'SIMULATED',
        'cash' => 'CASH',
        'live' => 'LIVE',
        _ => mode.toUpperCase(),
      };

  static String explain(String mode) => switch (mode) {
        'test' => 'Razorpay Test Mode — no real money was charged.',
        'simulated' => 'Online checkout is simulated — not real money.',
        'cash' => 'Paid in cash at the door.',
        _ => '',
      };
}

/// One tip as the customer sees it.
class TipInfo {
  final double amount;

  /// created | pending | paid | collected | awaiting_delivery | failed |
  /// cancelled | void | refund_required
  final String status;
  final String transactionMode;
  final DateTime? paidAt;

  /// Lets the customer ask the server to re-check a pending payment.
  final String? razorpayOrderId;

  const TipInfo({required this.amount, required this.status, required this.transactionMode, this.paidAt, this.razorpayOrderId});

  factory TipInfo.fromJson(Map<String, dynamic> j) => TipInfo(
        amount: (j['amount'] as num?)?.toDouble() ?? 0,
        status: j['status'] as String? ?? 'created',
        transactionMode: j['transaction_mode'] as String? ?? 'test',
        paidAt: DateTime.tryParse(j['paid_at'] as String? ?? '')?.toLocal(),
        razorpayOrderId: j['razorpay_order_id'] as String?,
      );

  bool get isPaid => status == 'paid' || status == 'collected';
  bool get isPending => status == 'pending';
  bool get isTest => transactionMode == 'test';
}

/// Tip state of one delivered order (my_order_tip).
class OrderTipState {
  final bool eligible;

  /// Why tipping is not possible: TIP_NOT_ALLOWED, TIP_WINDOW_CLOSED,
  /// TIP_ALREADY_PAID, NOT_YOUR_ORDER.
  final String? code;
  final String? reason;
  final DateTime? windowEndsAt;
  final TipInfo? postDeliveryTip;
  final TipInfo? checkoutTip;

  const OrderTipState({
    required this.eligible,
    this.code,
    this.reason,
    this.windowEndsAt,
    this.postDeliveryTip,
    this.checkoutTip,
  });

  factory OrderTipState.fromJson(Map<String, dynamic> j) => OrderTipState(
        eligible: j['eligible'] == true,
        code: j['code'] as String?,
        reason: j['reason'] as String?,
        windowEndsAt: DateTime.tryParse(j['window_ends_at'] as String? ?? '')?.toLocal(),
        postDeliveryTip: j['post_delivery_tip'] is Map ? TipInfo.fromJson(Map<String, dynamic>.from(j['post_delivery_tip'])) : null,
        checkoutTip: j['checkout_tip'] is Map ? TipInfo.fromJson(Map<String, dynamic>.from(j['checkout_tip'])) : null,
      );

  TipInfo? get paidTip => postDeliveryTip != null && postDeliveryTip!.isPaid ? postDeliveryTip : null;
}

/// What create_tip_order returned: everything Razorpay Checkout needs.
/// Contains the PUBLIC key id only; the secret stays in Supabase.
class TipPaymentSession {
  final String tipId;
  final String razorpayOrderId;
  final String keyId;
  final int amountPaise;
  final String currency;
  final bool testMode;

  const TipPaymentSession({
    required this.tipId,
    required this.razorpayOrderId,
    required this.keyId,
    required this.amountPaise,
    this.currency = 'INR',
    required this.testMode,
  });

  factory TipPaymentSession.fromJson(Map<String, dynamic> j) => TipPaymentSession(
        tipId: j['tip_id'] as String,
        razorpayOrderId: j['razorpay_order_id'] as String,
        keyId: j['key_id'] as String,
        amountPaise: (j['amount_paise'] as num).toInt(),
        currency: j['currency'] as String? ?? 'INR',
        testMode: j['test_mode'] == true,
      );

  double get amount => amountPaise / 100;
}

/// One line of the rider earnings ledger.
class EarningsLedgerEntry {
  final String id;
  final String? orderNumber;

  /// checkout_tip | post_delivery_tip
  final String entryType;
  final double amount;
  final String transactionMode;
  final bool isRealMoney;
  final String payoutStatus;
  final String? note;
  final DateTime createdAt;

  const EarningsLedgerEntry({
    required this.id,
    this.orderNumber,
    required this.entryType,
    required this.amount,
    required this.transactionMode,
    required this.isRealMoney,
    required this.payoutStatus,
    this.note,
    required this.createdAt,
  });

  factory EarningsLedgerEntry.fromJson(Map<String, dynamic> j) => EarningsLedgerEntry(
        id: j['id'] as String,
        orderNumber: j['order_number'] as String?,
        entryType: j['entry_type'] as String? ?? 'post_delivery_tip',
        amount: (j['amount'] as num?)?.toDouble() ?? 0,
        transactionMode: j['transaction_mode'] as String? ?? 'test',
        isRealMoney: j['is_real_money'] == true,
        payoutStatus: j['payout_status'] as String? ?? 'not_paid_out',
        note: j['note'] as String?,
        createdAt: DateTime.tryParse(j['created_at'] as String? ?? '')?.toLocal() ?? DateTime.now(),
      );

  String get title => entryType == 'checkout_tip' ? 'Checkout tip' : 'Tip after delivery';
}

/// The rider's tip earnings from the ledger (my_rider_earnings).
class RiderEarningsLedger {
  final double realMoneyTotal;
  final double notRealMoneyTotal;
  final double paidOutTotal;
  final bool payoutsEnabled;
  final List<EarningsLedgerEntry> entries;

  const RiderEarningsLedger({
    required this.realMoneyTotal,
    required this.notRealMoneyTotal,
    required this.paidOutTotal,
    required this.payoutsEnabled,
    required this.entries,
  });

  factory RiderEarningsLedger.fromJson(Map<String, dynamic> j) => RiderEarningsLedger(
        realMoneyTotal: (j['real_money_total'] as num?)?.toDouble() ?? 0,
        notRealMoneyTotal: (j['not_real_money_total'] as num?)?.toDouble() ?? 0,
        paidOutTotal: (j['paid_out_total'] as num?)?.toDouble() ?? 0,
        payoutsEnabled: j['payouts_enabled'] == true,
        entries: (j['entries'] as List<dynamic>? ?? [])
            .map((e) => EarningsLedgerEntry.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList(),
      );
}
