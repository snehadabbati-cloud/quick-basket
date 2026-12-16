import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/inventory_models.dart';
import '../../../models/resolution_models.dart';
import '../../../services/supabase_service.dart';

/// Replacement / refund actions for a support ticket (staff).
///
/// The server decides what is allowed and works out every amount; this panel
/// only shows the options it returns. No money moves from the app: refunds
/// are recorded as due, and staff record how they paid them.
class ResolutionBackend {
  final Future<ResolutionOptions> Function(String ticketId) options;
  final Future<String?> Function({required String ticketId, required String kind, required List<ResolutionPick> items, String? note})
      resolve;
  final Future<void> Function({required String resolutionId, required String method, String? reference}) markPaid;
  final Future<void> Function({required String resolutionId, required String reason}) cancel;

  const ResolutionBackend({required this.options, required this.resolve, required this.markPaid, required this.cancel});

  factory ResolutionBackend.live() {
    final svc = SupabaseService();
    return ResolutionBackend(
      options: svc.getResolutionOptions,
      resolve: svc.resolveSupportTicket,
      markPaid: svc.markRefundPaid,
      cancel: svc.cancelTicketResolution,
    );
  }
}

String _errorText(Object e, {String? kind}) {
  if (e is InventoryException) {
    if (e.code == 'INSUFFICIENT_STOCK' && kind == 'replacement') {
      return 'Not enough stock to send a replacement. Offer a refund instead.';
    }
    if (e.code == 'UNKNOWN_PRODUCT' && kind == 'replacement') {
      return 'This product is no longer sold, so it cannot be replaced. Offer a refund instead.';
    }
    return e.message;
  }
  return e.toString().replaceFirst('Exception: ', '');
}

class TicketResolutionPanel extends StatefulWidget {
  final String ticketId;
  final ResolutionBackend backend;

  /// Changes when the conversation changes, so the panel reloads too
  /// (e.g. a replacement was delivered).
  final int refreshToken;

  /// Called after an action, so the conversation reloads.
  final VoidCallback onChanged;

  const TicketResolutionPanel({
    super.key,
    required this.ticketId,
    required this.backend,
    required this.onChanged,
    this.refreshToken = 0,
  });

  @override
  State<TicketResolutionPanel> createState() => _TicketResolutionPanelState();
}

class _TicketResolutionPanelState extends State<TicketResolutionPanel> {
  ResolutionOptions? _opts;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(TicketResolutionPanel old) {
    super.didUpdateWidget(old);
    if (old.ticketId != widget.ticketId || old.refreshToken != widget.refreshToken) _load();
  }

  Future<void> _load() async {
    try {
      final o = await widget.backend.options(widget.ticketId);
      if (mounted) {
        setState(() {
          _opts = o;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = _errorText(e));
    }
  }

  void _snack(String m) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(m)));

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
      await _load();
      widget.onChanged();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _resolve(String kind) async {
    final opts = _opts;
    if (opts == null) return;
    final picked = await showDialog<(List<ResolutionPick>, String?)>(
      context: context,
      builder: (_) => ResolveItemsDialog(kind: kind, options: opts),
    );
    if (picked == null || !mounted) return;
    await _run(() async {
      try {
        final number = await widget.backend.resolve(ticketId: widget.ticketId, kind: kind, items: picked.$1, note: picked.$2);
        _snack(kind == 'replacement'
            ? 'Replacement order ${number ?? ''} created. Accept and pack it on the Orders board.'
            : 'Refund approved. Record it here once it has been paid.');
      } catch (e) {
        _snack(_errorText(e, kind: kind));
      }
    });
  }

  Future<void> _markPaid(TicketResolution r) async {
    final res = await showDialog<(String, String?)>(context: context, builder: (_) => MarkRefundPaidDialog(resolution: r));
    if (res == null || !mounted) return;
    await _run(() async {
      try {
        await widget.backend.markPaid(resolutionId: r.id, method: res.$1, reference: res.$2);
        _snack(r.isRealMoney ? 'Refund recorded as paid.' : 'Test Mode refund recorded.');
      } catch (e) {
        _snack(_errorText(e));
      }
    });
  }

