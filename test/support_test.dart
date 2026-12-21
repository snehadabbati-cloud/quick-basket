import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/core/utils/image_upload_helper.dart';
import 'package:quick_basket/features/admin/pages/admin_support_page.dart';
import 'package:quick_basket/features/support/support_widgets.dart';
import 'package:quick_basket/models/support_models.dart';

Map<String, dynamic> _ticket({
  String id = 't1',
  String status = 'open',
  String priority = 'high',
  String category = 'missing_item',
  int unread = 0,
  bool internal = false,
  String role = 'customer',
  String last = '2026-12-04T10:00:00Z',
}) =>
    {
      'id': id,
      'ticket_number': 'T-${id.hashCode % 9000 + 1000}',
      'category': category,
      'subject': 'Missing item · QB-1',
      'status': status,
      'priority': priority,
      'order_number': 'QB-1',
      'raised_by_role': role,
      'raiser_name': 'Asha',
      'is_internal': internal,
      'created_at': '2026-12-04T09:00:00Z',
      'last_at': last,
      'last_message': 'hello',
      'unread': unread,
    };

/// In-memory stand-in for the database functions.
class _Fake {
  final threads = <String, Map<String, dynamic>>{};
  final created = <Map<String, dynamic>>[];
  final sent = <Map<String, dynamic>>[];
  final read = <String>[];
  final updates = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> queue = [];
  final changes = ValueNotifier<int>(0);
  bool photoAvailable = true;
  final photoSources = <bool>[];

  SupportBackend get backend => SupportBackend(
        myTickets: () async => queue.map(SupportTicket.fromJson).toList(),
        thread: (id) async => SupportThread.fromJson(threads[id]!),
        create: ({required category, required message, orderId, attachmentPath}) async {
          created.add({'category': category, 'message': message, 'order': orderId, 'photo': attachmentPath});
          threads['new'] = {
            'ticket': _ticket(id: 'new', category: category),
            'messages': [
              {'id': 'm1', 'sender_role': 'customer', 'sender_name': 'Asha', 'body': message, 'mine': true, 'created_at': '2026-12-04T09:00:00Z'},
            ],
          };
          return const SupportTicketCreated('new', 'T-2001', false);
        },
        send: ({required ticketId, body, attachmentPath, internalNote = false, asStaff = false}) async {
          sent.add({'ticket': ticketId, 'body': body, 'photo': attachmentPath, 'internal': internalNote, 'staff': asStaff});
          (threads[ticketId]!['messages'] as List).add({
            'id': 'm${sent.length + 10}',
            'sender_role': asStaff ? 'staff' : 'customer',
            'body': body,
            'is_internal_note': internalNote,
            'mine': true,
            'created_at': '2026-12-04T11:00:00Z',
          });
          return SupportMessage.fromJson({'id': 'x', 'sender_role': 'customer', 'body': body, 'created_at': '2026-12-04T11:00:00Z'});
        },
        markRead: (id) async => read.add(id),
        uploadPhoto: (bytes, name) async => 'user-1/$name',
        photoUrl: (_) async => null,
        pickPhoto: ({fromCamera = false}) async =>
            (photoSources..add(fromCamera)).isNotEmpty && photoAvailable ? ImageFileResult(bytes: Uint8List.fromList(_png), fileName: 'eggs.png') : null,
        changes: changes,
        pollEvery: const Duration(hours: 1),
      );

  AdminSupportBackend get admin => AdminSupportBackend(
        queue: () async => queue.map(SupportTicket.fromJson).toList(),
        update: (id, {status, priority, assignToMe}) async =>
            updates.add({'id': id, 'status': status, 'priority': priority, 'assign': assignToMe}),
        chat: backend,
      );
}

// 1x1 transparent PNG, so Image.memory can decode the "photo".
const _png = [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01,
  0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
];

Future<void> _pump(WidgetTester tester, Widget w, {Size size = const Size(500, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: w));
  await tester.pumpAndSettle();
}

