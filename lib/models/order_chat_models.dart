/// Rider <-> customer chat on an active delivery (Phase 4).
///
/// The server (supabase/migrations/20261208000000_order_chat.sql) decides who
/// may read or write, hides phone numbers, e-mails and the delivery OTP, and
/// only ever returns first names.
class OrderChatMessage {
  final String id;
  final String senderRole; // customer | rider | system
  final String body;
  final bool mine;
  final bool redacted;
  final DateTime createdAt;

  const OrderChatMessage({
    required this.id,
    required this.senderRole,
    required this.body,
    required this.mine,
    required this.createdAt,
    this.redacted = false,
  });

  factory OrderChatMessage.fromJson(Map<String, dynamic> j) => OrderChatMessage(
        id: '${j['id']}',
        senderRole: '${j['sender_role'] ?? 'system'}',
        body: '${j['body'] ?? ''}',
        mine: j['mine'] == true,
        redacted: j['redacted'] == true,
        createdAt: DateTime.tryParse('${j['created_at']}')?.toLocal() ?? DateTime.now(),
      );
}

class OrderChat {
  final String orderId;
  final String? orderNumber;
  final String role; // customer | rider | staff
  final bool canSend;
  final String? closedReason;
  final String? riderName;
  final String? customerName;
  final int unread;
  final List<OrderChatMessage> messages;

  const OrderChat({
    required this.orderId,
    required this.role,
    required this.canSend,
    required this.messages,
    this.orderNumber,
    this.closedReason,
    this.riderName,
    this.customerName,
    this.unread = 0,
  });

  /// The name of the person on the other side, as the viewer should see it.
  String get otherName => switch (role) {
        'customer' => riderName ?? 'Your delivery partner',
        'rider' => customerName ?? 'Customer',
        _ => 'Delivery chat',
      };

  factory OrderChat.fromJson(Map<String, dynamic> j) => OrderChat(
        orderId: '${j['order_id']}',
        orderNumber: j['order_number']?.toString(),
        role: '${j['role'] ?? 'customer'}',
        canSend: j['can_send'] == true,
        closedReason: j['closed_reason']?.toString(),
        riderName: j['rider_name']?.toString(),
        customerName: j['customer_name']?.toString(),
        unread: (j['unread'] as num?)?.toInt() ?? 0,
        messages: [
          for (final m in (j['messages'] as List? ?? const []))
            OrderChatMessage.fromJson(Map<String, dynamic>.from(m as Map)),
        ],
      );
}

/// One active delivery with unread chat messages (badges, notifications).
class OrderChatUnread {
  final String orderId;
  final String? orderNumber;
  final int unread;
  final String? lastMessage;
  final DateTime lastAt;

  const OrderChatUnread({
    required this.orderId,
    required this.unread,
    required this.lastAt,
    this.orderNumber,
    this.lastMessage,
  });

  factory OrderChatUnread.fromJson(Map<String, dynamic> j) => OrderChatUnread(
        orderId: '${j['order_id']}',
        orderNumber: j['order_number']?.toString(),
        unread: (j['unread'] as num?)?.toInt() ?? 0,
        lastMessage: j['last_message']?.toString(),
        lastAt: DateTime.tryParse('${j['last_at']}')?.toLocal() ?? DateTime.now(),
      );
}

/// Tap-to-send replies, so nobody has to type while riding or waiting.
class OrderChatQuickReplies {
  OrderChatQuickReplies._();

  static const customer = [
    'Please ring the bell',
    'Please leave it at the door',
    'I am coming down',
    'Please call the store if you can\'t find the address',
    'Thank you!',
  ];

  static const rider = [
    'I have picked up your order',
    'On my way, arriving in 5 minutes',
    'I have reached your location',
    'I can\'t find your address. Please share a landmark.',
    'I am at the gate',
  ];

  static List<String> forRole(String role) => role == 'rider' ? rider : (role == 'customer' ? customer : const []);
}
