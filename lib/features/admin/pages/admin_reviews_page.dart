import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/review_models.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import '../widgets/admin_ui.dart';

/// Admin Reviews: every delivery and product review, with filters, the
/// linked low-rating ticket, and hide / restore for abusive reviews. Hidden
/// reviews stop counting toward ratings (recalculated by the database).
class AdminReviewsPage extends StatefulWidget {
  const AdminReviewsPage({super.key});

  @override
  State<AdminReviewsPage> createState() => _AdminReviewsPageState();
}

class _AdminReviewsPageState extends State<AdminReviewsPage> {
  List<AdminReview> _reviews = [];
  bool _loading = true;
  String _filter = 'all';
  String _search = '';

  @override
  void initState() {
    super.initState();
    _load();
    SupabaseService().reviewsNotifier.addListener(_load);
  }

  @override
  void dispose() {
    SupabaseService().reviewsNotifier.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final list = await SupabaseService().getAdminReviews();
    if (mounted) {
      setState(() {
        _reviews = list;
        _loading = false;
      });
    }
  }

  List<AdminReview> get _visible {
    final q = _search.trim().toLowerCase();
    return _reviews.where((r) {
      switch (_filter) {
        case 'low':
          if (!r.isLow) return false;
        case 'hidden':
          if (!r.hidden) return false;
        case 'rider':
          if (!r.isRider) return false;
        case 'product':
          if (r.isRider) return false;
      }
      if (q.isEmpty) return true;
      return r.subjectName.toLowerCase().contains(q) ||
          r.orderNumber.toLowerCase().contains(q) ||
          (r.comment ?? '').toLowerCase().contains(q);
    }).toList();
  }

  Future<void> _toggleHidden(AdminReview r) async {
    String? reason;
    if (!r.hidden) {
      reason = await _askReason();
      if (reason == null) return;
    }
    try {
      await SupabaseService().setReviewHidden(kind: r.kind, reviewId: r.id, hidden: !r.hidden, reason: reason);
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(r.hidden ? 'Review restored — it counts toward the rating again.' : 'Review hidden — removed from the rating.'),
      ));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceAll('Exception: ', ''))));
    }
  }

  Future<String?> _askReason() {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Hide this review?', style: TextStyle(fontWeight: FontWeight.w800)),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Hidden reviews are removed from public view and no longer count toward the rating.',
                  style: TextStyle(color: AppColors.textSecondary)),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Reason (required)', hintText: 'e.g. Abusive language'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () {
              final t = ctrl.text.trim();
              if (t.isNotEmpty) Navigator.pop(ctx, t);
            },
            child: const Text('Hide review'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mobile = Responsive.isMobile(context);
    final online = SupabaseService().isInitialized;
    final all = _reviews;
    final low = all.where((r) => r.isLow && !r.hidden).length;
    final hidden = all.where((r) => r.hidden).length;
    double? avg(Iterable<AdminReview> xs) {
      final v = xs.where((r) => !r.hidden).toList();
      return v.isEmpty ? null : v.fold<int>(0, (t, r) => t + r.rating) / v.length;
    }

    final riderAvg = avg(all.where((r) => r.isRider));
    final productAvg = avg(all.where((r) => !r.isRider));
    final rows = _visible;

    return ListView(
      padding: EdgeInsets.fromLTRB(mobile ? 16 : 32, 24, mobile ? 16 : 32, 40),
      children: [
        const AdminPageHeader(
          title: 'Reviews',
          subtitle: 'Delivery and product ratings from customers. Hide abusive reviews; 2-star ratings open a support ticket.',
        ),
        const SizedBox(height: 18),
        LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth >= 900 ? 4 : (c.maxWidth >= 460 ? 2 : 1);
          final w = (c.maxWidth - (cols - 1) * 14) / cols;
          final tiles = [
            ('Reviews', '${all.length}', Icons.reviews_outlined),
            ('Delivery rating', riderAvg == null ? '—' : riderAvg.toStringAsFixed(1), Icons.delivery_dining_rounded),
            ('Product rating', productAvg == null ? '—' : productAvg.toStringAsFixed(1), Icons.inventory_2_outlined),
            ('Need attention', '$low low · $hidden hidden', Icons.flag_outlined),
          ];
          return Wrap(
            spacing: 14,
            runSpacing: 14,
            children: [
              for (final t in tiles)
                SizedBox(
                  width: w,
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: qbCard(radius: 16),
                    child: Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(color: AppColors.primaryLight, borderRadius: BorderRadius.circular(12)),
                          child: Icon(t.$3, color: AppColors.primaryDeep),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(t.$1, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textSecondary)),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text(t.$2, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        }),
        const SizedBox(height: 18),
        AdminPanel(
          padding: EdgeInsets.zero,
          clip: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    AdminSegmented<String>(
                      filled: false,
                      options: const [
                        ('all', 'All'),
                        ('low', '2★ or less'),
                        ('rider', 'Delivery'),
                        ('product', 'Products'),
                        ('hidden', 'Hidden'),
                      ],
                      value: _filter,
                      onChanged: (v) => setState(() => _filter = v),
                    ),
                    SizedBox(
                      width: mobile ? double.infinity : 280,
                      height: 42,
                      child: AdminSearchField(hint: 'Search product, rider, order or text', onChanged: (v) => setState(() => _search = v)),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: AppColors.border),
              if (!online)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Text('Reviews are stored in Supabase. Connect to see customer reviews.',
                      style: TextStyle(color: AppColors.textSecondary)),
                )
              else if (_loading)
                const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()))
              else if (rows.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Text('No reviews match these filters.', style: TextStyle(color: AppColors.textSecondary)),
                )
              else
                for (final r in rows) _ReviewRow(review: r, onToggleHidden: () => _toggleHidden(r)),
            ],
          ),
        ),
      ],
    );
  }
}

