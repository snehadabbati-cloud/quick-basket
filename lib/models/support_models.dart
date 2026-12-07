import 'package:flutter/material.dart';

/// Support tickets and chat (Phase 3; rules enforced in
/// supabase/migrations/20261205000000_support_chat.sql).

/// One kind of problem a customer or rider can raise.
class SupportCategory {
  final String code;
  final String label;
  final String hint;
  final IconData icon;
  final bool needsOrder;
  final bool needsPhoto;

  const SupportCategory(this.code, this.label, this.hint, this.icon, {this.needsOrder = true, this.needsPhoto = false});

  /// Customer problems. Codes must match qb_support_category() in the database.
  static const customer = [
    SupportCategory('missing_item', 'Missing item', 'Something was not in the bag', Icons.remove_shopping_cart_outlined),
    SupportCategory('damaged_item', 'Damaged item', 'Add a photo of the damage', Icons.broken_image_outlined, needsPhoto: true),
    SupportCategory('wrong_item', 'Wrong item', 'You received a different product', Icons.swap_horiz_rounded),
    SupportCategory('late_delivery', 'Late delivery', 'The order took too long', Icons.schedule_rounded),
    SupportCategory('payment_refund', 'Payment or refund', 'Charged wrongly, refund not received', Icons.currency_rupee_rounded,
        needsOrder: false),
    SupportCategory('rider_behaviour', 'Delivery partner behaviour', 'Tell us what happened', Icons.person_outline_rounded),
    SupportCategory('other', 'Something else', 'Any other question', Icons.help_outline_rounded, needsOrder: false),
  ];

  /// Rider problems raised during a delivery (Report issue screen). These
  /// also flag the order for the store team.
  static const riderDelivery = [
    SupportCategory('customer_unreachable', 'Customer not reachable', 'Called several times, no answer', Icons.phone_disabled_rounded),
    SupportCategory('wrong_address', 'Wrong / incomplete address', 'Unable to locate the address', Icons.wrong_location_outlined),
    SupportCategory('customer_refused', 'Customer refused order', 'Customer declined at doorstep', Icons.block_rounded),
    SupportCategory('otp_problem', 'OTP locked / not working', "Customer can't share a valid OTP", Icons.lock_clock_outlined),
    SupportCategory('items_problem', 'Damaged or missing items', 'Items missing at pickup or damaged', Icons.inventory_outlined),
    SupportCategory('vehicle_breakdown', 'Vehicle breakdown / accident', 'Need help from the store', Icons.two_wheeler_outlined,
        needsOrder: false),
  ];

  /// Rider problems raised from Profile → Help & support (no order needed).
  static const riderGeneral = [
    SupportCategory('vehicle_breakdown', 'Vehicle breakdown / accident', 'Need help urgently', Icons.two_wheeler_outlined,
        needsOrder: false),
    SupportCategory('app_problem', 'App problem', 'Something in the app is not working', Icons.phonelink_erase_rounded,
        needsOrder: false),
    SupportCategory('rider_other', 'Something else', 'Any other question', Icons.help_outline_rounded, needsOrder: false),
  ];

  static String labelFor(String code) {
    for (final c in [...customer, ...riderDelivery, ...riderGeneral]) {
      if (c.code == code) return c.label;
    }
    if (code == 'low_rating') return 'Low rating';
    return code.replaceAll('_', ' ');
  }
}

DateTime? _date(dynamic v) => v == null ? null : DateTime.tryParse(v.toString())?.toLocal();

/// A ticket in a list (customer / rider "My tickets", or the staff queue).
class SupportTicket {
  final String id;
  final String number;
  final String category;
  final String subject;
  final String? description;
  final String status; // open | in_progress | resolved | closed
  final String priority; // low | normal | high | urgent
  final String? orderId;
  final String? orderNumber;
  final String? raisedByRole; // customer | rider | system
  final String? raiserName; // staff only
  final String? raiserPhone; // staff only, never sent to customers / riders
  final DateTime? orderCreatedAt;
  final String? assignedName; // staff only
  final bool assignedToMe;
  final bool isInternal;
  final DateTime createdAt;
  final DateTime lastActivity;
  final String? lastMessage;
  final int unread;

  const SupportTicket({
    required this.id,
    required this.number,
    required this.category,
    required this.subject,
    this.description,
    required this.status,
    required this.priority,
    this.orderId,
    this.orderNumber,
    this.raisedByRole,
    this.raiserName,
    this.raiserPhone,
    this.orderCreatedAt,
    this.assignedName,
    this.assignedToMe = false,
    this.isInternal = false,
    required this.createdAt,
    required this.lastActivity,
    this.lastMessage,
    this.unread = 0,
  });

