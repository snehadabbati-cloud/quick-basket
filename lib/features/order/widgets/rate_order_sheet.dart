import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/cart_item_model.dart';
import '../../../models/order_model.dart';
import '../../../models/review_models.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';

const _starColor = Color(0xFFE0A100);

/// Delivered-order card: invites the customer to rate, or shows what they
/// rated and whether it can still be edited. All rules (owner only, 7 days
/// after delivery, 24-hour edit window) are enforced by the database.
class OrderRatingCard extends StatefulWidget {
  final OrderModel order;
  const OrderRatingCard({super.key, required this.order});

  @override
  State<OrderRatingCard> createState() => _OrderRatingCardState();
}

class _OrderRatingCardState extends State<OrderRatingCard> {
  OrderReviewState? _state;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = await SupabaseService().getOrderReview(widget.order.id);
    if (mounted) {
      setState(() {
        _state = s;
        _loading = false;
      });
    }
  }

  Future<void> _open() async {
    final s = _state;
    if (s == null) return;
    final updated = await RateOrderSheet.show(context, order: widget.order, state: s);
    if (updated != null && mounted) setState(() => _state = updated);
  }

  @override
  Widget build(BuildContext context) {
    if (!SupabaseService().canRateOrder(widget.order)) return const SizedBox.shrink();
    if (_loading) {
      return const SizedBox(height: 64, child: Center(child: CircularProgressIndicator(strokeWidth: 2)));
    }
    final s = _state;
    if (s == null) return const SizedBox.shrink();

    final rated = s.hasAnyReview;
    final editable = (s.rider?.editable ?? false) || s.products.any((p) => p.editable);
    final canAddMore = s.canReview &&
        ((s.hasRider && s.rider == null) || widget.order.items.any((i) => s.productReview(i.variant.id) == null));
    if (!rated && !s.canReview) return const SizedBox.shrink(); // 7-day window passed

    String subtitle;
    if (!rated) {
      subtitle = 'Tell us about ${s.riderName ?? 'your delivery'} and the products — it takes 30 seconds.';
    } else if (editable) {
      final until = [s.rider?.editableUntil, ...s.products.map((p) => p.editableUntil)]
          .whereType<DateTime>()
          .fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a);
      subtitle = 'Thanks for rating! You can edit until ${until == null ? 'tomorrow' : '${qbFriendlyDate(until)}, ${qbTime(until)}'}.';
    } else if (canAddMore) {
      subtitle = 'Thanks! You can still rate the items you skipped.';
    } else {
      subtitle = 'Thanks for your feedback. Ratings are final after 24 hours.';
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: qbCard(radius: 16),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: const Color(0xFFFFF4D1), borderRadius: BorderRadius.circular(12)),
            child: const Icon(Icons.star_rounded, color: _starColor),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  rated
                      ? (s.rider != null ? 'You rated the delivery ${s.rider!.rating}★' : 'You rated this order')
                      : 'Rate your order',
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 2),
                Text(subtitle, style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary, height: 1.35)),
              ],
            ),
          ),
          if (!rated || editable || canAddMore) ...[
            const SizedBox(width: 10),
            ElevatedButton(
              onPressed: _open,
              style: ElevatedButton.styleFrom(minimumSize: const Size(0, 40), padding: const EdgeInsets.symmetric(horizontal: 14)),
              child: Text(rated ? (editable ? 'Edit' : 'Rate more') : 'Rate'),
            ),
          ],
        ],
      ),
    );
  }
}

/// Bottom sheet to rate the delivery partner and each product.
class RateOrderSheet extends StatefulWidget {
  final OrderModel order;
  final OrderReviewState state;
  const RateOrderSheet({super.key, required this.order, required this.state});

  static Future<OrderReviewState?> show(BuildContext context, {required OrderModel order, required OrderReviewState state}) {
    return showModalBottomSheet<OrderReviewState>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.9, maxWidth: 620),
          child: RateOrderSheet(order: order, state: state),
        ),
      ),
    );
  }

  @override
  State<RateOrderSheet> createState() => _RateOrderSheetState();
}

class _ProductDraft {
  final CartItemModel item;
  final bool locked;
  int rating;
  final TextEditingController comment;
  _ProductDraft(this.item, {required this.locked, this.rating = 0, String? text})
      : comment = TextEditingController(text: text ?? '');
}

class _RateOrderSheetState extends State<RateOrderSheet> {
  late int _riderRating = widget.state.rider?.rating ?? 0;
  late final Set<String> _tags = {...?widget.state.rider?.tags};
  late final _riderComment = TextEditingController(text: widget.state.rider?.comment ?? '');
  late final bool _riderLocked = widget.state.rider != null && !widget.state.rider!.editable;
  late final List<_ProductDraft> _products;
  bool _saving = false;
  String? _error;

  OrderReviewState get s => widget.state;

