/// Ratings and reviews (Phase 1). All rules (who may review, 7-day window,
/// 24-hour edit lock, recalculated ratings, hiding) are enforced in Supabase:
/// supabase/migrations/20261202000000_ratings_reviews.sql.
library;

/// Quick-feedback tags for the delivery partner. Codes must match
/// public.qb_rider_review_tags() in the database.
class RiderReviewTags {
  RiderReviewTags._();

  static const positive = <String, String>{
    'on_time': 'On time',
    'polite': 'Polite',
    'careful_handling': 'Handled with care',
    'followed_instructions': 'Followed instructions',
  };
  static const negative = <String, String>{
    'late': 'Late',
    'rude': 'Rude',
    'damaged_items': 'Damaged items',
    'didnt_follow_instructions': 'Ignored instructions',
  };

  static String label(String code) => positive[code] ?? negative[code] ?? code;
  static bool isPositive(String code) => positive.containsKey(code);
}

DateTime? _date(dynamic v) => v == null ? null : DateTime.tryParse(v.toString())?.toLocal();

/// One submitted review (the delivery partner or one product) as the
/// customer sees it.
class SubmittedReview {
  final int rating;
  final List<String> tags;
  final String? comment;
  final String? variantId;
  final DateTime? createdAt;
  final DateTime? editableUntil;
  final bool editable;
  final bool hidden;

  const SubmittedReview({
    required this.rating,
    this.tags = const [],
    this.comment,
    this.variantId,
    this.createdAt,
    this.editableUntil,
    this.editable = false,
    this.hidden = false,
  });

  factory SubmittedReview.fromJson(Map<String, dynamic> j) => SubmittedReview(
        rating: (j['rating'] as num).toInt(),
        tags: ((j['tags'] as List?) ?? const []).map((e) => e.toString()).toList(),
        comment: j['comment'] as String?,
        variantId: j['variant_id'] as String?,
        createdAt: _date(j['created_at']),
        editableUntil: _date(j['editable_until']),
        editable: j['editable'] == true,
        hidden: j['hidden'] == true,
      );
}

/// What the customer has rated for an order, and what they can still do.
class OrderReviewState {
  final String orderId;
  final bool canReview;
  final DateTime? reviewDeadline;
  final bool hasRider;
  final String? riderName;
  final SubmittedReview? rider;
  final List<SubmittedReview> products;

  const OrderReviewState({
    required this.orderId,
    required this.canReview,
    this.reviewDeadline,
    this.hasRider = false,
    this.riderName,
    this.rider,
    this.products = const [],
  });

  factory OrderReviewState.fromJson(Map<String, dynamic> j) => OrderReviewState(
        orderId: j['order_id'] as String,
        canReview: j['can_review'] == true,
        reviewDeadline: _date(j['review_deadline']),
        hasRider: j['has_rider'] == true,
        riderName: j['rider_name'] as String?,
        rider: j['rider'] == null ? null : SubmittedReview.fromJson(Map<String, dynamic>.from(j['rider'] as Map)),
        products: ((j['products'] as List?) ?? const [])
            .map((e) => SubmittedReview.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList(),
      );

  SubmittedReview? productReview(String variantId) {
    for (final p in products) {
      if (p.variantId == variantId) return p;
    }
    return null;
  }

  bool get hasAnyReview => rider != null || products.isNotEmpty;

  /// Something can still be added (within 7 days) or edited (within 24 h).
  bool get canSubmitOrEdit =>
      (canReview) || (rider?.editable ?? false) || products.any((p) => p.editable);
}

/// The rider's own feedback: never customer names or written comments.
class RiderFeedback {
  final double? rating;
  final int ratingCount;
  final Map<int, int> stars;
  final Map<String, int> tags;
  final List<({int rating, List<String> tags, DateTime? date})> recent;

  const RiderFeedback({
    this.rating,
    this.ratingCount = 0,
    this.stars = const {},
    this.tags = const {},
    this.recent = const [],
  });

  factory RiderFeedback.fromJson(Map<String, dynamic> j) => RiderFeedback(
        rating: (j['rating'] as num?)?.toDouble(),
        ratingCount: (j['rating_count'] as num?)?.toInt() ?? 0,
        stars: {
          for (final e in ((j['stars'] as Map?) ?? const {}).entries) int.parse(e.key.toString()): (e.value as num).toInt(),
        },
        tags: {for (final e in ((j['tags'] as Map?) ?? const {}).entries) e.key.toString(): (e.value as num).toInt()},
        recent: ((j['recent'] as List?) ?? const []).map((e) {
          final m = Map<String, dynamic>.from(e as Map);
          return (
            rating: (m['rating'] as num).toInt(),
            tags: ((m['tags'] as List?) ?? const []).map((t) => t.toString()).toList(),
            date: _date(m['date']),
          );
        }).toList(),
      );
}

/// A visible product review shown to shoppers (no customer identity).
class PublicProductReview {
  final String id;
  final int rating;
  final String? comment;
  final String? variantUnit;
  final DateTime? createdAt;
  final bool edited;

  const PublicProductReview({
    required this.id,
    required this.rating,
    this.comment,
    this.variantUnit,
    this.createdAt,
    this.edited = false,
  });

  factory PublicProductReview.fromJson(Map<String, dynamic> j) => PublicProductReview(
        id: j['id'] as String,
        rating: (j['rating'] as num).toInt(),
        comment: j['comment'] as String?,
        variantUnit: j['variant_unit'] as String?,
        createdAt: _date(j['created_at']),
        edited: j['edited'] == true,
      );
}

/// A review as staff see it in the Admin Reviews page.
class AdminReview {
  final String kind; // 'rider' | 'product'
  final String id;
  final String orderId;
  final String orderNumber;
  final int rating;
  final List<String> tags;
  final String? comment;
  final bool hidden;
  final String? hiddenReason;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final String subjectName;
  final String? ticketNumber;

  const AdminReview({
    required this.kind,
    required this.id,
    required this.orderId,
    required this.orderNumber,
    required this.rating,
    this.tags = const [],
    this.comment,
    this.hidden = false,
    this.hiddenReason,
    this.createdAt,
    this.updatedAt,
    required this.subjectName,
    this.ticketNumber,
  });

  bool get isRider => kind == 'rider';
  bool get isLow => rating <= 2;
  bool get wasEdited => createdAt != null && updatedAt != null && updatedAt!.difference(createdAt!).inSeconds > 1;

  factory AdminReview.fromJson(Map<String, dynamic> j) => AdminReview(
        kind: j['kind'] as String,
        id: j['id'] as String,
        orderId: j['order_id'] as String,
        orderNumber: j['order_number'] as String? ?? '',
        rating: (j['rating'] as num).toInt(),
        tags: ((j['tags'] as List?) ?? const []).map((e) => e.toString()).toList(),
        comment: j['comment'] as String?,
        hidden: j['is_hidden'] == true,
        hiddenReason: j['hidden_reason'] as String?,
        createdAt: _date(j['created_at']),
        updatedAt: _date(j['updated_at']),
        subjectName: j['subject_name'] as String? ?? (j['kind'] == 'rider' ? 'Delivery partner' : 'Product'),
        ticketNumber: j['ticket_number'] as String?,
      );
}
