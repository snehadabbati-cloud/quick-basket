import 'dart:convert';

/// One row of stock history (public.inventory_movements), written only by the
/// database inventory functions.
class InventoryMovement {
  final String id;
  final String? variantId;
  final String? productId;

  /// opening_balance, reserved, re_reserved, released, fulfilled,
  /// awaiting_return, received, returned, damaged, correction
  final String type;

  /// Amount moved, in [unit] ('pack', or 'g' / 'ml' / 'pc' for shared pools).
  final int quantity;
  final String unit;
  final int? baseQuantity;
  final String? baseUnit;
  final int? shelfBefore;
  final int? shelfAfter;
  final int? reservedBefore;
  final int? reservedAfter;
  final String? orderId;
  final String? orderNumber;
  final String? note;
  final String actor;
  final DateTime createdAt;

  const InventoryMovement({
    required this.id,
    required this.type,
    required this.quantity,
    required this.unit,
    required this.actor,
    required this.createdAt,
    this.variantId,
    this.productId,
    this.baseQuantity,
    this.baseUnit,
    this.shelfBefore,
    this.shelfAfter,
    this.reservedBefore,
    this.reservedAfter,
    this.orderId,
    this.orderNumber,
    this.note,
  });

  factory InventoryMovement.fromJson(Map<String, dynamic> json) {
    final order = json['orders'];
    return InventoryMovement(
      id: json['id'] as String,
      variantId: json['variant_id'] as String?,
      productId: json['product_id'] as String?,
      type: (json['movement_type'] ?? json['reason'] ?? 'adjustment') as String,
      quantity: (json['quantity'] as num?)?.toInt() ?? (json['quantity_changed'] as num?)?.toInt().abs() ?? 0,
      unit: json['unit'] as String? ?? 'pack',
      baseQuantity: (json['base_quantity'] as num?)?.toInt(),
      baseUnit: json['base_unit'] as String?,
      shelfBefore: (json['previous_quantity'] as num?)?.toInt(),
      shelfAfter: (json['new_quantity'] as num?)?.toInt(),
      reservedBefore: (json['reserved_before'] as num?)?.toInt(),
      reservedAfter: (json['reserved_after'] as num?)?.toInt(),
      orderId: json['order_id'] as String?,
      orderNumber: order is Map ? order['order_number'] as String? : null,
      note: json['note'] as String?,
      actor: json['actor_label'] as String? ?? 'System',
      createdAt: DateTime.tryParse(json['created_at'] as String? ?? '')?.toLocal() ?? DateTime.now(),
    );
  }

  /// Change to physical shelf stock (negative = removed).
  int get shelfChange => (shelfAfter ?? 0) - (shelfBefore ?? 0);

  /// Change to what customers can buy (negative = fewer available).
  int get availableChange {
    final res = (reservedAfter ?? 0) - (reservedBefore ?? 0);
    return shelfChange - res;
  }
}

/// A stock rule enforced by the database refused the request.
class InventoryException implements Exception {
  /// INSUFFICIENT_STOCK, PRICE_CHANGED, BELOW_RESERVED, NOT_AUTHORISED,
  /// NOT_RETURNABLE, NO_CHANGE, UNKNOWN_PRODUCT, ...
  final String code;
  final String message;

  /// For INSUFFICIENT_STOCK: one entry per short line
  /// ({name, unit, requested, available}).
  final List<Map<String, dynamic>> shortItems;

  const InventoryException(this.code, this.message, {this.shortItems = const []});

