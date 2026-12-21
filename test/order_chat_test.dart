import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/features/order_chat/order_chat_widgets.dart';
import 'package:quick_basket/features/order_chat/private_contact_sheet.dart';
import 'package:quick_basket/models/inventory_models.dart';
import 'package:quick_basket/models/order_chat_models.dart';

/// In-memory stand-in for send_order_chat / order_chat / mark_order_chat_read.
class _Fake {
  String role;
  bool open;
  String? closedReason;
  int unread;
  final messages = <Map<String, dynamic>>[];
  final sent = <String>[];
  int reads = 0;
  final changes = ValueNotifier<int>(0);
  InventoryException? sendError;

  _Fake({this.role = 'customer', this.open = true, this.closedReason, this.unread = 0});

  Map<String, dynamic> _json() => {
        'order_id': 'o1',
        'order_number': 'QB-1001',
        'role': role,
        'can_send': open && role != 'staff',
        'closed_reason': open ? null : closedReason,
        'rider_name': role == 'rider' ? null : 'Ravi',
        'customer_name': role == 'customer' ? null : 'Asha',
        'unread': unread,
        'messages': messages,
      };

  OrderChatBackend backend() => OrderChatBackend(
        load: (_) async => OrderChat.fromJson(_json()),
        send: (_, body) async {
          if (sendError != null) throw sendError!;
          sent.add(body);
          final m = {
            'id': 'm${messages.length}',
            'sender_role': role,
            'body': body,
            'mine': true,
            'redacted': false,
            'created_at': '2026-12-08T10:00:00Z',
          };
          messages.add(m);
          return OrderChatMessage.fromJson(m);
        },
        markRead: (_) async {
          reads++;
          unread = 0;
        },
        unread: () async => [
          if (unread > 0)
            OrderChatUnread(orderId: 'o1', unread: unread, lastAt: DateTime(2026, 12, 8), lastMessage: 'hi'),
        ],
        changes: changes,
        pollEvery: const Duration(hours: 1),
      );

  void incoming(String role, String body, {bool redacted = false, bool mine = false}) => messages.add({
        'id': 'm${messages.length}',
        'sender_role': role,
        'body': body,
        'mine': mine,
        'redacted': redacted,
        'created_at': '2026-12-08T09:59:00Z',
      });
}

