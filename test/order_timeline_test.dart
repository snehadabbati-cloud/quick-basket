import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/core/utils/db_time.dart';
import 'package:quick_basket/features/order/screens/order_tracking_screen.dart';
import 'package:quick_basket/features/order/widgets/order_timeline.dart';
import 'package:quick_basket/models/delivery_partner_model.dart';
import 'package:quick_basket/models/order_model.dart';
import 'package:quick_basket/services/supabase_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _t(int h, int m) => DateTime(2026, 12, 14, h, m);

OrderModel _order({bool replacement = false, OrderStatus status = OrderStatus.placed, String id = 'o', String? rider}) => OrderModel(
      id: id,
      orderNumber: replacement ? 'QB-1-R1' : 'QB-$id',
      userId: 'u',
      items: const [],
      itemTotal: 10,
      grandTotal: replacement ? 0 : 10,
      paymentMethod: replacement ? 'replacement' : 'cod',
      status: status,
      riderName: rider,
      replacementFor: replacement ? 'a' : null,
      originalOrderNumber: replacement ? 'QB-1' : null,
      createdAt: _t(11, 14),
    );

final _times = {
  OrderStatus.placed: _t(11, 14),
  OrderStatus.confirmed: _t(11, 16),
  OrderStatus.packing: _t(11, 20),
  OrderStatus.partnerAssigned: _t(11, 31),
  OrderStatus.outForDelivery: _t(11, 45),
  OrderStatus.delivered: _t(12, 5),
};