  /// Build from a PostgREST error raised by the inventory functions.
  factory InventoryException.fromDatabase(String code, String? details, {String? hint}) {
    dynamic parsed;
    try {
      parsed = details == null ? null : jsonDecode(details);
    } catch (_) {}
    switch (code) {
      case 'INSUFFICIENT_STOCK':
        final items = parsed is List ? parsed.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList() : <Map<String, dynamic>>[];
        final msg = items.isEmpty
            ? (hint ?? 'Not enough stock for this order.')
            : items.map((i) {
                final avail = (i['available'] as num?)?.toInt();
                final name = '${i['name'] ?? 'An item'}${i['unit'] != null ? ' (${i['unit']})' : ''}';
                if (avail == null) return '$name is no longer available';
                return avail <= 0 ? '$name is out of stock' : 'Only $avail left of $name';
              }).join('. ');
        return InventoryException(code, msg, shortItems: items);
      case 'PRICE_CHANGED':
        return const InventoryException('PRICE_CHANGED', 'Prices changed since you added these items. Please review your cart.');
      case 'BELOW_RESERVED':
        final reserved = parsed is Map ? parsed['reserved'] : null;
        final unit = parsed is Map ? parsed['unit'] : null;
        return InventoryException(code,
            'Can\'t go below ${reserved ?? 'the reserved amount'}${unit != null && unit != 'pack' ? ' $unit' : ''} — reserved for placed orders.');
      case 'NOT_AUTHORISED':
        return const InventoryException('NOT_AUTHORISED', 'Only inventory staff can change stock. Please sign in with a staff account.');
      case 'NOT_RETURNABLE':
        return InventoryException(code, details ?? 'These items cannot be returned.');
      case 'NO_CHANGE':
        return const InventoryException('NO_CHANGE', 'That would not change the stock.');
      case 'STOCK_WRITE_FORBIDDEN':
        return const InventoryException('STOCK_WRITE_FORBIDDEN', 'Stock can only be changed through stock adjustments.');
      // Order security (Phase 0)
      case 'SIGN_IN_REQUIRED':
        return const InventoryException('SIGN_IN_REQUIRED', 'Please sign in to continue.');
      case 'NOT_YOUR_ORDER':
        return const InventoryException('NOT_YOUR_ORDER', 'This order belongs to a different account.');
      case 'CANCEL_WINDOW_CLOSED':
        return const InventoryException('CANCEL_WINDOW_CLOSED',
            'This order can no longer be cancelled here (60-second window passed). Please contact support.');
      case 'NOT_ASSIGNED_TO_YOU':
        return const InventoryException('NOT_ASSIGNED_TO_YOU', 'This order is not assigned to you.');
      case 'ORDER_CLOSED':
        return InventoryException(code, details ?? 'This order is already closed.');
      case 'ORDER_FIELD_PROTECTED':
        return InventoryException(code, details ?? 'That part of the order cannot be changed.');
      case 'NOT_A_RIDER':
        return InventoryException(code, details ?? 'This number is not registered as a Quick Basket delivery partner.');
      // Ratings & reviews (Phase 1)
      case 'REVIEW_NOT_ALLOWED':
        return InventoryException(code, details ?? "This order can't be rated.");
      case 'REVIEW_WINDOW_CLOSED':
        return const InventoryException('REVIEW_WINDOW_CLOSED', 'Orders can be rated within 7 days of delivery.');
      case 'REVIEW_LOCKED':
        return const InventoryException('REVIEW_LOCKED', 'Reviews can be edited for 24 hours after you submit them.');
      case 'INVALID_RATING':
        return const InventoryException('INVALID_RATING', 'Choose 1 to 5 stars.');
      case 'INVALID_TAG':
        return const InventoryException('INVALID_TAG', "One of the feedback options isn't recognised.");
      case 'NOT_IN_ORDER':
        return InventoryException(code, details ?? 'You can only review products from this order.');
      case 'REASON_REQUIRED':
        return InventoryException(code, details ?? 'Give a reason for hiding this review.');
      // Tips (Phase 2)
      case 'INVALID_TIP':
        return const InventoryException('INVALID_TIP', 'Tips are whole rupees from ₹1 to ₹500.');
      case 'TIP_WINDOW_CLOSED':
        return const InventoryException('TIP_WINDOW_CLOSED', 'Tips can be added within 48 hours of delivery.');
      case 'TIP_ALREADY_PAID':
        return const InventoryException('TIP_ALREADY_PAID', 'You have already tipped for this order.');
      // Support tickets (Phase 3)
      case 'INVALID_CATEGORY':
        return const InventoryException('INVALID_CATEGORY', 'Choose what the problem is about.');
      case 'MESSAGE_REQUIRED':
        return const InventoryException('MESSAGE_REQUIRED', 'Write a message or add a photo.');
      case 'MESSAGE_TOO_LONG':
        return InventoryException(code, details ?? 'Keep the message under 2000 characters.');
      case 'TICKET_NOT_FOUND':
        return const InventoryException('TICKET_NOT_FOUND', 'This ticket could not be found.');
      case 'NOT_SIGNED_IN':
        return const InventoryException('NOT_SIGNED_IN', 'Please sign in to contact support.');
      case 'NOT_ALLOWED':
        return InventoryException(code, details ?? 'You are not allowed to do that.');
      // Ticket resolutions
      case 'ORDER_NOT_DELIVERED':
        return InventoryException(code, details ?? 'Replacements and refunds can be given after the order is delivered.');
      case 'QUANTITY_TOO_HIGH':
        return InventoryException(code, details ?? 'That is more than can still be replaced or refunded.');
      case 'REFUND_TOO_HIGH':
        return InventoryException(code, details ?? 'Refunds cannot exceed what the customer paid.');
      case 'REFUND_NOT_PENDING':
        return InventoryException(code, details ?? 'This refund is not waiting to be paid.');
      case 'REFERENCE_REQUIRED':
        return InventoryException(code, details ?? 'Enter the UPI or bank transaction id of the payment you made.');
      case 'REPLACEMENT_ORDER':
        return InventoryException(code, details ?? 'This is a free replacement. Rate or tip on the original order instead.');
      case 'RESOLUTION_NOT_FOUND':
        return const InventoryException('RESOLUTION_NOT_FOUND', 'That replacement or refund could not be found.');
      case 'TICKET_CLOSED':
        return InventoryException(code, details ?? 'This ticket is closed.');
      // Rider <-> customer chat (Phase 4)
      case 'CHAT_CLOSED':
        return InventoryException(code, details ?? 'This chat is closed.');
      case 'RIDER_ALREADY_LINKED':
        return InventoryException(code, details ?? 'This delivery partner is linked to another login. Contact the store.');
      default:
        return InventoryException(code, details ?? code);
    }
  }

