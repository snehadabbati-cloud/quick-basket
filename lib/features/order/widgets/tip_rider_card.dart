import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/order_model.dart';
import '../../../models/tip_models.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import '../payments/razorpay_checkout.dart';

/// Server calls the tip card makes. Replaced with fakes in widget tests.
class TipBackend {
  final Future<OrderTipState?> Function(String orderId) load;
  final Future<TipPaymentSession> Function(String orderId, int rupees) start;
  final Future<CheckoutResult> Function(TipPaymentSession session, String description) pay;
  final Future<String> Function(String razorpayOrderId, {String? paymentId, String? signature}) verify;

  const TipBackend({required this.load, required this.start, required this.pay, required this.verify});

  factory TipBackend.live() {
    final svc = SupabaseService();
    final checkout = RazorpayCheckout.platform();
    return TipBackend(
      load: svc.getOrderTip,
      start: (orderId, rupees) => svc.createTipOrder(orderId: orderId, amountRupees: rupees),
      pay: (s, description) => checkout.open(s,
          description: description, contact: svc.currentUser?.phone, email: svc.currentUser?.email),
      verify: (orderId, {paymentId, signature}) =>
          svc.verifyTipPayment(razorpayOrderId: orderId, paymentId: paymentId, signature: signature),
    );
  }
}

/// Delivered-order card: tip the delivery partner after delivery
/// (₹10/20/30/50 or a custom amount up to ₹500, within 48 hours, once per
/// order). Payments run in Razorpay TEST MODE and are labelled as such; the
/// server verifies every payment before the rider is credited.
class PostDeliveryTipCard extends StatefulWidget {
  final OrderModel order;

  /// Null = the real server and Razorpay Checkout.
  final TipBackend? backend;
  const PostDeliveryTipCard({super.key, required this.order, this.backend});

  static const presets = [10, 20, 30, 50];

  @override
  State<PostDeliveryTipCard> createState() => _PostDeliveryTipCardState();
}

class _PostDeliveryTipCardState extends State<PostDeliveryTipCard> {
  late final TipBackend _backend = widget.backend ?? TipBackend.live();
  final _custom = TextEditingController();
  OrderTipState? _state;
  bool _loading = true;
  bool _busy = false;
  int? _selected = 20;
  bool _customMode = false;
  String? _message;
  _Tone _tone = _Tone.info;
  String? _lastRazorpayOrder;

  bool get _enabled => widget.backend != null || SupabaseService().canRateOrder(widget.order);