  Future<void> _withdraw(TicketResolution r) async {
    final reason = await showDialog<String>(context: context, builder: (_) => const _ReasonDialog());
    if (reason == null || !mounted) return;
    await _run(() async {
      try {
        await widget.backend.cancel(resolutionId: r.id, reason: reason);
        _snack('Refund withdrawn.');
      } catch (e) {
        _snack(_errorText(e));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final o = _opts;
    if (o == null) {
      if (_error == null) return const SizedBox.shrink();
      return _frame(Text(_error!, style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary)));
    }
    final canAct = o.canResolve && o.anyRemaining && !_busy;
    return _frame(Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Text('Resolve', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5)),
            OutlinedButton.icon(
              key: const Key('resolve-replacement'),
              onPressed: canAct ? () => _resolve('replacement') : null,
              icon: const Icon(Icons.autorenew_rounded, size: 18),
              label: const Text('Send replacement'),
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
            ),
            OutlinedButton.icon(
              key: const Key('resolve-refund'),
              onPressed: canAct && o.refundLeftPaise > 0 ? () => _resolve('refund') : null,
              icon: const Icon(Icons.currency_rupee_rounded, size: 18),
              label: const Text('Refund'),
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
            ),
            if (_busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            if (!o.canResolve && o.reason != null)
              Text(o.reason!, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary))
            else if (o.canResolve && !o.anyRemaining)
              const Text('Every item on this order has been replaced or refunded.',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
          ],
        ),
        if (o.resolutions.isNotEmpty) ...[
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 150),
            child: ListView(
              shrinkWrap: true,
              children: [for (final r in o.resolutions.reversed) _row(r)],
            ),
          ),
        ],
      ],
    ));
  }

  Widget _frame(Widget child) => Container(
        width: double.infinity,
        color: const Color(0xFFF7FAF8),
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: child,
      );

  Widget _row(TicketResolution r) {
    final (bg, fg) = switch (r.status) {
      'completed' => (AppColors.primaryLight, AppColors.primaryDeep),
      'cancelled' => (const Color(0xFFF1F3F4), AppColors.textMuted),
      _ => (const Color(0xFFFFF4D1), const Color(0xFF946200)),
    };
    final title = r.isRefund
        ? 'Refund ${rupeesFromPaise(r.amountPaise)}${r.isRealMoney ? '' : ' · Test Mode, not real money'}'
        : 'Replacement${r.replacementOrderNumber != null ? ' · ${r.replacementOrderNumber}' : ''}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(children: [
        Icon(r.isRefund ? Icons.currency_rupee_rounded : Icons.autorenew_rounded, size: 18, color: fg),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            Text(
              [
                if (r.itemsText != null) r.itemsText!,
                if (r.payoutReference != null) 'Ref ${r.payoutReference}',
                if (r.cancelledReason != null) r.cancelledReason!,
              ].join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
          ]),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
          child: Text(r.statusLabel, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: fg)),
        ),
        if (r.isRefund && r.isPending) ...[
          const SizedBox(width: 6),
          TextButton(
            key: Key('mark-paid-${r.id}'),
            onPressed: _busy ? null : () => _markPaid(r),
            child: Text(r.isRealMoney ? 'Mark paid' : 'Record'),
          ),
          IconButton(
            tooltip: 'Withdraw refund',
            onPressed: _busy ? null : () => _withdraw(r),
            icon: const Icon(Icons.undo_rounded, size: 18),
          ),
        ],
      ]),
    );
  }
}

/// Choose items and quantities for a replacement or refund.
class ResolveItemsDialog extends StatefulWidget {
  final String kind; // replacement | refund
  final ResolutionOptions options;
  const ResolveItemsDialog({super.key, required this.kind, required this.options});

  @override
  State<ResolveItemsDialog> createState() => _ResolveItemsDialogState();
}

class _ResolveItemsDialogState extends State<ResolveItemsDialog> {
  late final Map<String, int> _qty = {for (final i in widget.options.items) i.orderItemId: 0};
  final _note = TextEditingController();

