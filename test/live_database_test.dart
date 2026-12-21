import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:quick_basket/models/order_model.dart';
import 'package:quick_basket/services/supabase_service.dart';

/// The app connected to a database (a local stand-in server, never the real
/// project): sample orders are gone, and an assignment the database did not
/// save is reported instead of being shown as done.
const riderId = '11111111-1111-4111-8111-111111111111';
const oldRiderId = '22222222-2222-4222-8222-222222222222';
const orderId = '33333333-3333-4333-8333-333333333333';

class _ToLocalServer extends HttpOverrides {
  final int port;
  _ToLocalServer(this.port);

  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)
    ..connectionFactory = (uri, proxyHost, proxyPort) => Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

void main() {
  final svc = SupabaseService();
  final calls = <String>[];
  final bodies = <String, Map<String, dynamic>>{};
  late HttpServer server;

  /// What the database answers when an order is updated.
  late (int, Object) orderUpdate;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decodeStream(req);
      final call = '${req.method} ${req.uri.pathSegments.isEmpty ? '' : req.uri.pathSegments.last}';
      calls.add(call);
      if (body.startsWith('{')) bodies[call] = jsonDecode(body) as Map<String, dynamic>;
      final (int, Object) answer = switch (call) {
        'GET delivery_partners' => (200, [
            for (final (id, name) in [(riderId, 'New Rider'), (oldRiderId, 'Old Rider')])
              {'id': id, 'name': name, 'phone': '+910000000000', 'vehicle_number': 'TS 01', 'status': 'online'},
          ]),
        'PATCH orders' => orderUpdate,
        _ => (200, <Object>[]),
      };
      req.response
        ..statusCode = answer.$1
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(answer.$2));
      await req.response.close();
    });
    HttpOverrides.global = _ToLocalServer(server.port);

    // A browser where an older version saved the sample order, now "assigned".
    SharedPreferences.setMockInitialValues({
      'qb_custom_orders_json': jsonEncode([
        {'id': 'sample-order-active', 'order_number': '#QB-93108', 'order_status': 'partner_assigned', 'rider_id': riderId},
        {'id': 'sample-order-delivered', 'order_number': '#QB-92014', 'order_status': 'delivered'},
        {'id': orderId, 'order_number': 'QB-833409', 'order_status': 'packing'},
      ]),
    });
    await svc.initialize();
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    await server.close(force: true);
  });

  setUp(() {
    calls.clear();
    bodies.clear();
    svc.seedOrder(OrderModel(
      id: orderId,
      orderNumber: 'QB-833409',
      userId: 'customer',
      items: [],
      itemTotal: 28,
      grandTotal: 33,
      status: OrderStatus.partnerAssigned,
      riderId: oldRiderId,
      riderName: 'Old Rider',
      deliveryStage: 'accepted',
    ));
  });

  void expectUnchanged() {
    final o = svc.getOrderById(orderId)!;
    expect(o.riderId, oldRiderId);
    expect(o.deliveryStage, 'accepted');
    expect(calls, isNot(contains('PATCH delivery_partners')), reason: 'new rider must not become busy');
    expect(calls, isNot(contains('POST set_rider_status')), reason: 'old rider must not be released');
  }

  test('sample orders are not shown, and saved copies are removed; real ones stay', () async {
    final numbers = (await svc.getAllStoreOrders()).map((o) => o.orderNumber);
    expect(numbers, contains('QB-833409'));
    expect(numbers.where((n) => n.contains('93108') || n.contains('92014')), isEmpty);
    expect(svc.getOrderById('#QB-93108'), isNull);
    final saved = (await SharedPreferences.getInstance()).getString('qb_custom_orders_json')!;
    expect(saved, isNot(contains('sample-order')));
    expect(saved, contains('QB-833409'));
  });

  test('sample orders do not come back from a tab still running the old version', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('qb_custom_orders_json',
        jsonEncode([{'id': 'sample-order-active', 'order_number': '#QB-93108', 'order_status': 'out_for_delivery'}]));
    await svc.getAllStoreOrders();
    expect(svc.getOrderById('#QB-93108'), isNull);
  });

  test('a saved reassignment moves the order to the new rider', () async {
    orderUpdate = (200, [{'id': orderId}]);
    expect(await svc.assignRiderToOrder(orderId: orderId, riderId: riderId), isTrue);
    expect(svc.lastAssignError, isNull);
    final o = svc.getOrderById(orderId)!;
    expect(o.riderId, riderId);
    expect(o.deliveryStage, 'assigned');
    expect(bodies['PATCH orders'], containsPair('rider_id', riderId));
    expect(bodies['PATCH orders'], containsPair('rider_phone', null));
    expect(bodies['PATCH delivery_partners'], containsPair('active_order_id', orderId));
    expect(calls, contains('POST set_rider_status'), reason: 'old rider is released');
  });

  test('an order the database does not have is reported and left as it was', () async {
    orderUpdate = (200, <Object>[]);
    expect(await svc.assignRiderToOrder(orderId: orderId, riderId: riderId), isFalse);
    expect(svc.lastAssignError, contains('not in the database'));
    expectUnchanged();
  });

  test('a refusal by the database is reported and the order left as it was', () async {
    orderUpdate = (400, {'message': 'some rule', 'code': 'P0001'});
    expect(await svc.assignRiderToOrder(orderId: orderId, riderId: riderId), isFalse);
    expect(svc.lastAssignError, startsWith('Could not assign the rider'));
    expectUnchanged();
  });
}