  static const _codes = {
    'INSUFFICIENT_STOCK', 'PRICE_CHANGED', 'BELOW_RESERVED', 'NOT_AUTHORISED', 'NOT_RETURNABLE',
    'NO_CHANGE', 'UNKNOWN_PRODUCT', 'INVALID_QUANTITY', 'INVALID_ADJUSTMENT', 'EMPTY_ORDER',
    'STOCK_WRITE_FORBIDDEN', 'VARIANT_REQUIRED', 'UNKNOWN_ORDER_ITEM', 'NO_ACTIVE_STORE',
    'SIGN_IN_REQUIRED', 'NOT_YOUR_ORDER', 'CANCEL_WINDOW_CLOSED', 'NOT_ASSIGNED_TO_YOU', 'ORDER_CLOSED',
    'ORDER_FIELD_PROTECTED', 'NOT_A_RIDER', 'RIDER_ALREADY_LINKED', 'ORDER_NOT_FOUND', 'INVALID_STAGE',
    'INVALID_STATUS', 'UNKNOWN_RIDER',
    'REVIEW_NOT_ALLOWED', 'REVIEW_WINDOW_CLOSED', 'REVIEW_LOCKED', 'INVALID_RATING', 'INVALID_TAG',
    'NOT_IN_ORDER', 'REASON_REQUIRED', 'UNKNOWN_REVIEW', 'INVALID_KIND',
    'INVALID_TIP', 'TIP_WINDOW_CLOSED', 'TIP_ALREADY_PAID', 'TIP_NOT_ALLOWED', 'TIP_PAYMENT_PENDING',
    'INVALID_CATEGORY', 'MESSAGE_REQUIRED', 'MESSAGE_TOO_LONG', 'PHOTO_REQUIRED', 'ORDER_REQUIRED',
    'INVALID_ATTACHMENT', 'TOO_MANY_TICKETS', 'TICKET_NOT_FOUND', 'TICKET_CLOSED', 'NOT_ALLOWED', 'SLOW_DOWN',
    'INVALID_PRIORITY', 'NOT_SIGNED_IN', 'CHAT_CLOSED',
    'ORDER_NOT_DELIVERED', 'QUANTITY_TOO_HIGH', 'REFUND_TOO_HIGH', 'REFUND_NOT_PENDING', 'RESOLUTION_NOT_FOUND',
    'REFERENCE_REQUIRED', 'REPLACEMENT_ORDER',
  };