  @override
  void initState() {
    super.initState();
    final seen = <String>{};
    _products = [
      for (final it in widget.order.items)
        if (seen.add(it.variant.id))
          _ProductDraft(
            it,
            locked: s.productReview(it.variant.id) != null
                ? !s.productReview(it.variant.id)!.editable
                : !s.canReview,
            rating: s.productReview(it.variant.id)?.rating ?? 0,
            text: s.productReview(it.variant.id)?.comment,
          ),
    ];
  }

  @override
  void dispose() {
    _riderComment.dispose();
    for (final p in _products) {
      p.comment.dispose();
    }
    super.dispose();
  }

  bool get _riderEditable => s.hasRider && !_riderLocked && (s.rider != null || s.canReview);

  Future<void> _submit() async {
    final rider = (_riderEditable && _riderRating > 0)
        ? {'rating': _riderRating, 'tags': _tags.toList(), 'comment': _riderComment.text.trim()}
        : null;
    final products = [
      for (final p in _products)
        if (!p.locked && p.rating > 0)
          {'variant_id': p.item.variant.id, 'rating': p.rating, 'comment': p.comment.text.trim()},
    ];
    if (rider == null && products.isEmpty) {
      setState(() => _error = 'Tap the stars to rate the delivery or a product.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final updated = await SupabaseService().submitOrderReview(
        orderId: widget.order.id,
        rider: rider,
        products: products,
      );
      if (!mounted) return;
      Navigator.pop(context, updated);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Thanks for your feedback! You can edit it for 24 hours.'), behavior: SnackBarBehavior.floating),
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.toString().replaceAll('Exception: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 8, 6),
            child: Row(
              children: [
                const Expanded(
                  child: Text('Rate your order', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
                ),
                IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
              ],
            ),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              children: [
                if (s.hasRider) ...[
                  _sectionTitle('Delivery by ${s.riderName ?? 'your delivery partner'}',
                      _riderLocked ? 'Final — ratings can be edited for 24 hours' : null),
                  const SizedBox(height: 8),
                  _StarPicker(
                    value: _riderRating,
                    enabled: _riderEditable,
                    size: 38,
                    onChanged: (v) => setState(() => _riderRating = v),
                  ),
                  if (_riderRating > 0) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final e in (_riderRating >= 4 ? RiderReviewTags.positive : RiderReviewTags.negative).entries)
                          FilterChip(
                            label: Text(e.value),
                            selected: _tags.contains(e.key),
                            onSelected: _riderEditable
                                ? (on) => setState(() => on ? _tags.add(e.key) : _tags.remove(e.key))
                                : null,
                            selectedColor: AppColors.primaryLight,
                            checkmarkColor: AppColors.primaryDeep,
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _riderComment,
                      enabled: _riderEditable,
                      maxLength: 1000,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        hintText: 'Anything else about the delivery? (optional)',
                        helperText: 'Your written comment goes to Quick Basket, not to the delivery partner.',
                        helperMaxLines: 2,
                      ),
                    ),
                  ],
                  const Divider(height: 28),
                ],
                _sectionTitle('Products', 'Reviews are shown to other shoppers as “Verified purchase”, without your name.'),
                const SizedBox(height: 6),
                for (final p in _products) _productRow(p),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(_error!, style: const TextStyle(color: AppColors.error, fontWeight: FontWeight.w600)),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: ElevatedButton(
              onPressed: _saving ? null : _submit,
              style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
              child: Text(_saving ? 'Saving…' : (s.hasAnyReview ? 'Save changes' : 'Submit ratings')),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String title, String? note) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
          if (note != null) Text(note, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
        ],
      );

  Widget _productRow(_ProductDraft p) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SizedBox(width: 44, height: 44, child: QbProductImage(product: p.item.product, radius: 10, iconSize: 20)),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(p.item.product.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    Text(p.locked && p.rating > 0 ? '${p.item.variant.unit} · final' : p.item.variant.unit,
                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                  ],
                ),
              ),
              _StarPicker(value: p.rating, enabled: !p.locked, size: 26, onChanged: (v) => setState(() => p.rating = v)),
            ],
          ),
          if (p.rating > 0 && !p.locked)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 56),
              child: TextField(
                controller: p.comment,
                maxLength: 2000,
                maxLines: 2,
                minLines: 1,
                decoration: const InputDecoration(hintText: 'Write a review (optional)', isDense: true),
              ),
            ),
        ],
      ),
    );
  }
}

class _StarPicker extends StatelessWidget {
  final int value;
  final bool enabled;
  final double size;
  final ValueChanged<int> onChanged;
  const _StarPicker({required this.value, required this.enabled, required this.size, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 1; i <= 5; i++)
          Semantics(
            button: true,
            selected: i <= value,
            label: '$i star${i == 1 ? '' : 's'}',
            child: InkResponse(
              onTap: enabled ? () => onChanged(i) : null,
              radius: size * 0.7,
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  i <= value ? Icons.star_rounded : Icons.star_outline_rounded,
                  size: size,
                  color: i <= value ? _starColor : (enabled ? AppColors.borderStrong : AppColors.border),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
