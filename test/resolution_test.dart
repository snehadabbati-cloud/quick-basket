import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/features/admin/widgets/ticket_resolution_panel.dart';
import 'package:quick_basket/models/inventory_models.dart';
import 'package:quick_basket/models/resolution_models.dart';

Map<String, dynamic> _item(String id, String name, {int qty = 2, int resolved = 0, int each = 4500, int stock = 10}) => {
      'order_item_id': id,
      'product_name': name,
      'variant_unit': '500 ml',
      'unit_price': 50,
      'quantity': qty,
      'resolved_qty': resolved,
      'remaining': qty - resolved,
      'refund_each_paise': each,
      'in_stock': stock,
    };

/// In-memory stand-in for the resolution functions.
class _Fake {
  Map<String, dynamic> json;
  final resolved = <(String, List<ResolutionPick>, String?)>[];
  final paid = <(String, String, String?)>[];
  Object? resolveError;
  _Fake(this.json);

  ResolutionBackend backend() => ResolutionBackend(
        options: (_) async => ResolutionOptions.fromJson(json),
        resolve: ({required ticketId, required kind, required items, note}) async {
          if (resolveError != null) throw resolveError!;
          resolved.add((kind, items, note));
          return kind == 'replacement' ? 'QB-1-R1' : null;
        },
        markPaid: ({required resolutionId, required method, reference}) async => paid.add((resolutionId, method, reference)),
        cancel: ({required resolutionId, required reason}) async {},
      );
}

Map<String, dynamic> _options({
  bool canResolve = true,
  String? reason,
  bool cod = true,
  int cap = 20000,
  int refunded = 0,
  List<Map<String, dynamic>>? items,
  List<Map<String, dynamic>> resolutions = const [],
}) =>
    {
      'can_resolve': canResolve,
      'reason': reason,
      'order': {'order_number': 'QB-1', 'is_real_money': cod, 'refund_cap_paise': cap, 'refunded_paise': refunded},
      'items': items ?? [_item('i1', 'Milk'), _item('i2', 'Tea', qty: 1, each: 12000, stock: 0)],
      'resolutions': resolutions,
    };