void main() {
  group('Raising a ticket', () {
    testWidgets('a damaged item needs a photo before anything is sent', (tester) async {
      final f = _Fake();
      await _pump(tester, RaiseTicketScreen(categories: SupportCategory.customer, orderId: 'o1', orderNumber: 'QB-1', backend: f.backend));
      await tester.tap(find.byKey(const Key('support-cat-damaged_item')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('support-message')), 'Eggs were broken');
      await tester.tap(find.byKey(const Key('support-submit')));
      await tester.pumpAndSettle();
      expect(find.text('Add a photo of the damaged item.'), findsOneWidget);
      expect(f.created, isEmpty);

      await tester.ensureVisible(find.text('Add a photo (required)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add a photo (required)'));
      await tester.pumpAndSettle();
      // On a phone: camera or gallery.
      expect(find.text('Take photo'), findsOneWidget);
      await tester.tap(find.text('Choose from gallery'));
      await tester.pumpAndSettle();
      expect(f.photoSources, [false]);
      await tester.tap(find.byKey(const Key('support-submit')));
      await tester.pumpAndSettle();
      expect(f.created.single, {'category': 'damaged_item', 'message': 'Eggs were broken', 'order': 'o1', 'photo': 'user-1/eggs.png'});
      // Lands in the live chat for the new ticket.
      expect(find.byType(SupportConversation), findsOneWidget);
      expect(find.text('Eggs were broken'), findsOneWidget);
      expect(f.read, contains('new'));
    });

    testWidgets('on a phone "Take photo" opens the camera and attaches the picture', (tester) async {
      final f = _Fake()..threads['t1'] = {
        'ticket': _ticket(),
        'messages': <Map<String, dynamic>>[
          {'id': 'a', 'sender_role': 'customer', 'body': 'Eggs broken', 'created_at': '2026-12-04T09:00:00Z'},
        ],
      };
      await _pump(tester, SupportChatScreen(ticketId: 't1', backend: f.backend));
      await tester.tap(find.byTooltip('Add a photo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Take photo'));
      await tester.pumpAndSettle();
      expect(f.photoSources, [true]);
      await tester.tap(find.byKey(const Key('support-send')));
      await tester.pumpAndSettle();
      expect(f.sent.single['photo'], 'user-1/eggs.png');
    });

    testWidgets('without an order only general questions are offered', (tester) async {
      final f = _Fake();
      await _pump(tester, RaiseTicketScreen(categories: SupportCategory.customer, backend: f.backend));
      expect(find.byKey(const Key('support-cat-payment_refund')), findsOneWidget);
      expect(find.byKey(const Key('support-cat-other')), findsOneWidget);
      expect(find.byKey(const Key('support-cat-missing_item')), findsNothing);
      expect(find.byKey(const Key('support-cat-rider_behaviour')), findsNothing);
    });

    testWidgets('an empty message is not sent', (tester) async {
      final f = _Fake();
      await _pump(tester, RaiseTicketScreen(categories: SupportCategory.customer, orderId: 'o1', backend: f.backend));
      await tester.tap(find.byKey(const Key('support-cat-late_delivery')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('support-submit')));
      await tester.pumpAndSettle();
      expect(find.text('Tell us what happened.'), findsOneWidget);
      expect(f.created, isEmpty);
    });
  });

  group('Chat', () {
    Map<String, dynamic> thread({String status = 'in_progress', bool internal = false, bool withNote = false}) => {
          'ticket': _ticket(status: status, internal: internal),
          'messages': <Map<String, dynamic>>[
            {'id': 'a', 'sender_role': 'customer', 'sender_name': 'Asha', 'body': 'Bread missing', 'mine': true, 'created_at': '2026-12-04T09:00:00Z'},
            {'id': 'b', 'sender_role': 'staff', 'sender_name': 'QuickBasket Support', 'body': 'Refund started', 'created_at': '2026-12-04T09:05:00Z'},
            if (withNote)
              {'id': 'c', 'sender_role': 'staff', 'sender_name': 'QuickBasket Support', 'body': 'check shelf B', 'is_internal_note': true, 'created_at': '2026-12-04T09:06:00Z'},
          ],
        };

    testWidgets('the customer reads replies, sends a message and the chat is marked read', (tester) async {
      final f = _Fake()..threads['t1'] = thread();
      await _pump(tester, SupportChatScreen(ticketId: 't1', backend: f.backend));
      expect(find.text('Refund started'), findsOneWidget);
      expect(find.text('QuickBasket Support'), findsOneWidget);
      expect(find.text('Asha'), findsNothing);
      expect(f.read, ['t1']);
      await tester.enterText(find.byKey(const Key('support-composer')), 'Thanks!');
      await tester.tap(find.byKey(const Key('support-send')));
      await tester.pumpAndSettle();
      expect(f.sent.single, {'ticket': 't1', 'body': 'Thanks!', 'photo': null, 'internal': false, 'staff': false});
      // The customer sees their own messages as "You" and replies as "QuickBasket Support".
      expect(find.text('You'), findsNWidgets(2));
      expect(find.text('Thanks!'), findsOneWidget);
      // Customers have no internal-note option.
      expect(find.text('Internal note'), findsNothing);
    });

    testWidgets('a live update (Realtime) shows the new reply without reopening', (tester) async {
      final f = _Fake()..threads['t1'] = thread();
      await _pump(tester, SupportChatScreen(ticketId: 't1', backend: f.backend));
      (f.threads['t1']!['messages'] as List)
          .add({'id': 'z', 'sender_role': 'staff', 'body': 'Rider is coming back', 'created_at': '2026-12-04T12:00:00Z'});
      f.changes.value++;
      await tester.pumpAndSettle();
      expect(find.text('Rider is coming back'), findsOneWidget);
    });

    testWidgets('a closed ticket has no composer', (tester) async {
      final f = _Fake()..threads['t1'] = thread(status: 'closed');
      await _pump(tester, SupportChatScreen(ticketId: 't1', backend: f.backend));
      expect(find.byKey(const Key('support-composer')), findsNothing);
      expect(find.textContaining('This ticket is closed'), findsOneWidget);
    });

    testWidgets('staff can switch to an internal note', (tester) async {
      final f = _Fake()..threads['t1'] = thread(withNote: true);
      await _pump(tester, Scaffold(body: SupportConversation(ticketId: 't1', backend: f.backend, staffMode: true)));
      expect(find.text('Internal note (only staff see this)'), findsOneWidget);
      expect(find.text('Customer · Asha'), findsOneWidget);
      expect(find.text('QuickBasket Support (you)'), findsOneWidget);
      await tester.tap(find.text('Internal note'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('support-composer')), 'Called the store');
      await tester.tap(find.byKey(const Key('support-send')));
      await tester.pumpAndSettle();
      expect(f.sent.single['internal'], isTrue);
      expect(f.sent.single['staff'], isTrue, reason: 'the admin panel always replies as Support');
    });

    testWidgets('on internal tickets staff only write notes', (tester) async {
      final f = _Fake()..threads['t1'] = thread(internal: true);
      await _pump(tester, Scaffold(body: SupportConversation(ticketId: 't1', backend: f.backend, staffMode: true)));
      expect(find.text('Reply to customer'), findsNothing);
      expect(find.textContaining('Internal ticket'), findsOneWidget);
    });
  });

  group('Lists', () {
    testWidgets('my tickets show unread replies', (tester) async {
      final f = _Fake()..queue = [_ticket(unread: 2), _ticket(id: 't2', status: 'resolved')];
      await _pump(tester, MyTicketsScreen(newTicketCategories: SupportCategory.customer, backend: f.backend));
      expect(find.byKey(const Key('support-unread')), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.text('Resolved'), findsOneWidget);
    });

    testWidgets('admin: status tabs with counts, sorting, filters and staff controls', (tester) async {
      final f = _Fake()
        ..queue = [
          _ticket(id: 'normal', priority: 'normal', last: '2026-12-04T12:00:00Z'),
          _ticket(id: 'urgent', priority: 'urgent', category: 'vehicle_breakdown', role: 'rider', status: 'in_progress'),
          _ticket(id: 'unread', priority: 'low', unread: 3, last: '2026-12-04T08:00:00Z'),
          _ticket(id: 'done', status: 'resolved'),
        ];
      for (final id in ['normal', 'urgent', 'unread', 'done']) {
        f.threads[id] = {
          'ticket': {..._ticket(id: id), 'raiser_phone': '+91 90000 11111', 'order_created_at': '2026-12-04T09:00:00Z'},
          'messages': <Map<String, dynamic>>[
            {'id': 'a$id', 'sender_role': 'customer', 'sender_name': 'Asha', 'body': 'Where is my order?', 'created_at': '2026-12-04T09:00:00Z'},
          ],
        };
      }
      int? badge;
      await _pump(tester, Scaffold(body: AdminSupportPage(backend: f.admin, onUnreadChanged: (n) => badge = n, staffName: 'Store Manager')),
          size: const Size(1400, 900));
      expect(badge, 3);
      expect(find.text('All Tickets (4)'), findsOneWidget);
      expect(find.text('Open (2)'), findsOneWidget);
      expect(find.text('In Progress (1)'), findsOneWidget);
      expect(find.text('Resolved (1)'), findsOneWidget);
      List<String> rows() => tester.widgetList<AdminTicketRow>(find.byType(AdminTicketRow)).map((t) => t.ticket.id).toList();
      expect(rows().first, 'normal'); // latest first
      await tester.tap(find.text('Latest First'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unread First').last);
      await tester.pumpAndSettle();
      expect(rows().first, 'unread');
      await tester.tap(find.byKey(const Key('support-tab-in_progress')));
      await tester.pumpAndSettle();
      expect(rows(), ['urgent']);

      // Open the ticket: customer details for staff, reply as Support.
      await tester.tap(find.byType(AdminTicketRow));
      await tester.pumpAndSettle();
      expect(find.textContaining('+91 90000 11111'), findsOneWidget);
      expect(find.text('Order #QB-1'), findsOneWidget);
      expect(find.text('Reply to Delivery Partner'), findsNothing); // thread ticket is a customer ticket
      expect(find.text('Reply to Customer'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('support-composer')), 'On the way');
      await tester.tap(find.byKey(const Key('support-send')));
      await tester.pumpAndSettle();
      expect(f.sent.last['staff'], isTrue);
      expect(f.sent.last['internal'], isFalse);
      await tester.tap(find.byKey(const Key('support-mode-note')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('support-composer')), 'Check with store');
      await tester.tap(find.byKey(const Key('support-send')));
      await tester.pumpAndSettle();
      expect(f.sent.last['internal'], isTrue);

      // Status from the pill, assignment from the menu.
      await tester.tap(find.byKey(const Key('support-status-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Resolved').last);
      await tester.pumpAndSettle();
      expect(f.updates.last, {'id': 'urgent', 'status': 'resolved', 'priority': null, 'assign': null});
      await tester.tap(find.byIcon(Icons.more_horiz_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Assign to me'));
      await tester.pumpAndSettle();
      expect(f.updates.last, {'id': 'urgent', 'status': null, 'priority': null, 'assign': true});
    });

    test('list times read like the reference: time today, Yesterday, then the date', () {
      final now = DateTime(2026, 12, 5, 15);
      expect(supportListTime(DateTime(2026, 12, 5, 10, 24), now: now), '10:24 AM');
      expect(supportListTime(DateTime(2026, 12, 4, 9), now: now), 'Yesterday');
      expect(supportListTime(DateTime(2026, 12, 2, 9), now: now), 'Dec 2');
    });
  });

  testWidgets('an order kept only on this device explains itself and keeps the order number', (tester) async {
    final f = _Fake();
    await _pump(
      tester,
      RaiseTicketScreen(
        categories: SupportCategory.customer,
        orderNumber: '#QB-92014',
        notice: 'Order #QB-92014 is saved only on this device',
        messagePrefix: 'About order #QB-92014: ',
        backend: f.backend,
      ),
    );
    expect(find.byKey(const Key('support-notice')), findsOneWidget);
    expect(find.byKey(const Key('support-cat-wrong_item')), findsNothing);
    await tester.tap(find.byKey(const Key('support-cat-other')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('support-message')), 'one item is missing');
    await tester.tap(find.byKey(const Key('support-submit')));
    await tester.pumpAndSettle();
    expect(f.created.single['message'], 'About order #QB-92014: one item is missing');
    expect(f.created.single['order'], isNull);
  });

  test('category labels cover customer, rider and system tickets', () {
    expect(SupportCategory.labelFor('damaged_item'), 'Damaged item');
    expect(SupportCategory.labelFor('vehicle_breakdown'), 'Vehicle breakdown / accident');
    expect(SupportCategory.labelFor('low_rating'), 'Low rating');
    expect(SupportCategory.customer.where((c) => c.needsPhoto).map((c) => c.code), ['damaged_item']);
  });
}