void main() {
  group('Replacement timeline', () {
    const labels = ['Replacement Confirmed', 'Preparing Replacement', 'Delivery Partner Assigned', 'Out for Delivery', 'Replacement Delivered'];

    test('has its own five labels, each reached by the right status', () {
      const reached = {
        OrderStatus.placed: 1,
        OrderStatus.confirmed: 1,
        OrderStatus.packing: 2,
        OrderStatus.partnerAssigned: 3,
        OrderStatus.outForDelivery: 4,
        OrderStatus.delivered: 5,
      };
      reached.forEach((status, n) {
        final steps = buildOrderTimeline(_order(replacement: true), status, _times);
        expect(steps.map((s) => s.title), labels);
        expect(steps.where((s) => s.reached).length, n, reason: '$status');
        expect(steps.indexWhere((s) => s.current), n - 1, reason: '$status');
        expect(replacementStatusLabel(status), labels[n - 1]);
      });
    });

    test('shows recorded times for reached steps and none for future ones', () {
      final s = buildOrderTimeline(_order(replacement: true, rider: 'Ramesh'), OrderStatus.partnerAssigned, _times);
      expect(s.map((x) => x.subtitle), [
        'Your replacement request has been approved · 11:14 AM',
        'The dark store is preparing your item · 11:20 AM',
        'Ramesh has been assigned · 11:31 AM',
        '',
        'Expected by 11:26 AM',
      ]);
    });

    test('a delivered replacement ends with the real delivery time', () {
      final s = buildOrderTimeline(_order(replacement: true), OrderStatus.delivered, _times);
      expect(s.last.subtitle, 'Delivered successfully · 12:05 PM');
      expect(s.any((x) => x.subtitle.contains('Expected')), isFalse);
    });
  });

  group('Normal order timeline', () {
    test('keeps its labels and shows real times', () {
      final s = buildOrderTimeline(_order(rider: 'Ramesh'), OrderStatus.outForDelivery, _times);
      expect(s.map((x) => x.title), ['Order Placed', 'Order Confirmed', 'Packing at Dark Store', 'Out for Delivery', 'Delivered']);
      expect(s.map((x) => x.subtitle), ['11:14 AM', '11:16 AM', '11:20 AM', '11:45 AM · Ramesh on route', 'Expected by 11:26 AM']);
    });

    test('no time is invented when none was recorded', () {
      final s = buildOrderTimeline(_order(), OrderStatus.outForDelivery, const {});
      expect(s[1].subtitle, '');
      expect(s[2].subtitle, '');
      expect(s[3].subtitle, 'Delivery partner on route');
    });

    test('while a partner is assigned, out for delivery has no time yet', () {
      final s = buildOrderTimeline(_order(rider: 'Ramesh'), OrderStatus.partnerAssigned, _times);
      expect(s[2].subtitle, 'Partner Ramesh assigned · 11:31 AM');
      expect(s[2].current, isTrue);
      expect(s[3].subtitle, '');
    });
  });

  test('history: first time of each status; going back forgets the later steps', () {
    final t = statusTimesFromHistory([
      ('placed', _t(11, 0)),
      ('picking_started', _t(11, 5)),
      ('packed', _t(11, 8)),
      ('partner_assigned', _t(11, 10)),
      ('packed', _t(11, 12)), // rider unassigned
      ('partner_assigned', _t(11, 15)),
      ('partner_assigned', _t(11, 18)), // issue reported: same status again
    ]);
    expect(t[OrderStatus.packing], _t(11, 5));
    expect(t[OrderStatus.partnerAssigned], _t(11, 15));
    expect(t.containsKey(OrderStatus.outForDelivery), isFalse);
  });

  group('Time zone', () {
    test('database times are read as local time, same moment', () {
      final o = OrderModel.fromJson({
        'id': 'x',
        'created_at': '2026-12-14T05:44:00+00:00',
        'assigned_at': '2026-12-14T05:50:00+00:00',
        'delivered_at': '2026-12-14T06:10:00Z',
      });
      for (final t in [o.createdAt, o.assignedAt!, o.deliveredAt!]) {
        expect(t.isUtc, isFalse);
      }
      expect(o.createdAt.isAtSameMomentAs(DateTime.utc(2026, 12, 14, 5, 44)), isTrue);
      // Saved in the browser and read back: unchanged.
      expect(OrderModel.fromJson(o.toJson()).createdAt, o.createdAt);
      final r = DeliveryPartnerModel.fromJson({'id': 'r', 'name': 'R', 'phone': '1', 'created_at': '2026-12-14T05:44:00Z'});
      expect(r.createdAt.isUtc, isFalse);
    });

    test('times are sent to the database with their zone', () {
      final local = _t(11, 14);
      expect(dbTime(local), endsWith('Z'));
      expect(DateTime.parse(dbTime(local)).isAtSameMomentAs(local), isTrue);
    });
  });

  group('Tracking screen', () {
    final svc = SupabaseService();
    setUp(() => SharedPreferences.setMockInitialValues({}));

    Future<void> pump(WidgetTester tester, OrderModel o, {double width = 1400}) async {
      tester.view.physicalSize = Size(width, 1900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      svc.seedOrder(o);
      await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: o, loadTimes: (_) async => _times)));
      await tester.pump();
      await tester.pump();
    }

    for (final width in const [420.0, 1400.0]) {
      testWidgets('a replacement shows its own timeline (${width.toInt()} wide)', (tester) async {
        await pump(tester, _order(id: 'rep$width', replacement: true, status: OrderStatus.packing), width: width);
        expect(find.text('Replacement status'), findsOneWidget);
        expect(find.text('The dark store is preparing your item · 11:20 AM'), findsOneWidget);
        expect(find.text('Order Placed'), findsNothing);
        expect(find.text('Packing at Dark Store'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('a normal order keeps its own timeline with real times', (tester) async {
      await pump(tester, _order(id: 'norm', status: OrderStatus.packing));
      expect(find.text('Order status'), findsOneWidget);
      expect(find.text('11:20 AM'), findsOneWidget);
      expect(find.text('Preparing Replacement'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a cancelled replacement says so', (tester) async {
      await pump(tester, _order(id: 'canc', replacement: true, status: OrderStatus.cancelled));
      expect(find.text('Replacement cancelled'), findsWidgets);
      expect(find.text('Order cancelled'), findsNothing);
      expect(find.text('Preparing Replacement'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