Future<void> _pump(WidgetTester tester, _Fake f) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: TicketResolutionPanel(ticketId: 't1', backend: f.backend(), onChanged: () {})),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Staff see Send replacement and Refund for a delivered order', (tester) async {
    await _pump(tester, _Fake(_options()));
    expect(find.text('Send replacement'), findsOneWidget);
    expect(find.text('Refund'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(find.byKey(const Key('resolve-replacement'))).onPressed, isNotNull);
  });

  testWidgets('Before delivery the buttons are disabled and say why', (tester) async {
    await _pump(tester, _Fake(_options(canResolve: false, reason: 'Available after the order is delivered.')));
    expect(find.text('Available after the order is delivered.'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(find.byKey(const Key('resolve-replacement'))).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(find.byKey(const Key('resolve-refund'))).onPressed, isNull);
  });

  testWidgets('A replacement sends the chosen items; quantity cannot pass what is left', (tester) async {
    final f = _Fake(_options(items: [_item('i1', 'Milk', qty: 2, resolved: 1)]));
    await _pump(tester, f);
    await tester.tap(find.byKey(const Key('resolve-replacement')));
    await tester.pumpAndSettle();
    expect(find.text('Send a free replacement'), findsOneWidget);
    expect(find.textContaining('1 already resolved'), findsOneWidget);
    await tester.tap(find.byKey(const Key('more-i1')));
    await tester.pump();
    // Only 1 left: the + button is now disabled.
    expect(tester.widget<IconButton>(find.byKey(const Key('more-i1'))).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'Burst packet');
    await tester.tap(find.byKey(const Key('resolve-confirm')));
    await tester.pumpAndSettle();
    expect(f.resolved.single.$1, 'replacement');
    expect(f.resolved.single.$2.single.orderItemId, 'i1');
    expect(f.resolved.single.$2.single.quantity, 1);
    expect(f.resolved.single.$3, 'Burst packet');
    expect(find.textContaining('Replacement order QB-1-R1 created'), findsOneWidget);
  });

  testWidgets('Nothing chosen: the confirm button stays disabled', (tester) async {
    await _pump(tester, _Fake(_options()));
    await tester.tap(find.byKey(const Key('resolve-refund')));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byKey(const Key('resolve-confirm'))).onPressed, isNull);
  });

  testWidgets('Refund shows the amount and explains that COD refunds are real money paid by staff', (tester) async {
    final f = _Fake(_options());
    await _pump(tester, f);
    await tester.tap(find.byKey(const Key('resolve-refund')));
    await tester.pumpAndSettle();
    expect(find.textContaining('this is real money'), findsOneWidget);
    await tester.tap(find.byKey(const Key('more-i1')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('more-i1')));
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('refund-preview'))).data, '₹90');
    await tester.tap(find.byKey(const Key('resolve-confirm')));
    await tester.pumpAndSettle();
    expect(f.resolved.single.$1, 'refund');
    expect(f.resolved.single.$2.single.quantity, 2);
  });

  testWidgets('A refund above what is left on the order cannot be confirmed', (tester) async {
    await _pump(tester, _Fake(_options(cap: 10000, refunded: 5000)));
    await tester.tap(find.byKey(const Key('resolve-refund')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('more-i2'))); // ₹120 > ₹50 left
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byKey(const Key('resolve-confirm'))).onPressed, isNull);
  });

  testWidgets('Test Mode orders say no real money moves', (tester) async {
    await _pump(tester, _Fake(_options(cod: false)));
    await tester.tap(find.byKey(const Key('resolve-refund')));
    await tester.pumpAndSettle();
    expect(find.textContaining('No real money moves'), findsOneWidget);
  });

  testWidgets('No stock for a replacement: staff are told to offer a refund', (tester) async {
    final f = _Fake(_options())..resolveError = const InventoryException('INSUFFICIENT_STOCK', 'short');
    await _pump(tester, f);
    await tester.tap(find.byKey(const Key('resolve-replacement')));
    await tester.pumpAndSettle();
    expect(find.textContaining('In stock 0'), findsOneWidget);
    await tester.tap(find.byKey(const Key('more-i2')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('resolve-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Not enough stock to send a replacement. Offer a refund instead.'), findsOneWidget);
  });

  testWidgets('A due COD refund is marked paid with the method and reference', (tester) async {
    final f = _Fake(_options(resolutions: [
      {'id': 'r1', 'kind': 'refund', 'status': 'pending', 'amount_paise': 4500, 'is_real_money': true, 'items_text': '1 × Milk (500 ml)', 'created_at': '2026-12-10T10:00:00Z'},
      {'id': 'r2', 'kind': 'replacement', 'status': 'pending', 'replacement_order_number': 'QB-1-R1', 'items_text': '1 × Tea', 'created_at': '2026-12-10T09:00:00Z'},
    ]));
    await _pump(tester, f);
    expect(find.text('Refund due'), findsOneWidget);
    expect(find.text('On its way'), findsOneWidget);
    expect(find.text('Replacement · QB-1-R1'), findsOneWidget);
    await tester.tap(find.byKey(const Key('mark-paid-r1')));
    await tester.pumpAndSettle();
    // A UPI refund cannot be confirmed without its transaction id.
    FilledButton confirm() => tester.widget<FilledButton>(find.byKey(const Key('mark-paid-confirm')));
    expect(confirm().onPressed, isNull);
    await tester.enterText(find.byType(TextField), '436512');
    await tester.pump();
    expect(confirm().onPressed, isNotNull);
    await tester.enterText(find.byType(TextField), '');
    await tester.tap(find.text('Cash'));
    await tester.enterText(find.byType(TextField), 'Handed at door');
    await tester.tap(find.byKey(const Key('mark-paid-confirm')));
    await tester.pumpAndSettle();
    expect(f.paid.single, ('r1', 'cash', 'Handed at door'));
  });

  testWidgets('A Test Mode refund is only recorded, as simulated', (tester) async {
    final f = _Fake(_options(cod: false, resolutions: [
      {'id': 'r9', 'kind': 'refund', 'status': 'pending', 'amount_paise': 4500, 'is_real_money': false, 'created_at': '2026-12-10T10:00:00Z'},
    ]));
    await _pump(tester, f);
    expect(find.text('Due (Test Mode)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('mark-paid-r9')));
    await tester.pumpAndSettle();
    expect(find.textContaining('No real money is sent'), findsOneWidget);
    await tester.tap(find.text('Record').last);
    await tester.pumpAndSettle();
    expect(f.paid.single.$2, 'simulated');
  });

  test('Amounts and labels', () {
    expect(rupeesFromPaise(4500), '₹45');
    expect(rupeesFromPaise(4550), '₹45.50');
    final r = TicketResolution.fromJson(
        {'id': 'x', 'kind': 'refund', 'status': 'completed', 'payout_method': 'upi', 'created_at': '2026-12-10T10:00:00Z'});
    expect(r.statusLabel, 'Paid by UPI');
  });
}