class _ReviewRow extends StatelessWidget {
  final AdminReview review;
  final VoidCallback onToggleHidden;
  const _ReviewRow({required this.review, required this.onToggleHidden});

  @override
  Widget build(BuildContext context) {
    final r = review;
    return Opacity(
      opacity: r.hidden ? 0.6 : 1,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.divider))),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: r.isLow ? AppColors.errorLight : const Color(0xFFFFF4D1),
                borderRadius: BorderRadius.circular(12),
              ),
              alignment: Alignment.center,
              child: Text('${r.rating}★',
                  style: TextStyle(fontWeight: FontWeight.w800, color: r.isLow ? AppColors.error : AppColors.accentInk)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(r.subjectName, style: const TextStyle(fontWeight: FontWeight.w800)),
                      QbPill(
                        label: r.isRider ? 'Delivery' : 'Product',
                        background: r.isRider ? const Color(0xFFE8ECFB) : AppColors.primaryLight,
                        foreground: r.isRider ? const Color(0xFF3D55B8) : AppColors.primaryDeep,
                        fontSize: 11,
                      ),
                      if (r.hidden) const QbPill(label: 'Hidden', background: AppColors.surfaceMuted, foreground: AppColors.textBody, fontSize: 11),
                      if (r.ticketNumber != null)
                        QbPill(
                          label: 'Ticket ${r.ticketNumber}',
                          icon: Icons.confirmation_number_outlined,
                          background: AppColors.errorLight,
                          foreground: AppColors.error,
                          fontSize: 11,
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Order ${r.orderNumber}${r.createdAt != null ? ' · ${qbFriendlyDate(r.createdAt!)}, ${qbTime(r.createdAt!)}' : ''}${r.wasEdited ? ' · edited' : ''}',
                    style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                  ),
                  if (r.tags.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(r.tags.map(RiderReviewTags.label).join(' · '),
                          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppColors.textBody)),
                    ),
                  if ((r.comment ?? '').isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text('“${r.comment}”', style: const TextStyle(fontSize: 13, color: AppColors.textBody, height: 1.4)),
                    ),
                  if (r.hidden && r.hiddenReason != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text('Hidden: ${r.hiddenReason}', style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            TextButton.icon(
              onPressed: onToggleHidden,
              icon: Icon(r.hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 18),
              label: Text(r.hidden ? 'Restore' : 'Hide'),
            ),
          ],
        ),
      ),
    );
  }
}