  bool get _refund => widget.kind == 'refund';
  int get _picked => _qty.values.fold(0, (a, b) => a + b);
  int get _refundPaise => widget.options.items.fold(0, (t, i) => t + (_qty[i.orderItemId] ?? 0) * i.refundEachPaise);
  bool get _overCap => _refund && _refundPaise > widget.options.refundLeftPaise;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final o = widget.options;
    return AlertDialog(
      title: Text(_refund ? 'Refund items' : 'Send a free replacement'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _banner(),
              const SizedBox(height: 10),
              for (final i in o.items) _itemRow(i),
              if (_refund) ...[
                const Divider(height: 20),
                Row(children: [
                  const Expanded(child: Text('Refund', style: TextStyle(fontWeight: FontWeight.w800))),
                  Text(rupeesFromPaise(_refundPaise),
                      key: const Key('refund-preview'),
                      style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: _overCap ? AppColors.error : null)),
                ]),
                Text(
                  'Price minus its share of the coupon. Up to ${rupeesFromPaise(o.refundLeftPaise)} can still be refunded on this order.',
                  style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                controller: _note,
                maxLength: 500,
                decoration: const InputDecoration(labelText: 'Note for the team (optional)', isDense: true),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const Key('resolve-confirm'),
          onPressed: _picked == 0 || _overCap
              ? null
              : () => Navigator.of(context).pop((
                    [for (final e in _qty.entries) if (e.value > 0) ResolutionPick(e.key, e.value)],
                    _note.text.trim().isEmpty ? null : _note.text.trim(),
                  )),
          child: Text(_refund ? 'Approve refund' : 'Create replacement order'),
        ),
      ],
    );
  }

  Widget _banner() {
    final String text;
    if (!_refund) {
      text = 'A new ₹0 order goes to the same customer and address. It reserves stock and appears on the Orders '
          'board to accept, pack and assign a rider.';
    } else if (widget.options.isRealMoney) {
      text = 'Cash on delivery order: this is real money. The app does not send it. Pay the customer by UPI, cash or '
          'bank transfer, then press "Mark paid".';
    } else {
      text = 'This order was paid online in Test Mode, so the refund is recorded only. No real money moves.';
    }
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: AppColors.infoLight, borderRadius: BorderRadius.circular(10)),
      child: Text(text, style: const TextStyle(fontSize: 12.5, color: AppColors.info)),
    );
  }

  Widget _itemRow(ResolutionItem i) {
    final q = _qty[i.orderItemId] ?? 0;
    final short = !_refund && q > i.inStock;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${i.productName} (${i.variantUnit})', style: const TextStyle(fontWeight: FontWeight.w700)),
            Text(
              [
                'Ordered ${i.quantity}',
                if (i.resolvedQty > 0) '${i.resolvedQty} already resolved',
                if (_refund) '${rupeesFromPaise(i.refundEachPaise)} each' else 'In stock ${i.inStock}',
              ].join(' · '),
              style: TextStyle(fontSize: 12, color: short ? AppColors.error : AppColors.textSecondary),
            ),
          ]),
        ),
        IconButton(
          tooltip: 'Less',
          onPressed: q > 0 ? () => setState(() => _qty[i.orderItemId] = q - 1) : null,
          icon: const Icon(Icons.remove_circle_outline_rounded),
        ),
        SizedBox(width: 22, child: Text('$q', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w800))),
        IconButton(
          key: Key('more-${i.orderItemId}'),
          tooltip: 'More',
          onPressed: q < i.remaining ? () => setState(() => _qty[i.orderItemId] = q + 1) : null,
          icon: const Icon(Icons.add_circle_outline_rounded),
        ),
      ]),
    );
  }
}

/// How a due refund was paid. Test Mode refunds only need confirming.
class MarkRefundPaidDialog extends StatefulWidget {
  final TicketResolution resolution;
  const MarkRefundPaidDialog({super.key, required this.resolution});

  @override
  State<MarkRefundPaidDialog> createState() => _MarkRefundPaidDialogState();
}

class _MarkRefundPaidDialogState extends State<MarkRefundPaidDialog> {
  String _method = 'upi';
  final _ref = TextEditingController();

  @override
  void dispose() {
    _ref.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.resolution;
    final amount = rupeesFromPaise(r.amountPaise);
    if (!r.isRealMoney) {
      return AlertDialog(
        title: const Text('Record Test Mode refund'),
        content: Text('$amount for ${r.itemsText ?? 'these items'}.\n\nThis order was paid in Test Mode. No real money is sent.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(('simulated', null)), child: const Text('Record')),
        ],
      );
    }
    return AlertDialog(
      title: Text('Mark $amount as paid'),
      content: SizedBox(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Only do this after you have paid the customer.', style: TextStyle(color: AppColors.textSecondary)),
          const SizedBox(height: 8),
          RadioGroup<String>(
            groupValue: _method,
            onChanged: (v) => setState(() => _method = v ?? 'upi'),
            child: const Column(children: [
              RadioListTile<String>(value: 'upi', title: Text('UPI'), dense: true),
              RadioListTile<String>(value: 'cash', title: Text('Cash'), dense: true),
              RadioListTile<String>(value: 'bank', title: Text('Bank transfer'), dense: true),
            ]),
          ),
          TextField(
            controller: _ref,
            maxLength: 100,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: _method == 'cash' ? 'Note (optional)' : 'Transaction id of the payment',
              helperText: _method == 'cash' ? null : 'Required. The customer sees it with the refund.',
              isDense: true,
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const Key('mark-paid-confirm'),
          // A transfer counts as paid only with its transaction id.
          onPressed: _method != 'cash' && _ref.text.trim().length < 4
              ? null
              : () => Navigator.of(context).pop((_method, _ref.text.trim().isEmpty ? null : _ref.text.trim())),
          child: const Text('Mark paid'),
        ),
      ],
    );
  }
}

class _ReasonDialog extends StatefulWidget {
  const _ReasonDialog();

  @override
  State<_ReasonDialog> createState() => _ReasonDialogState();
}

class _ReasonDialogState extends State<_ReasonDialog> {
  final _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Withdraw refund'),
      content: TextField(
        controller: _c,
        autofocus: true,
        maxLength: 300,
        decoration: const InputDecoration(labelText: 'Reason (the customer sees this)'),
        onChanged: (_) => setState(() {}),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          onPressed: _c.text.trim().isEmpty ? null : () => Navigator.of(context).pop(_c.text.trim()),
          child: const Text('Withdraw'),
        ),
      ],
    );
  }
}
