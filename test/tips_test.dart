import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/core/constants/app_colors.dart';
import 'package:quick_basket/features/order/payments/razorpay_checkout.dart';
import 'package:quick_basket/features/order/widgets/tip_rider_card.dart';
import 'package:quick_basket/features/rider/controllers/rider_session.dart';
import 'package:quick_basket/features/rider/widgets/tips_ledger_card.dart';
import 'package:quick_basket/models/order_model.dart';
import 'package:quick_basket/models/tip_models.dart';

OrderModel _order() => OrderModel(
      id: '11111111-1111-1111-1111-111111111111',
      orderNumber: 'QB-123456',
      userId: 'u1',
      items: const [],
      itemTotal: 100,
      grandTotal: 100,
      paymentMethod: 'cod',
      status: OrderStatus.delivered,
      riderName: 'Ramesh',
      createdAt: DateTime.now(),
    );

const _eligible = {'eligible': true, 'window_ends_at': '2099-01-01T00:00:00Z'};

/// Fake server + checkout that records what the card asked for.
class _Fake {
  Map<String, dynamic> state;
  CheckoutResult checkoutResult;
  String verifyStatus;
  int? startedWith;
  final verifyCalls = <Map<String, String?>>[];

  _Fake({required this.state, this.checkoutResult = const CheckoutCancelled(), this.verifyStatus = 'paid'});

  TipBackend get backend => TipBackend(
        load: (_) async => OrderTipState.fromJson(state),
        start: (orderId, rupees) async {
          startedWith = rupees;
          return TipPaymentSession(
              tipId: 't1', razorpayOrderId: 'order_X', keyId: 'rzp_test_k', amountPaise: rupees * 100, testMode: true);
        },
        pay: (s, d) async => checkoutResult,
        verify: (orderId, {paymentId, signature}) async {
          verifyCalls.add({'order': orderId, 'payment': paymentId, 'signature': signature});
          if (verifyStatus == 'paid') {
            state = {
              'eligible': false,
              'code': 'TIP_ALREADY_PAID',
              'post_delivery_tip': {'amount': startedWith, 'status': 'paid', 'transaction_mode': 'test'},
            };
          }
          return verifyStatus;
        },
      );
}

Future<void> _pump(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: child))));
  await tester.pumpAndSettle();
}