  factory SupportTicket.fromJson(Map<String, dynamic> j) {
    final created = _date(j['created_at']) ?? DateTime.now();
    return SupportTicket(
      id: j['id'].toString(),
      number: (j['ticket_number'] ?? '').toString(),
      category: (j['category'] ?? '').toString(),
      subject: (j['subject'] ?? '').toString(),
      description: j['description']?.toString(),
      status: (j['status'] ?? 'open').toString(),
      priority: (j['priority'] ?? 'normal').toString(),
      orderId: j['order_id']?.toString(),
      orderNumber: j['order_number']?.toString(),
      raisedByRole: j['raised_by_role']?.toString(),
      raiserName: j['raiser_name']?.toString(),
      raiserPhone: j['raiser_phone']?.toString(),
      orderCreatedAt: _date(j['order_created_at']),
      assignedName: j['assigned_name']?.toString(),
      assignedToMe: j['assigned_to_me'] == true,
      isInternal: j['is_internal'] == true,
      createdAt: created,
      lastActivity: _date(j['last_at']) ?? _date(j['last_message_at']) ?? created,
      lastMessage: j['last_message']?.toString(),
      unread: (j['unread'] as num?)?.toInt() ?? 0,
    );
  }

  SupportTicket copyWith({String? status, String? priority, bool? assignedToMe, String? assignedName, bool clearAssigned = false}) =>
      SupportTicket(
        id: id,
        number: number,
        category: category,
        subject: subject,
        description: description,
        status: status ?? this.status,
        priority: priority ?? this.priority,
        orderId: orderId,
        orderNumber: orderNumber,
        raisedByRole: raisedByRole,
        raiserName: raiserName,
        raiserPhone: raiserPhone,
        orderCreatedAt: orderCreatedAt,
        assignedName: clearAssigned ? null : (assignedName ?? this.assignedName),
        assignedToMe: assignedToMe ?? this.assignedToMe,
        isInternal: isInternal,
        createdAt: createdAt,
        lastActivity: lastActivity,
        lastMessage: lastMessage,
        unread: unread,
      );

  bool get isOpen => status == 'open' || status == 'in_progress';
  bool get isClosed => status == 'closed';

  String get statusLabel => switch (status) {
        'open' => 'Open',
        'in_progress' => 'In progress',
        'resolved' => 'Resolved',
        'closed' => 'Closed',
        _ => status,
      };

  String get priorityLabel => '${priority[0].toUpperCase()}${priority.substring(1)}';
}

/// One chat message. Internal notes only ever reach staff.
class SupportMessage {
  final String id;
  final String senderRole; // customer | rider | staff | system
  final String? senderName;
  final String? body;
  final String? attachmentPath;
  final bool internalNote;
  final bool mine;
  final DateTime createdAt;

  const SupportMessage({
    required this.id,
    required this.senderRole,
    this.senderName,
    this.body,
    this.attachmentPath,
    this.internalNote = false,
    this.mine = false,
    required this.createdAt,
  });

  factory SupportMessage.fromJson(Map<String, dynamic> j) => SupportMessage(
        id: j['id'].toString(),
        senderRole: (j['sender_role'] ?? 'system').toString(),
        senderName: j['sender_name']?.toString(),
        body: j['body']?.toString(),
        attachmentPath: j['attachment_path']?.toString(),
        internalNote: j['is_internal_note'] == true,
        mine: j['mine'] == true,
        createdAt: _date(j['created_at']) ?? DateTime.now(),
      );

  bool get isSystem => senderRole == 'system';
  bool get isStaff => senderRole == 'staff';
}

/// A ticket with its conversation.
class SupportThread {
  final SupportTicket ticket;
  final List<SupportMessage> messages;

  const SupportThread(this.ticket, this.messages);

  factory SupportThread.fromJson(Map<String, dynamic> j) => SupportThread(
        SupportTicket.fromJson(Map<String, dynamic>.from(j['ticket'] as Map)),
        ((j['messages'] as List?) ?? const [])
            .map((m) => SupportMessage.fromJson(Map<String, dynamic>.from(m as Map)))
            .toList(),
      );
}

/// Result of raising a ticket.
class SupportTicketCreated {
  final String ticketId;
  final String ticketNumber;

  /// True when the same problem on the same order was already open: the
  /// message was added to that ticket instead.
  final bool reused;

  const SupportTicketCreated(this.ticketId, this.ticketNumber, this.reused);

  factory SupportTicketCreated.fromJson(Map<String, dynamic> j) =>
      SupportTicketCreated(j['ticket_id'].toString(), (j['ticket_number'] ?? '').toString(), j['reused'] == true);
}
