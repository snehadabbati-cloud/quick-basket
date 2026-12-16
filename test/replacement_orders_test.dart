import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/features/order/screens/order_tracking_screen.dart';
import 'package:quick_basket/features/order/widgets/order_card.dart';
import 'package:quick_basket/features/order/widgets/rate_order_sheet.dart';
import 'package:quick_basket/features/order/widgets/tip_rider_card.dart';
import 'package:quick_basket/models/order_model.dart';
import 'package:quick_basket/models/resolution_models.dart';
import 'package:quick_basket/services/supabase_service.dart';
import 'package:quick_basket/shared_widgets/replacement_tag.dart';
import 'package:shared_preferences/shared_preferences.dart';

OrderModel _order(String id, String number,
        {String? replaces, String? original, OrderStatus status = OrderStatus.delivered, String otp = '4907', int minute = 0}) =>
    OrderModel(
      id: id,
      orderNumber: number,
      userId: 'u1',
      items: const [],
      itemTotal: 145,
      grandTotal: replaces == null ? 145 : 0,
      paymentMethod: replaces == null ? 'cod' : 'replacement',
      status: status,
      deliveryOtp: otp,
      replacementFor: replaces,
      originalOrderNumber: original,
      createdAt: DateTime(2026, 12, 14, 5, minute),
    );

OrderRefund _refund(String state, {String? method, String? ref}) => OrderRefund(
    id: 'f-$state', orderId: 'a', amountPaise: 4500, state: state, payoutMethod: method, payoutReference: ref);

Future<void> _pump(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: child))));
  await tester.pump();
}