void main() {
  group('Post-delivery tip card', () {
    testWidgets('offers ₹10/20/30/50 and custom, clearly labelled TEST MODE', (tester) async {
      final f = _Fake(state: Map.of(_eligible));
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      expect(find.text('Tip Ramesh'), findsOneWidget);
      for (final a in [10, 20, 30, 50]) {
        expect(find.byKey(ValueKey('tip_chip_$a')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('tip_chip_custom')), findsOneWidget);
      expect(find.byKey(const ValueKey('tip_test_mode_banner')), findsOneWidget);
      expect(find.textContaining('no real money'), findsOneWidget);
      expect(find.text('Tip ₹20'), findsOneWidget);
    });

    testWidgets('success: the server verifies the signature, then the card shows the paid tip', (tester) async {
      final f = _Fake(
        state: Map.of(_eligible),
        checkoutResult: const CheckoutSuccess(paymentId: 'pay_1', orderId: 'order_X', signature: 'sig'),
      );
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      await tester.tap(find.byKey(const ValueKey('tip_chip_50')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('tip_pay_button')));
      await tester.pumpAndSettle();
      expect(f.startedWith, 50);
      expect(f.verifyCalls.single, {'order': 'order_X', 'payment': 'pay_1', 'signature': 'sig'});
      expect(find.text('You tipped ₹50'), findsOneWidget);
      expect(find.textContaining('Thank you! ₹50 tip sent to Ramesh'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('tip_message'))).style?.color, AppColors.primaryDeep);
      expect(find.byKey(const ValueKey('tip_pay_button')), findsNothing, reason: 'one tip per order');
      expect(find.byKey(const ValueKey('tip_test_mode_banner')), findsOneWidget, reason: 'a paid test tip stays labelled');
    });

    testWidgets('the app\'s "success" alone is not enough: if the server does not confirm, no tip is shown', (tester) async {
      final f = _Fake(
        state: Map.of(_eligible),
        checkoutResult: const CheckoutSuccess(paymentId: 'pay_1', orderId: 'order_X', signature: 'forged'),
        verifyStatus: 'failed',
      );
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      await tester.tap(find.byKey(const ValueKey('tip_pay_button')));
      await tester.pumpAndSettle();
      expect(find.textContaining('not completed'), findsOneWidget);
      expect(find.textContaining('You tipped'), findsNothing);
    });

    testWidgets('cancel: no money taken, the server is still asked what happened', (tester) async {
      final f = _Fake(state: Map.of(_eligible), checkoutResult: const CheckoutCancelled(), verifyStatus: 'created');
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      await tester.tap(find.byKey(const ValueKey('tip_pay_button')));
      await tester.pumpAndSettle();
      expect(find.text('Payment cancelled. No money was taken.'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('tip_message'))).style?.color, AppColors.textSecondary,
          reason: 'a cancel is not shown in success green');
      expect(f.verifyCalls.single['signature'], isNull);
      expect(find.text('Tip ₹20'), findsOneWidget, reason: 'can try again');
    });

    testWidgets('failure: the reason is shown', (tester) async {
      final f = _Fake(state: Map.of(_eligible), checkoutResult: const CheckoutFailed('Card declined'), verifyStatus: 'failed');
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      await tester.tap(find.byKey(const ValueKey('tip_pay_button')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Payment failed. No money was taken'), findsOneWidget);
      expect(find.textContaining('Card declined'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('tip_message'))).style?.color, AppColors.error);
      expect(find.text('Tip ₹20'), findsOneWidget, reason: 'can retry after a failure');
    });

    testWidgets('pending: the card says it is confirming and offers a re-check', (tester) async {
      final f = _Fake(state: {
        'eligible': true,
        'post_delivery_tip': {'amount': 20, 'status': 'pending', 'transaction_mode': 'test', 'razorpay_order_id': 'order_P'},
      });
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      expect(find.textContaining('Confirming your tip'), findsOneWidget);
      await tester.tap(find.text('Check payment'));
      await tester.pumpAndSettle();
      expect(f.verifyCalls.single['order'], 'order_P');
    });

    testWidgets('custom amounts: up to ₹500 only', (tester) async {
      final f = _Fake(state: Map.of(_eligible));
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      await tester.tap(find.byKey(const ValueKey('tip_chip_custom')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('tip_custom_field')), '501');
      await tester.pump();
      expect(find.text('Enter ₹1 – ₹500'), findsOneWidget);
      expect(tester.widget<ElevatedButton>(find.byKey(const ValueKey('tip_pay_button'))).onPressed, isNull);
      await tester.enterText(find.byKey(const ValueKey('tip_custom_field')), '75');
      await tester.pump();
      expect(find.text('Tip ₹75'), findsOneWidget);
    });

    testWidgets('hidden once the 48-hour window has closed without a tip', (tester) async {
      final f = _Fake(state: {'eligible': false, 'code': 'TIP_WINDOW_CLOSED'});
      await _pump(tester, PostDeliveryTipCard(order: _order(), backend: f.backend));
      expect(find.byKey(const ValueKey('post_delivery_tip_card')), findsNothing);
    });
  });

  group('Rider tips ledger', () {
    testWidgets('keeps real money and test money apart and says payouts are not set up', (tester) async {
      final ledger = RiderEarningsLedger.fromJson({
        'real_money_total': 20,
        'not_real_money_total': 50,
        'paid_out_total': 0,
        'payouts_enabled': false,
        'entries': [
          {'id': 'a', 'order_number': 'QB-1', 'entry_type': 'post_delivery_tip', 'amount': 20, 'transaction_mode': 'test',
           'is_real_money': false, 'payout_status': 'not_paid_out', 'created_at': '2026-12-04T10:00:00Z'},
          {'id': 'b', 'order_number': 'QB-2', 'entry_type': 'checkout_tip', 'amount': 20, 'transaction_mode': 'cash',
           'is_real_money': true, 'payout_status': 'not_paid_out', 'created_at': '2026-12-04T09:00:00Z'},
        ],
      });
      await _pump(tester, RiderTipsLedgerCard(loader: () async => ledger));
      expect(find.text('Tips earned'), findsOneWidget);
      expect(find.text('Test / simulated tips'), findsOneWidget);
      expect(find.text('Not real money'), findsOneWidget);
      expect(find.text('TEST MODE'), findsOneWidget);
      expect(find.text('CASH'), findsOneWidget);
      expect(find.textContaining('Payouts are not set up yet'), findsOneWidget);
    });
  });

  group('Razorpay prefill', () {
    test('phone numbers are sent as +91 and 10 digits, or not at all', () {
      expect(razorpayContact('919876543210'), '+919876543210'); // Supabase format
      expect(razorpayContact('+91 98765 43210'), '+919876543210');
      expect(razorpayContact('9876543210'), '+919876543210');
      expect(razorpayContact('1234567890'), isNull, reason: 'Indian mobiles start with 6-9');
      expect(razorpayContact(''), isNull);
      expect(razorpayContact(null), isNull);
    });

    test('only real-looking emails are prefilled', () {
      expect(razorpayEmail('a@b.co'), 'a@b.co');
      expect(razorpayEmail('not-an-email'), isNull);
      expect(razorpayEmail(null), isNull);
    });

    test('checkout options never prefill an invalid number', () {
      const s = TipPaymentSession(tipId: 't', razorpayOrderId: 'order_1', keyId: 'rzp_test_k', amountPaise: 2000, testMode: true);
      final o = checkoutOptions(s, description: 'Tip', contact: '12345', email: 'x');
      expect(o['prefill'], isEmpty);
      expect(o['description'], contains('TEST MODE'));
    });
  });

  group('Tip models', () {
    test('only live and cash count as real money', () {
      expect(TipModes.isRealMoney('test'), isFalse);
      expect(TipModes.isRealMoney('simulated'), isFalse);
      expect(TipModes.isRealMoney('cash'), isTrue);
      expect(TipModes.isRealMoney('live'), isTrue);
    });

    test('tip state parses paid and checkout tips', () {
      final s = OrderTipState.fromJson({
        'eligible': false,
        'code': 'TIP_ALREADY_PAID',
        'post_delivery_tip': {'amount': 30, 'status': 'paid', 'transaction_mode': 'test'},
        'checkout_tip': {'amount': 20, 'status': 'collected', 'transaction_mode': 'cash'},
      });
      expect(s.paidTip?.amount, 30);
      expect(s.paidTip?.isTest, isTrue);
      expect(s.checkoutTip?.isPaid, isTrue);
    });
  });

  test('rider earnings count tips paid after delivery, and say which are Test Mode', () {
    final o = _order().copyWith(tipAmount: 10);
    final e = EarningsSummary(
      title: 'Today',
      deliveries: [o],
      buckets: const [],
      highlightIndex: 0,
      afterDeliveryTips: [
        EarningsLedgerEntry(
            id: 'l1', entryType: 'post_delivery_tip', amount: 20, transactionMode: 'test', isRealMoney: false,
            payoutStatus: 'not_paid_out', createdAt: DateTime.now()),
      ],
    );
    expect(e.checkoutTips, 10);
    expect(e.tipsAfterDelivery, 20);
    expect(e.tips, 30);
    expect(e.testTips, 20);
    expect(e.total, e.deliveryPay + 30);
  });
}