  static bool isInventoryCode(String message) => _codes.contains(message.trim());

  @override
  String toString() => message;
}

/// Converts pack counts and base units into labels like "40 packs", "80 kg".
class StockUnits {
  StockUnits._();

  static String _trim(double n) {
    if (n == n.roundToDouble()) return n.toStringAsFixed(0);
    final s = n.toStringAsFixed(2);
    return s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  }

  /// 2000 g -> "2 kg", 750 ml -> "750 ml", 18 pc -> "18 pcs".
  static String base(int amount, String unit) {
    switch (unit) {
      case 'g':
        return amount.abs() >= 1000 ? '${_trim(amount / 1000)} kg' : '$amount g';
      case 'ml':
        return amount.abs() >= 1000 ? '${_trim(amount / 1000)} L' : '$amount ml';
      default:
        return '$amount ${amount.abs() == 1 ? 'pc' : 'pcs'}';
    }
  }

  static String packs(int n) => '$n ${n == 1 ? 'pack' : 'packs'}';

  /// Parses a variant label into (pack size, base unit) the same way the
  /// catalog migration does: "2 kg" -> (2000, g), "Pack of 6 Cans" -> (6, pc).
  static (int, String) parse(String unitLabel) {
    final s = unitLabel.toLowerCase();
    RegExpMatch? m;
    if ((m = RegExp(r'pack of (\d+)\s*x\s*(\d+(?:\.\d+)?)\s*g').firstMatch(s)) != null) {
      return ((int.parse(m!.group(1)!) * double.parse(m.group(2)!)).round(), 'g');
    }
    if ((m = RegExp(r'pack of \d+\s*\((\d+(?:\.\d+)?)\s*g\)').firstMatch(s)) != null) {
      return (double.parse(m!.group(1)!).round(), 'g');
    }
    if ((m = RegExp(r'pack of (\d+)').firstMatch(s)) != null) return (int.parse(m!.group(1)!), 'pc');
    if ((m = RegExp(r'(\d+(?:\.\d+)?)\s*kg').firstMatch(s)) != null) return ((double.parse(m!.group(1)!) * 1000).round(), 'g');
    if ((m = RegExp(r'(\d+(?:\.\d+)?)\s*(?:litre|liter|l\b)').firstMatch(s)) != null) {
      return ((double.parse(m!.group(1)!) * 1000).round(), 'ml');
    }
    if ((m = RegExp(r'(\d+(?:\.\d+)?)\s*ml').firstMatch(s)) != null) return (double.parse(m!.group(1)!).round(), 'ml');
    if ((m = RegExp(r'(\d+(?:\.\d+)?)\s*g').firstMatch(s)) != null) return (double.parse(m!.group(1)!).round(), 'g');
    return (1, 'pc');
  }
}