void main() {
  final svc = SupabaseService();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    svc.orderRefundsNotifier.value = const {};
  });

  group('Grouping uses the database relationship', () {
    test('a replacement goes under its original; the original is still listed', () {
      final g = GroupedOrders.from([
        _order('r', 'QB-833409-R1', replaces: 'a', original: 'QB-833409', minute: 4),
        _order('a', 'QB-833409'),
      ]);
      expect(g.orders.map((o) => o.id), ['a']);
      expect(g.replacementsOf('a').map((o) => o.id), ['r']);
    });

    test('the number does not matter: -R1 without the link is ordinary, any number with the link is not', () {
      final g = GroupedOrders.from([
        _order('x', 'QB-833409-R1'),
        _order('y', 'QB-555', replaces: 'a', original: 'QB-833409'),
        _order('a', 'QB-833409'),
      ]);
      expect(g.orders.map((o) => o.id), ['x', 'a']);
      expect(g.replacementsOf('a').single.id, 'y');
      expect(_order('x', 'QB-833409-R1').isReplacement, isFalse);
    });

    test('a replacement of a replacement goes under the first order', () {
      final g = GroupedOrders.from([
        _order('r2', 'QB-1-R1-R1', replaces: 'r1', original: 'QB-1', minute: 9),
        _order('r1', 'QB-1-R1', replaces: 'a', original: 'QB-1', minute: 5),
        _order('a', 'QB-1'),
      ]);
      expect(g.orders.single.id, 'a');
      expect(g.replacementsOf('a').map((o) => o.id), ['r1', 'r2']);
    });

    test('a replacement whose original is not loaded is never lost', () {
      final g = GroupedOrders.from([_order('r', 'QB-1-R1', replaces: 'gone', original: 'QB-1')]);
      expect(g.orders.single.id, 'r');
    });

    test('a delivered order is active again while its replacement is on the way', () {
      final a = _order('a', 'QB-1');
      GroupedOrders g(OrderStatus s) => GroupedOrders.from([_order('r', 'QB-1-R1', replaces: 'a', status: s), a]);
      expect(g(OrderStatus.outForDelivery).isActive(a), isTrue);
      expect(g(OrderStatus.delivered).isActive(a), isFalse);
    });

    test('the link survives saving in the browser and copying', () {
      final r = _order('r', 'QB-1-R1', replaces: 'a', original: 'QB-1');
      final back = OrderModel.fromJson(r.copyWith(status: OrderStatus.packing).toJson());
      expect((back.replacementFor, back.originalOrderNumber), ('a', 'QB-1'));
    });
  });

  group('My Orders card', () {
    testWidgets('shows the replacement inside the original, and tracks it', (tester) async {
      OrderModel? tracked;
      await _pump(
        tester,
        OrderCard(
          order: _order('a', 'QB-833409'),
          onReorder: () {},
          replacements: [_order('r', 'QB-833409-R1', replaces: 'a', original: 'QB-833409', status: OrderStatus.outForDelivery)],
          onTrackReplacement: (r) => tracked = r,
        ),
      );
      expect(find.text('Order #QB-833409'), findsOneWidget);
      expect(find.text('Replacement on the way'), findsOneWidget);
      expect(find.textContaining('-R1'), findsNothing);
      await tester.tap(find.byKey(const Key('track-replacement-r')));
      expect(tracked?.id, 'r');
    });

    testWidgets('an approved refund is not shown as refunded until the payment is confirmed', (tester) async {
      svc.orderRefundsNotifier.value = {'a': [_refund('due')]};
      await _pump(tester, OrderCard(order: _order('a', 'QB-833409'), onReorder: () {}));
      expect(find.text('Refund of ₹45 approved · not sent yet'), findsOneWidget);
      await tester.tap(find.text('View details'));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Refunded'), findsNothing);
      expect(find.text('We will confirm here once the payment is made.'), findsOneWidget);

      svc.orderRefundsNotifier.value = {'a': [_refund('refunded', method: 'upi', ref: '4365771')]};
      await tester.pump();
      expect(find.text('Refunded'), findsOneWidget);
      expect(find.text('−₹45'), findsOneWidget);
      expect(find.text('Refund of ₹45 sent by UPI'), findsWidgets);
      expect(find.text('Reference 4365771'), findsOneWidget);
    });

    testWidgets('a Test Mode refund never counts as refunded', (tester) async {
      svc.orderRefundsNotifier.value = {'a': [_refund('test_recorded', method: 'simulated')]};
      await _pump(tester, OrderCard(order: _order('a', 'QB-833409'), onReorder: () {}));
      expect(find.textContaining('no real money moved'), findsOneWidget);
      await tester.tap(find.text('View details'));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Refunded'), findsNothing);
    });
  });

  group('Tracking a replacement', () {
    for (final size in const [Size(420, 1600), Size(1400, 1600)]) {
      testWidgets('names the original order and shows its own OTP (${size.width.toInt()} wide)', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final r = _order('r', 'QB-833409-R1',
            replaces: 'a', original: 'QB-833409', status: OrderStatus.partnerAssigned, otp: '6183');
        svc.seedOrder(r);
        await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: r)));
        await tester.pump();
        expect(find.textContaining('Replacement for order #QB-833409'), findsOneWidget);
        expect(find.textContaining('-R1'), findsNothing);
        for (final d in ['6', '1', '8', '3']) {
          expect(find.text(d), findsWidgets);
        }
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('a delivered replacement has no rating or tip card', (tester) async {
      tester.view.physicalSize = const Size(1400, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final r = _order('r3', 'QB-9-R1', replaces: 'a9', original: 'QB-9');
      svc.seedOrder(r);
      await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: r)));
      await tester.pump();
      expect(find.byType(OrderRatingCard), findsNothing);
      expect(find.byType(PostDeliveryTipCard), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('Admin and rider label: "Replacement for QB-…" on replacements only', (tester) async {
    await _pump(tester, Column(children: [
      ReplacementTag(_order('r', 'QB-833409-R1', replaces: 'a', original: 'QB-833409')),
      ReplacementTag(_order('x', 'QB-7-R1')),
    ]));
    expect(find.text('Replacement for QB-833409'), findsOneWidget);
    expect(find.textContaining('Replacement for'), findsOneWidget);
  });

  test('A cancelled online order reads REFUND DUE until the refund is processed', () {
    final o = OrderModel(id: 'c', orderNumber: 'QB-2', userId: 'u', items: const [], itemTotal: 1, grandTotal: 1,
        paymentMethod: 'upi', paymentStatus: 'refunded', refundStatus: 'initiated', status: OrderStatus.cancelled);
    expect(o.paymentStatusLabel, 'REFUND DUE');
    expect(o.copyWith(refundStatus: 'processed').paymentStatusLabel, 'REFUNDED');
  });
}