  @override
  void initState() {
    super.initState();
    if (_enabled) {
      _load();
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    _custom.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final s = await _backend.load(widget.order.id);
    if (mounted) {
      setState(() {
        _state = s;
        _loading = false;
      });
    }
  }

  int? get _amount {
    if (!_customMode) return _selected;
    final v = int.tryParse(_custom.text.trim());
    return v != null && v >= 1 && v <= 500 ? v : null;
  }

  void _say(String msg, {bool error = false, bool success = false}) {
    if (mounted) {
      setState(() {
        _message = msg;
        _tone = error ? _Tone.error : (success ? _Tone.success : _Tone.info);
      });
    }
  }

  Future<void> _tip() async {
    final amount = _amount;
    if (amount == null) {
      _say('Enter a tip from ₹1 to ₹500.', error: true);
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final session = await _backend.start(widget.order.id, amount);
      _lastRazorpayOrder = session.razorpayOrderId;
      final result = await _backend.pay(session, 'Tip for ${widget.order.riderName ?? 'your delivery partner'}');
      switch (result) {
        case CheckoutSuccess(:final paymentId, :final signature):
          final status = await _backend.verify(session.razorpayOrderId, paymentId: paymentId, signature: signature);
          _sayStatus(status, amount);
        case CheckoutCancelled():
          // Ask the server anyway: it records what Razorpay saw.
          await _backend.verify(session.razorpayOrderId).catchError((_) => 'created');
          _say('Payment cancelled. No money was taken.');
        case CheckoutFailed(:final message):
          final status = await _backend.verify(session.razorpayOrderId).catchError((_) => 'failed');
          if (status == 'paid') {
            _sayStatus(status, amount);
          } else {
            _say('Payment failed. No money was taken — you can try again. ($message)', error: true);
          }
        case CheckoutUnavailable(:final message):
          _say(message, error: true);
      }
    } catch (e) {
      _say(e.toString(), error: true);
    }
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  void _sayStatus(String status, int amount) {
    switch (status) {
      case 'paid':
        _say('Thank you! ₹$amount tip sent to ${widget.order.riderName ?? 'your delivery partner'}.', success: true);
      case 'pending':
        _say('Payment received by Razorpay. Confirming it — this can take a minute.');
      case 'refund_required':
        _say('This order already has a tip. The extra payment will be refunded.', error: true);
      default:
        _say('The payment was not completed. No tip was recorded.', error: true);
    }
  }

  Future<void> _recheck() async {
    final pending = _lastRazorpayOrder ?? _state?.postDeliveryTip?.razorpayOrderId;
    setState(() => _busy = true);
    try {
      if (pending != null) {
        final status = await _backend.verify(pending);
        _sayStatus(status, _state?.postDeliveryTip?.amount.round() ?? 0);
      }
    } catch (e) {
      _say(e.toString(), error: true);
    }
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled) return const SizedBox.shrink();
    if (_loading) return const SizedBox(height: 64, child: Center(child: CircularProgressIndicator(strokeWidth: 2)));
    final s = _state;
    if (s == null) return const SizedBox.shrink();
    final paid = s.paidTip;
    final pending = s.postDeliveryTip?.isPending == true;
    if (!s.eligible && paid == null && !pending) return const SizedBox.shrink(); // closed, never tipped

    final rider = widget.order.riderName ?? 'your delivery partner';
    return Container(
      key: const ValueKey('post_delivery_tip_card'),
      padding: const EdgeInsets.all(16),
      decoration: qbCard(radius: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(color: AppColors.primaryLight, borderRadius: BorderRadius.circular(12)),
                child: const Icon(Icons.volunteer_activism_rounded, color: AppColors.primaryDeep),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(paid != null ? 'You tipped ₹${paid.amount.toStringAsFixed(0)}' : 'Tip $rider',
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 2),
                    Text(
                      paid != null
                          ? 'Thank you! 100% of your tip goes to $rider.'
                          : pending
                              ? 'Confirming your tip payment…'
                              : '100% goes to $rider. You can tip until ${s.windowEndsAt == null ? '48 hours after delivery' : qbFriendlyDate(s.windowEndsAt!)}.',
                      style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary, height: 1.35),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if ((paid ?? s.postDeliveryTip)?.isTest ?? true) ...[
            const SizedBox(height: 10),
            const _TestModeBanner(),
          ],
          if (s.eligible) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final a in PostDeliveryTipCard.presets)
                  ChoiceChip(
                    key: ValueKey('tip_chip_$a'),
                    label: Text('₹$a'),
                    selected: !_customMode && _selected == a,
                    onSelected: _busy ? null : (_) => setState(() {
                          _customMode = false;
                          _selected = a;
                        }),
                  ),
                ChoiceChip(
                  key: const ValueKey('tip_chip_custom'),
                  label: const Text('Custom'),
                  selected: _customMode,
                  onSelected: _busy ? null : (_) => setState(() => _customMode = true),
                ),
              ],
            ),
            if (_customMode) ...[
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('tip_custom_field'),
                controller: _custom,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(3)],
                decoration: const InputDecoration(prefixText: '₹ ', hintText: '1 – 500', isDense: true),
                onChanged: (_) => setState(() {}),
              ),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                key: const ValueKey('tip_pay_button'),
                onPressed: _busy || _amount == null ? null : _tip,
                child: Text(_busy ? 'Please wait…' : (_amount == null ? 'Enter ₹1 – ₹500' : 'Tip ₹$_amount')),
              ),
            ),
          ],
          if (pending && (_lastRazorpayOrder ?? s.postDeliveryTip?.razorpayOrderId) != null) ...[
            const SizedBox(height: 10),
            OutlinedButton(onPressed: _busy ? null : _recheck, child: const Text('Check payment')),
          ],
          if (_message != null) ...[
            const SizedBox(height: 10),
            Text(_message!,
                key: const ValueKey('tip_message'),
                style: TextStyle(
                    fontSize: 12.5, fontWeight: FontWeight.w700, color: switch (_tone) { _Tone.error => AppColors.error, _Tone.success => AppColors.primaryDeep, _Tone.info => AppColors.textSecondary })),
          ],
        ],
      ),
    );
  }
}

/// Colour of the card's status line: green only for a confirmed tip.
enum _Tone { success, info, error }

class _TestModeBanner extends StatelessWidget {
  const _TestModeBanner();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('tip_test_mode_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(color: const Color(0xFFFFF4D1), borderRadius: BorderRadius.circular(10)),
      child: const Text(
        'TEST MODE · Razorpay test payment — no real money is charged or sent.',
        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: Color(0xFF7A5B00)),
      ),
    );
  }
}