Future<void> _pump(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(MaterialApp(home: child));
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('Customer sees the rider\'s first name, privacy note and quick replies', (tester) async {
    final f = _Fake();
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    expect(find.text('Ravi'), findsOneWidget);
    expect(find.textContaining('Delivery partner · QB-1001'), findsOneWidget);
    expect(find.textContaining('Phone numbers stay private'), findsOneWidget);
    expect(find.text('Please ring the bell'), findsOneWidget);
    expect(find.textContaining('No messages yet'), findsOneWidget);
  });

  testWidgets('Typing and sending adds the message', (tester) async {
    final f = _Fake();
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    await tester.enterText(find.byKey(const ValueKey('order-chat-input')), '  Gate 2 please  ');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    await tester.pump();
    expect(f.sent, ['Gate 2 please']);
    expect(find.text('Gate 2 please'), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('order-chat-input'))).controller!.text, isEmpty);
  });

  testWidgets('A quick reply sends in one tap', (tester) async {
    final f = _Fake(role: 'rider');
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    expect(find.text('Asha'), findsOneWidget); // customer's first name for the rider
    await tester.tap(find.text('I have picked up your order'));
    await tester.pump();
    await tester.pump();
    expect(f.sent, ['I have picked up your order']);
  });

  testWidgets('Opening the chat marks unread messages read', (tester) async {
    final f = _Fake(unread: 2)..incoming('rider', 'On my way');
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    expect(find.text('On my way'), findsOneWidget);
    expect(f.reads, 1);
  });

  testWidgets('New messages appear when Realtime fires', (tester) async {
    final f = _Fake();
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    f.incoming('rider', 'I am at the gate');
    f.changes.value++;
    await tester.pump();
    await tester.pump();
    expect(find.text('I am at the gate'), findsOneWidget);
  });

  testWidgets('Hidden contact details are flagged on the message', (tester) async {
    final f = _Fake()..incoming('rider', 'Call me on [contact hidden]', redacted: true);
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    expect(find.textContaining('Some details hidden'), findsOneWidget);
  });

  testWidgets('After delivery the chat is read-only with the reason', (tester) async {
    final f = _Fake(open: false, closedReason: 'Order delivered. The chat is closed.')..incoming('rider', 'Delivered!');
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    expect(find.text('Order delivered. The chat is closed.'), findsOneWidget);
    expect(find.byKey(const ValueKey('order-chat-input')), findsNothing);
    expect(find.text('Please ring the bell'), findsNothing);
  });

  testWidgets('A server refusal is shown and the chat reloads', (tester) async {
    final f = _Fake();
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: f.backend()));
    f.sendError = const InventoryException('CHAT_CLOSED', 'This order was delivered. The chat is now closed.');
    f.open = false;
    f.closedReason = 'Order delivered. The chat is closed.';
    await tester.enterText(find.byKey(const ValueKey('order-chat-input')), 'hello?');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('Order delivered. The chat is closed.'), findsOneWidget);
    expect(find.byKey(const ValueKey('order-chat-input')), findsNothing);
  });

  testWidgets('Load errors are explained with a retry', (tester) async {
    final f = _Fake();
    final b = f.backend();
    final failing = OrderChatBackend(
      load: (_) async => throw const InventoryException('NOT_READY', 'Chat is not set up on the server yet.'),
      send: b.send,
      markRead: b.markRead,
      unread: b.unread,
      changes: f.changes,
      pollEvery: const Duration(hours: 1),
    );
    await _pump(tester, OrderChatScreen(orderId: 'o1', backend: failing));
    expect(find.text('Chat is not set up on the server yet.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('Chat button shows the unread count and opens the chat', (tester) async {
    final f = _Fake(unread: 3)..incoming('rider', 'Picked up');
    await _pump(
      tester,
      Scaffold(
        body: OrderChatButton(
          orderId: 'o1',
          backend: f.backend(),
          builder: (context, onTap, unread) => IconButton(
            tooltip: 'Chat',
            onPressed: onTap,
            icon: OrderChatBadge(count: unread, child: const Icon(Icons.chat)),
          ),
        ),
      ),
    );
    expect(find.text('3'), findsOneWidget);
    await tester.tap(find.byTooltip('Chat'));
    await tester.pumpAndSettle();
    expect(find.text('Picked up'), findsOneWidget);
    expect(f.reads, 1);
  });

  testWidgets('Staff transcript labels who wrote each message and has no input', (tester) async {
    final f = _Fake(role: 'staff', open: true)
      ..incoming('customer', 'Ring twice')
      ..incoming('rider', 'OK');
    await _pump(tester, Scaffold(body: OrderChatTranscript(orderId: 'o1', backend: f.backend())));
    await tester.pumpAndSettle();
    expect(find.text('Customer · Asha'), findsOneWidget);
    expect(find.text('Delivery partner'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });

  Future<String?> openSheet(WidgetTester tester, {required String label, required bool canChat, bool notResponding = false, String store = '+91 40 1234 5678', String? tap}) async {
    String? result;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => result = await showPrivateContactSheet(context,
              otherLabel: label, canChat: canChat, offerNotResponding: notResponding, storePhone: store),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    if (tap != null) {
      await tester.tap(find.byKey(ValueKey(tap)));
      await tester.pumpAndSettle();
    }
    return result;
  }

  testWidgets('Phase 5: the customer contact sheet offers chat or the store, never a number', (tester) async {
    await openSheet(tester, label: 'delivery partner', canChat: true);
    expect(find.text('Chat with delivery partner'), findsOneWidget);
    expect(find.text('Call QuickBasket support'), findsOneWidget);
    expect(find.textContaining('phone numbers are never shared'), findsOneWidget);
    expect(find.text('Customer not responding'), findsNothing);
    expect(find.textContaining('1234'), findsNothing); // not even the store number is printed
  });

  testWidgets('Phase 5: choosing chat returns "chat"', (tester) async {
    expect(await openSheet(tester, label: 'delivery partner', canChat: true, tap: 'contact-chat'), 'chat');
  });

  testWidgets('Phase 5: the rider can alert the store that the customer is not responding', (tester) async {
    expect(await openSheet(tester, label: 'customer', canChat: true, notResponding: true, tap: 'contact-not-responding'),
        'not_responding');
  });

  testWidgets('Phase 5: chat is disabled for orders kept only on this device', (tester) async {
    expect(await openSheet(tester, label: 'customer', canChat: false, tap: 'contact-chat'), isNull);
    expect(find.text('Chat is available for orders placed online'), findsOneWidget);
  });

  testWidgets('Phase 5: without a store number the call option says so and is disabled', (tester) async {
    expect(await openSheet(tester, label: 'customer', canChat: true, store: '', tap: 'contact-store'), isNull);
    expect(find.text('Store support number is not set up yet'), findsOneWidget);
  });

  testWidgets('Store support shows the number with Copy and Call (works on a computer)', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(onPressed: () => showStoreSupportCall(context, '+918888888888'), child: const Text('open')),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('+91 88888 88888'), findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Call'), findsOneWidget);
  });

  test('Store numbers are formatted for reading', () {
    expect(formatStorePhone('+918888888888'), '+91 88888 88888');
    expect(formatStorePhone('8888888888'), '88888 88888');
  });
}
