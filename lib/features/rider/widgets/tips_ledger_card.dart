import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/tip_models.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import 'rider_ui.dart';

/// Tips credited to the rider by the server (rider_earnings_ledger).
/// Real money and test / simulated money are shown apart, and the card says
/// plainly that payouts are not set up: earned is not the same as paid out.
class RiderTipsLedgerCard extends StatefulWidget {
  /// Null = the signed-in rider's ledger from Supabase.
  final Future<RiderEarningsLedger?> Function()? loader;
  const RiderTipsLedgerCard({super.key, this.loader});

  @override
  State<RiderTipsLedgerCard> createState() => _RiderTipsLedgerCardState();
}

class _RiderTipsLedgerCardState extends State<RiderTipsLedgerCard> {
  RiderEarningsLedger? _ledger;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await (widget.loader ?? SupabaseService().getMyRiderEarnings)();
    if (mounted) {
      setState(() {
        _ledger = l;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const SizedBox(height: 60, child: Center(child: CircularProgressIndicator(strokeWidth: 2)));
    final l = _ledger;
    if (l == null) return const SizedBox.shrink(); // offline / not linked to the server
    return RCard(
      key: const ValueKey('tips_ledger_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: _total('Tips earned', l.realMoneyTotal, 'Real money', AppColors.primaryDeep)),
              const SizedBox(width: 10),
              Expanded(child: _total('Test / simulated tips', l.notRealMoneyTotal, 'Not real money', const Color(0xFF7A5B00))),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            key: const ValueKey('payouts_notice'),
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: AppColors.surfaceMuted, borderRadius: BorderRadius.circular(10)),
            child: Text(
              l.payoutsEnabled
                  ? 'Paid out so far: ${qbRupees(l.paidOutTotal)}'
                  : 'Payouts are not set up yet. Tips are recorded here but have not been transferred to you.',
              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppColors.textSecondary),
            ),
          ),
          if (l.entries.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 10),
              child: Text('No tips yet.', style: TextStyle(color: AppColors.textSecondary)),
            )
          else
            for (final e in l.entries.take(8)) _entry(e),
        ],
      ),
    );
  }

  Widget _total(String label, double amount, String sub, Color color) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text(qbRupees(amount), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: color)),
          Text(sub, style: const TextStyle(fontSize: 11, color: AppColors.textMuted)),
        ],
      );

  Widget _entry(EarningsLedgerEntry e) {
    final real = e.isRealMoney;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        children: [
          Icon(e.entryType == 'checkout_tip' ? Icons.shopping_bag_outlined : Icons.volunteer_activism_outlined,
              size: 20, color: AppColors.textBody),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${e.title}${e.orderNumber != null ? ' · ${e.orderNumber}' : ''}',
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                Text(qbFriendlyDate(e.createdAt),
                    style: const TextStyle(fontSize: 11, color: AppColors.textMuted)),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: real ? AppColors.primaryLight : const Color(0xFFFFF4D1),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(TipModes.label(e.transactionMode),
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w900, color: real ? AppColors.primaryDeep : const Color(0xFF7A5B00))),
          ),
          const SizedBox(width: 8),
          Text(qbRupees(e.amount),
              style: TextStyle(
                  fontWeight: FontWeight.w900,
                  decoration: real ? null : TextDecoration.lineThrough,
                  color: real ? AppColors.textPrimary : AppColors.textMuted)),
        ],
      ),
    );
  }
}
