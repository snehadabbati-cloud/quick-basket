import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/category_model.dart';
import '../../../models/inventory_models.dart';
import '../../../models/product_model.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import '../widgets/admin_ui.dart';

/// Store Inventory (PRD Section 6).
///
/// Shows what is on the shelf, what is held for placed orders, and what
/// customers can buy. Every number comes from Supabase; every change goes
/// through the database's adjust_stock() and is recorded in stock history.
class AdminInventoryScreen extends StatefulWidget {
  const AdminInventoryScreen({super.key});

  @override
  State<AdminInventoryScreen> createState() => _AdminInventoryScreenState();
}

const _reservedColor = Color(0xFF5B74D6);
const _lowColor = Color(0xFFD99A00);
const _lowBg = Color(0xFFFFF4D1);

enum _Status { ok, low, out }

/// One stock line: a pack size with its own stock, or a shared pool
/// (loose produce) that several pack sizes sell from.
class _StockRow {
  final ProductModel product;
  final ProductVariant? variant; // null for a shared pool
  const _StockRow(this.product, this.variant);

  bool get isPool => variant == null;
  String get key => isPool ? 'pool-${product.id}' : variant!.id;

  /// Unit the row counts in: 'pack', or g / ml / pc for pools.
  String get unit => isPool ? (product.stockBaseUnit ?? 'pc') : 'pack';
  int get shelf => isPool ? product.sharedStock : variant!.shelfQuantity;
  int get reserved => isPool ? product.sharedReserved : variant!.reservedQuantity;
  int get available => (shelf - reserved).clamp(0, 1 << 31);
  int get reorder => isPool ? product.sharedReorderLevel : variant!.reorderLevel;

  _Status get status => available <= 0
      ? _Status.out
      : (available <= reorder ? _Status.low : _Status.ok);

  String get sku {
    if (isPool) return 'Shared stock';
    final v = variant!;
    if (v.sku != null && v.sku!.isNotEmpty) return v.sku!;
    return (v.id.length > 8 ? v.id.substring(0, 8) : v.id).toUpperCase();
  }
  String get packLabel => isPool ? 'Loose · by ${unit == 'g' ? 'weight' : unit == 'ml' ? 'volume' : 'piece'}' : variant!.unit;

  /// "40 packs" or "140 kg".
  String amount(int n) => isPool ? StockUnits.base(n, unit) : StockUnits.packs(n);

  /// Secondary line in base units: "= 80 kg". Empty for pools / single items.
  String baseOf(int n) {
    if (isPool) return '';
    final v = variant!;
    if (v.baseUnit == 'pc' && v.packSize == 1) return '';
    return StockUnits.base(n * v.packSize, v.baseUnit);
  }

  /// Price of one row unit, for stock value.
  double get unitPrice {
    if (!isPool) return variant!.sellingPrice;
    final cheapest = product.variants.isEmpty ? null : product.variants.first;
    return cheapest == null ? 0 : cheapest.sellingPrice / cheapest.packSize;
  }

  String get soldAs => product.variants.map((v) => v.unit).join(' · ');
}

class _AdminInventoryScreenState extends State<AdminInventoryScreen> {
  String _searchQuery = '';
  String? _selectedCategory;
  String _tab = 'all';
  List<ProductModel> _products = [];
  List<CategoryModel> _categories = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadProducts();
    _loadCategories();
    SupabaseService().inventoryNotifier.addListener(_onInventoryChanged);
  }

  void _onInventoryChanged() {
    if (mounted) _loadProducts();
  }

  @override
  void dispose() {
    SupabaseService().inventoryNotifier.removeListener(_onInventoryChanged);
    super.dispose();
  }

  Future<void> _loadProducts() async {
    final list = await SupabaseService().getProducts();
    if (mounted) {
      setState(() {
        _products = list;
        _loading = false;
      });
    }
  }

  Future<void> _loadCategories() async {
    final cats = await SupabaseService().getAllCategories();
    if (mounted) setState(() => _categories = cats);
  }

  List<_StockRow> get _allRows {
    final rows = <_StockRow>[];
    for (final p in _products) {
      if (p.isSharedStock) {
        rows.add(_StockRow(p, null));
      } else {
        for (final v in p.variants) {
          rows.add(_StockRow(p, v));
        }
      }
    }
    return rows;
  }

  List<_StockRow> _filtered(List<_StockRow> all) {
    final q = _searchQuery.trim().toLowerCase();
    final rows = all.where((r) {
      final p = r.product;
      if (_selectedCategory != null && p.categoryId != _selectedCategory) return false;
      if (q.isNotEmpty &&
          !p.name.toLowerCase().contains(q) &&
          !p.brand.toLowerCase().contains(q) &&
          !r.sku.toLowerCase().contains(q) &&
          !p.variants.any((v) => (v.sku ?? '').toLowerCase().contains(q))) {
        return false;
      }
      switch (_tab) {
        case 'low':
          return r.status == _Status.low;
        case 'out':
          return r.status == _Status.out;
        case 'reserved':
          return r.reserved > 0;
      }
      return true;
    }).toList();
    rows.sort((a, b) {
      final ra = a.reorder <= 0 ? a.available.toDouble() : a.available / a.reorder;
      final rb = b.reorder <= 0 ? b.available.toDouble() : b.available / b.reorder;
      return ra.compareTo(rb);
    });
    return rows;
  }

  // ------------------------------------------------------------------ actions

  Future<void> _openAdjust(_StockRow row, {String reason = 'received'}) async {
    final changed = await _AdjustPanel.show(context, row: row, initialReason: reason);
    if (changed != null && mounted) {
      await _loadProducts();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(changed)));
    }
  }

  void _showImportDialog() {
    final ctrl = TextEditingController();
    String? result;
    bool busy = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Text('Import stock count from CSV', style: TextStyle(fontWeight: FontWeight.w800)),
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'One row per line: sku,packs_on_shelf  (e.g. VAR-1-2,40). Each row is saved as a count correction in stock history. Shared pools (loose produce) are adjusted from their row instead.',
                  style: TextStyle(fontSize: 13, color: AppColors.textSecondary, height: 1.4),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  maxLines: 8,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                  decoration: const InputDecoration(hintText: 'VAR-1-2,40'),
                ),
                if (result != null) ...[
                  const SizedBox(height: 10),
                  Text(result!, style: const TextStyle(fontWeight: FontWeight.w700, color: AppColors.primaryDeep)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
            ElevatedButton(
              onPressed: busy
                  ? null
                  : () async {
                      setD(() => busy = true);
                      var updated = 0;
                      final problems = <String>[];
                      for (final line in ctrl.text.split('\n')) {
                        final parts = line.split(',').map((s) => s.trim()).toList();
                        if (parts.length < 2 || parts[0].isEmpty) continue;
                        final qty = int.tryParse(parts[1]);
                        final row = _allRows.where((r) => !r.isPool && (r.sku.toLowerCase() == parts[0].toLowerCase() || r.variant!.id == parts[0])).firstOrNull;
                        if (qty == null || qty < 0 || row == null) {
                          problems.add('${parts[0]}: not found or bad number');
                          continue;
                        }
                        if (qty == row.shelf) continue;
                        try {
                          await SupabaseService().adjustStock(
                            type: 'correction',
                            quantity: qty,
                            variantId: row.variant!.id,
                            note: 'CSV stock import',
                          );
                          updated++;
                        } catch (e) {
                          problems.add('${parts[0]}: $e');
                        }
                      }
                      await _loadProducts();
                      setD(() {
                        busy = false;
                        result = 'Updated $updated rows${problems.isEmpty ? '' : ' · ${problems.length} skipped (${problems.take(2).join('; ')})'}';
                      });
                    },
              child: Text(busy ? 'Importing…' : 'Import'),
            ),
          ],
        ),
      ),
    );
  }

  void _showPurchaseOrder() {
    final items = _allRows
        .where((r) => !r.isPool && r.status != _Status.ok)
        .map((r) => (r, (r.reorder * 3 - r.available).clamp(1, 9999)))
        .toList()
      ..sort((a, b) => a.$1.available.compareTo(b.$1.available));
    final csv = StringBuffer('sku,product,pack,available_packs,order_packs\n');
    for (final i in items) {
      csv.writeln([i.$1.sku, i.$1.product.name, i.$1.packLabel, i.$1.available, i.$2].map(csvCell).join(','));
    }
    bool busy = false;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Text('Purchase order', style: TextStyle(fontWeight: FontWeight.w800)),
          content: SizedBox(
            width: 560,
            child: items.isEmpty
                ? const Text('Everything is above its reorder level — nothing to order.')
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text('${items.length} items at or below their reorder level',
                          style: const TextStyle(color: AppColors.textSecondary)),
                      const SizedBox(height: 10),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 320),
                        child: ListView(
                          shrinkWrap: true,
                          children: items
                              .map((i) => ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    leading: SizedBox(width: 36, height: 36, child: QbProductImage(product: i.$1.product, radius: 8, iconSize: 18)),
                                    title: Text('${i.$1.product.name} · ${i.$1.packLabel}', style: const TextStyle(fontWeight: FontWeight.w700)),
                                    subtitle: Text('Available: ${i.$1.amount(i.$1.available)}'),
                                    trailing: Text('Order ${StockUnits.packs(i.$2)}', style: const TextStyle(fontWeight: FontWeight.w800)),
                                  ))
                              .toList(),
                        ),
                      ),
                    ],
                  ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
            if (items.isNotEmpty) ...[
              OutlinedButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  showCsvExportDialog(context, title: 'Purchase order CSV', csv: csv.toString().trimRight());
                },
                child: const Text('Export CSV'),
              ),
              ElevatedButton(
                onPressed: busy
                    ? null
                    : () async {
                        setD(() => busy = true);
                        var done = 0;
                        for (final i in items) {
                          try {
                            await SupabaseService().adjustStock(
                              type: 'received',
                              quantity: i.$2,
                              variantId: i.$1.variant!.id,
                              note: 'Purchase order received',
                            );
                            done++;
                          } catch (_) {}
                        }
                        await _loadProducts();
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Purchase order received — $done of ${items.length} items restocked')),
                          );
                        }
                      },
                child: Text(busy ? 'Saving…' : 'Mark as received'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final mobile = Responsive.isMobile(context);
    final all = _allRows;
    final rows = _filtered(all);
    final ok = all.where((r) => r.status == _Status.ok).length;
    final low = all.where((r) => r.status == _Status.low).length;
    final out = all.where((r) => r.status == _Status.out).length;
    final reservedRows = all.where((r) => r.reserved > 0).toList();
    final sellValue = all.fold<double>(0, (t, r) => t + r.available * r.unitPrice);
    final reservedValue = all.fold<double>(0, (t, r) => t + r.reserved * r.unitPrice);
    final shelfValue = all.fold<double>(0, (t, r) => t + r.shelf * r.unitPrice);
    final demo = SupabaseService().usingDemoCatalog;

    return ListView(
      padding: EdgeInsets.fromLTRB(mobile ? 16 : 32, 24, mobile ? 16 : 32, 40),
      children: [
        AdminPageHeader(
          title: 'Inventory',
          subtitle: 'What’s on the shelf, what’s held for orders, and what customers can buy right now',
          actions: [
            OutlinedButton.icon(
              onPressed: demo ? null : _showImportDialog,
              icon: const Icon(Icons.upload_rounded, size: 18),
              label: const Text('Import CSV'),
              style: OutlinedButton.styleFrom(backgroundColor: Colors.white, side: const BorderSide(color: AppColors.border)),
            ),
            OutlinedButton.icon(
              onPressed: demo ? null : _showPurchaseOrder,
              icon: const Icon(Icons.receipt_long_outlined, size: 18),
              label: const Text('Purchase order'),
              style: OutlinedButton.styleFrom(backgroundColor: Colors.white, side: const BorderSide(color: AppColors.border)),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _SourceBanner(demo: demo),
        const SizedBox(height: 18),
        _KpiRow(tiles: [
          _Kpi('Variants tracked', '${all.length}', '${_products.length} products', Icons.inventory_2_outlined, AppColors.primaryLight, AppColors.primaryDeep),
          _Kpi('Available to sell', qbRupees(sellValue), 'what customers can buy now', Icons.trending_up_rounded, AppColors.primaryLight, AppColors.primaryDeep),
          _Kpi('Reserved for orders', qbRupees(reservedValue), 'held across ${reservedRows.length} lines', Icons.schedule_rounded, const Color(0xFFE8ECFB), const Color(0xFF3D55B8)),
          _Kpi('Shelf stock value', qbRupees(shelfValue), 'on shelf × selling price', Icons.currency_rupee_rounded, _lowBg, AppColors.accentInk),
        ]),
        const SizedBox(height: 16),
        LayoutBuilder(builder: (context, c) {
          final health = _HealthCard(
            ok: ok,
            low: low,
            out: out,
            reservedLines: reservedRows.length,
            onPick: (t) => setState(() => _tab = t),
          );
          final attention = _AttentionCard(
            rows: all.where((r) => r.status != _Status.ok).toList()
              ..sort((a, b) => a.available.compareTo(b.available)),
            onRestock: (r) => _openAdjust(r, reason: 'received'),
          );
          if (c.maxWidth < 900) {
            return Column(children: [health, const SizedBox(height: 16), attention]);
          }
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [Expanded(flex: 7, child: health), const SizedBox(width: 16), Expanded(flex: 5, child: attention)],
            ),
          );
        }),
        const SizedBox(height: 16),
        AdminPanel(
          padding: EdgeInsets.zero,
          clip: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Text('All stock', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                    AdminSegmented<String>(
                      filled: false,
                      options: [
                        ('all', 'All ${all.length}'),
                        ('low', 'Low stock $low'),
                        ('out', 'Out of stock $out'),
                        ('reserved', 'Reserved ${reservedRows.length}'),
                      ],
                      value: _tab,
                      onChanged: (v) => setState(() => _tab = v),
                    ),
                    Container(
                      height: 42,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(borderRadius: BorderRadius.circular(12), border: Border.all(color: AppColors.border)),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String?>(
                          value: _categories.any((c) => c.id == _selectedCategory) ? _selectedCategory : null,
                          borderRadius: BorderRadius.circular(12),
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
                          items: [
                            const DropdownMenuItem<String?>(value: null, child: Text('All categories')),
                            ..._categories.map((c) => DropdownMenuItem<String?>(value: c.id, child: Text(c.name))),
                          ],
                          onChanged: (v) => setState(() => _selectedCategory = v),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: mobile ? double.infinity : 280,
                      height: 42,
                      child: AdminSearchField(hint: 'Search product or SKU', onChanged: (v) => setState(() => _searchQuery = v)),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: AppColors.border),
              if (_loading)
                const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))
              else if (rows.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(40),
                  child: Center(child: Text('No items match these filters', style: TextStyle(color: AppColors.textSecondary))),
                )
              else
                LayoutBuilder(builder: (context, c) {
                  if (c.maxWidth < 900) {
                    return Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        children: [
                          for (final r in rows) ...[
                            _StockCard(row: r, onAdjust: () => _openAdjust(r)),
                            const SizedBox(height: 10),
                          ],
                        ],
                      ),
                    );
                  }
                  return _StockTable(rows: rows, onAdjust: (r) => _openAdjust(r));
                }),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Text('Showing ${rows.length} of ${all.length} · lowest stock first',
                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                    const Text('Available to sell = on shelf − reserved for placed orders',
                        style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ============================================================================
// Pieces
// ============================================================================

class _SourceBanner extends StatelessWidget {
  final bool demo;
  const _SourceBanner({required this.demo});

  @override
  Widget build(BuildContext context) {
    final color = demo ? AppColors.accentInk : AppColors.primaryDeep;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: demo ? _lowBg : AppColors.primaryTint,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(demo ? Icons.cloud_off_rounded : Icons.cloud_done_rounded, size: 16, color: color),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                demo
                    ? 'Showing the built-in demo catalog — Supabase has no products yet. Stock can’t be changed until the inventory migrations are applied.'
                    : 'Live from Supabase · updates instantly when orders reserve or riders pick up stock',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Kpi {
  final String label, value, sub;
  final IconData icon;
  final Color bg, fg;
  const _Kpi(this.label, this.value, this.sub, this.icon, this.bg, this.fg);
}

class _KpiRow extends StatelessWidget {
  final List<_Kpi> tiles;
  const _KpiRow({required this.tiles});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final cols = c.maxWidth >= 1000 ? 4 : (c.maxWidth >= 480 ? 2 : 1);
      final w = (c.maxWidth - (cols - 1) * 14) / cols;
      return Wrap(
        spacing: 14,
        runSpacing: 14,
        children: [
          for (final t in tiles)
            SizedBox(
              width: w,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: qbCard(radius: 18),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(color: t.bg, borderRadius: BorderRadius.circular(14)),
                      child: Icon(t.icon, color: t.fg, size: 22),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(t.label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textSecondary)),
                          const SizedBox(height: 2),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(t.value, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800, letterSpacing: -0.4)),
                          ),
                          Text(t.sub, maxLines: 1, overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    });
  }
}

class _HealthCard extends StatelessWidget {
  final int ok, low, out, reservedLines;
  final ValueChanged<String> onPick;
  const _HealthCard({required this.ok, required this.low, required this.out, required this.reservedLines, required this.onPick});

  @override
  Widget build(BuildContext context) {
    final total = ok + low + out;
    String pct(int n) => total == 0 ? '0%' : '${(n / total * 100).round()}%';
    final parts = [
      ('In stock', ok, AppColors.primary, 'all'),
      ('Low stock', low, _lowColor, 'low'),
      ('Out of stock', out, AppColors.error, 'out'),
    ];
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: qbCard(radius: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(child: Text('Stock health', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
              Text('$total lines', style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
            ],
          ),
          const SizedBox(height: 16),
          Semantics(
            label: parts.map((p) => '${p.$1}: ${p.$2}').join(', '),
            child: SizedBox(
              height: 14,
              child: Row(
                children: [
                  for (var i = 0; i < parts.length; i++)
                    if (parts[i].$2 > 0) ...[
                      if (i > 0 && parts.take(i).any((p) => p.$2 > 0)) const SizedBox(width: 2),
                      Expanded(
                        flex: parts[i].$2,
                        child: Tooltip(
                          message: '${parts[i].$1}: ${parts[i].$2} (${pct(parts[i].$2)})',
                          child: Container(decoration: BoxDecoration(color: parts[i].$3, borderRadius: BorderRadius.circular(4))),
                        ),
                      ),
                    ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              for (var i = 0; i < parts.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => onPick(parts[i].$4),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(border: Border.all(color: AppColors.border), borderRadius: BorderRadius.circular(14)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(children: [
                            Container(width: 10, height: 10, decoration: BoxDecoration(color: parts[i].$3, borderRadius: BorderRadius.circular(3))),
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(parts[i].$1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textBody)),
                            ),
                          ]),
                          const SizedBox(height: 4),
                          Text('${parts[i].$2}', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
                          Text(pct(parts[i].$2), style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xFFF3F6FD), borderRadius: BorderRadius.circular(12)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.info_outline_rounded, size: 18, color: Color(0xFF3D55B8)),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '$reservedLines ${reservedLines == 1 ? 'line has' : 'lines have'} stock reserved for orders that haven’t left the store. It comes off the shelf when the rider picks up, and goes back on sale if the order is cancelled before pickup or payment fails.',
                    style: const TextStyle(fontSize: 13, color: Color(0xFF2E3F86), height: 1.4),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AttentionCard extends StatelessWidget {
  final List<_StockRow> rows;
  final ValueChanged<_StockRow> onRestock;
  const _AttentionCard({required this.rows, required this.onRestock});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: qbCard(radius: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            children: [
              Expanded(child: Text('Needs attention', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
              Text('Lowest available first', style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
            ],
          ),
          const SizedBox(height: 8),
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('Everything is above its reorder level.', style: TextStyle(color: AppColors.textSecondary)),
            ),
          for (final r in rows.take(4))
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.divider))),
              child: Row(
                children: [
                  SizedBox(width: 42, height: 42, child: QbProductImage(product: r.product, radius: 12, iconSize: 20)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('${r.product.name} · ${r.isPool ? 'loose' : r.packLabel}',
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                        Text(
                          r.available <= 0
                              ? 'Out of stock — customers can’t order'
                              : 'Only ${r.amount(r.available)} left · reorder at ${r.amount(r.reorder)}',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: r.available <= 0 ? AppColors.error : AppColors.accentInk),
                        ),
                      ],
                    ),
                  ),
                  OutlinedButton(
                    onPressed: () => onRestock(r),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(0, 38), padding: const EdgeInsets.symmetric(horizontal: 12)),
                    child: const Text('Restock'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Stacked bar: green = available to sell, blue = reserved for orders.
class _StockBar extends StatelessWidget {
  final _StockRow row;
  final double height;
  const _StockBar({required this.row, this.height = 10});

  @override
  Widget build(BuildContext context) {
    final a = row.available, r = row.reserved;
    return Tooltip(
      message: '${row.amount(row.shelf)} on shelf · ${row.amount(a)} available · ${row.amount(r)} reserved',
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 240),
        child: SizedBox(
          height: height,
          child: row.shelf == 0
              ? Container(decoration: BoxDecoration(color: AppColors.errorLight, borderRadius: BorderRadius.circular(height / 2)))
              : Row(
                  children: [
                    if (a > 0)
                      Expanded(
                        flex: a,
                        child: Container(decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(4))),
                      ),
                    if (a > 0 && r > 0) const SizedBox(width: 2),
                    if (r > 0)
                      Expanded(
                        flex: r,
                        child: Container(
                          constraints: const BoxConstraints(minWidth: 6),
                          decoration: BoxDecoration(color: _reservedColor, borderRadius: BorderRadius.circular(4)),
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  final _Status status;
  const _StatusPill(this.status);

  @override
  Widget build(BuildContext context) {
    final s = switch (status) {
      _Status.ok => ('In stock', AppColors.primaryLight, AppColors.primaryDeep, Icons.check_rounded),
      _Status.low => ('Low stock', _lowBg, AppColors.accentInk, Icons.warning_amber_rounded),
      _Status.out => ('Out of stock', AppColors.errorLight, AppColors.error, Icons.close_rounded),
    };
    return QbPill(label: s.$1, icon: s.$4, background: s.$2, foreground: s.$3, fontSize: 12);
  }
}

class _ProductCell extends StatelessWidget {
  final _StockRow row;
  const _ProductCell({required this.row});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(width: 52, height: 52, child: QbProductImage(product: row.product, radius: 14, iconSize: 22)),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(row.product.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              const SizedBox(height: 5),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(color: AppColors.surfaceMuted, borderRadius: BorderRadius.circular(6)),
                    child: Text(row.packLabel, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textBody)),
                  ),
                  Text(row.isPool ? 'Sold as ${row.soldAs}' : row.sku,
                      style: TextStyle(fontSize: 12, color: AppColors.textMuted, fontFamily: row.isPool ? null : 'monospace')),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _StockTable extends StatelessWidget {
  final List<_StockRow> rows;
  final ValueChanged<_StockRow> onAdjust;
  const _StockTable({required this.rows, required this.onAdjust});

  static const _flex = [26, 18, 12, 9, 11, 9];

  @override
  Widget build(BuildContext context) {
    Widget cell(int i, Widget child) => Expanded(flex: _flex[i], child: child);
    const head = TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: AppColors.textSecondary, letterSpacing: 0.6);
    return Column(
      children: [
        Container(
          color: const Color(0xFFF7FAF8),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          child: Row(children: [
            cell(0, const Text('PRODUCT', style: head)),
            cell(1, Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('STOCK ON SHELF', style: head),
                _legendDot(AppColors.primary, 'Available'),
                _legendDot(_reservedColor, 'Reserved'),
              ],
            )),
            cell(2, const Text('AVAILABLE TO SELL', style: head)),
            cell(3, const Text('REORDER AT', style: head)),
            cell(4, const Text('STATUS', style: head)),
            cell(5, const Align(alignment: Alignment.centerRight, child: Text('ACTION', style: head))),
          ]),
        ),
        for (final r in rows)
          InkWell(
            onTap: () => onAdjust(r),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.divider))),
              child: Row(
                children: [
                  cell(0, Padding(padding: const EdgeInsets.only(right: 12), child: _ProductCell(row: r))),
                  cell(1, Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _StockBar(row: r),
                        const SizedBox(height: 7),
                        Text.rich(
                          TextSpan(children: [
                            TextSpan(text: r.amount(r.shelf), style: const TextStyle(fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                            TextSpan(text: ' on shelf${r.reserved > 0 ? ' · ${r.amount(r.reserved)} reserved' : ''}'),
                          ]),
                          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                        ),
                      ],
                    ),
                  )),
                  cell(2, Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(r.amount(r.available),
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: switch (r.status) {
                              _Status.ok => AppColors.textPrimary,
                              _Status.low => AppColors.accentInk,
                              _Status.out => AppColors.error,
                            },
                          )),
                      if (r.baseOf(r.available).isNotEmpty)
                        Text(r.baseOf(r.available), style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                    ],
                  )),
                  cell(3, Text(r.amount(r.reorder), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textBody))),
                  cell(4, Align(alignment: Alignment.centerLeft, child: _StatusPill(r.status))),
                  cell(5, Align(
                    alignment: Alignment.centerRight,
                    child: OutlinedButton.icon(
                      onPressed: () => onAdjust(r),
                      icon: const Icon(Icons.tune_rounded, size: 16),
                      label: const Text('Adjust'),
                      style: OutlinedButton.styleFrom(minimumSize: const Size(0, 38), padding: const EdgeInsets.symmetric(horizontal: 12)),
                    ),
                  )),
                ],
              ),
            ),
          ),
      ],
    );
  }

  static Widget _legendDot(Color c, String label) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 9, height: 9, decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(3))),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppColors.textSecondary)),
        ],
      );
}

class _StockCard extends StatelessWidget {
  final _StockRow row;
  final VoidCallback onAdjust;
  const _StockCard({required this.row, required this.onAdjust});

  @override
  Widget build(BuildContext context) {
    final r = row;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: qbCard(radius: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [Expanded(child: _ProductCell(row: r)), const SizedBox(width: 8), _StatusPill(r.status)]),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Available to sell', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.textSecondary)),
                    Text.rich(TextSpan(children: [
                      TextSpan(text: r.amount(r.available), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                      if (r.baseOf(r.available).isNotEmpty)
                        TextSpan(text: '  ${r.baseOf(r.available)}', style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                    ])),
                  ],
                ),
              ),
              OutlinedButton(onPressed: onAdjust, style: OutlinedButton.styleFrom(minimumSize: const Size(0, 40)), child: const Text('Adjust')),
            ],
          ),
          const SizedBox(height: 10),
          _StockBar(row: r, height: 8),
          const SizedBox(height: 6),
          Text('${r.amount(r.shelf)} on shelf${r.reserved > 0 ? ' · ${r.amount(r.reserved)} reserved' : ''} · reorder at ${r.amount(r.reorder)}',
              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
        ],
      ),
    );
  }
}

// ============================================================================
// Adjust stock panel (slides in from the right)
// ============================================================================

class _AdjustPanel extends StatefulWidget {
  final _StockRow row;
  final String initialReason;
  const _AdjustPanel({required this.row, required this.initialReason});

  /// Returns a confirmation message when stock was changed.
  static Future<String?> show(BuildContext context, {required _StockRow row, String initialReason = 'received'}) {
    return showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close',
      barrierColor: const Color(0x6B061E12),
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (ctx, _, _) => Align(
        alignment: Alignment.centerRight,
        child: _AdjustPanel(row: row, initialReason: initialReason),
      ),
      transitionBuilder: (ctx, anim, _, child) => SlideTransition(
        position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
        child: child,
      ),
    );
  }

  @override
  State<_AdjustPanel> createState() => _AdjustPanelState();
}

class _AdjustPanelState extends State<_AdjustPanel> {
  static const _reasons = [
    ('received', 'Stock received', 'Delivery from a supplier', Icons.add_rounded, AppColors.primaryLight, AppColors.primaryDeep, 1),
    ('returned', 'Returned to shelf', 'Inspected and sellable', Icons.undo_rounded, Color(0xFFE8ECFB), Color(0xFF3D55B8), 1),
    ('damaged', 'Damaged or expired', 'Removed and written off', Icons.delete_outline_rounded, AppColors.errorLight, AppColors.error, -1),
    ('correction', 'Count correction', 'Set to what you counted', Icons.fact_check_outlined, _lowBg, AppColors.accentInk, 0),
  ];

  late String _reason = widget.initialReason;
  final _qtyCtrl = TextEditingController(text: '10');
  final _noteCtrl = TextEditingController();
  final _orderCtrl = TextEditingController();
  bool _saving = false;
  String? _error;
  List<InventoryMovement>? _history;

  _StockRow get row => widget.row;

  /// Pools are entered in kg / L / pcs; pack rows in packs.
  String get _inputUnit => row.isPool ? (row.unit == 'g' ? 'kg' : row.unit == 'ml' ? 'L' : 'pcs') : 'packs';
  int get _scale => row.isPool && row.unit != 'pc' ? 1000 : 1;

  int? get _qtyBase {
    final v = double.tryParse(_qtyCtrl.text.trim().replaceAll(',', '.'));
    if (v == null || v < 0) return null;
    return (v * _scale).round();
  }

  int get _sign => _reasons.firstWhere((r) => r.$1 == _reason).$7;

  int? get _newShelf {
    final q = _qtyBase;
    if (q == null) return null;
    return _sign == 0 ? q : row.shelf + _sign * q;
  }

  @override
  void initState() {
    super.initState();
    if (_reason == 'correction') _qtyCtrl.text = _fmtInput(row.shelf);
    _loadHistory();
  }

  @override
  void dispose() {
    _qtyCtrl.dispose();
    _noteCtrl.dispose();
    _orderCtrl.dispose();
    super.dispose();
  }

  String _fmtInput(int base) {
    if (_scale == 1) return '$base';
    final v = base / _scale;
    return v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(3).replaceFirst(RegExp(r'0+$'), '');
  }

  Future<void> _loadHistory() async {
    final h = await SupabaseService().getInventoryMovements(
      variantId: row.isPool ? null : row.variant!.id,
      productId: row.isPool ? row.product.id : null,
      limit: 12,
    );
    if (mounted) setState(() => _history = h);
  }

  void _pickReason(String r) {
    setState(() {
      _reason = r;
      _error = null;
      _qtyCtrl.text = r == 'correction' ? _fmtInput(row.shelf) : (_scale == 1 ? '10' : '5');
    });
  }

  void _step(int dir) {
    final cur = double.tryParse(_qtyCtrl.text.trim()) ?? 0;
    final next = (cur + dir).clamp(0, 999999);
    setState(() => _qtyCtrl.text = next == next.roundToDouble() ? next.toStringAsFixed(0) : '$next');
  }

  Future<void> _save() async {
    final q = _qtyBase;
    final orderNumber = _orderCtrl.text.trim();
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (_reason == 'returned' && orderNumber.isNotEmpty) {
        final item = await SupabaseService().findReturnableOrderItem(
          orderNumber: orderNumber,
          variantId: row.isPool ? null : row.variant!.id,
          productId: row.product.id,
        );
        if (item == null) {
          setState(() {
            _saving = false;
            _error = 'No picked-up item of this product waiting for return on order $orderNumber.';
          });
          return;
        }
        await SupabaseService().adjustStock(
          type: 'returned',
          quantity: item.returnable,
          orderItemId: item.itemId,
          note: _noteCtrl.text.trim().isEmpty ? 'Returned and inspected' : _noteCtrl.text.trim(),
        );
        if (mounted) Navigator.pop(context, '${row.product.name}: ${item.returnable} × ${item.unit} from $orderNumber back in stock');
        return;
      }
      if (q == null) throw const InventoryException('INVALID_QUANTITY', 'Enter a valid quantity.');
      final res = await SupabaseService().adjustStock(
        type: _reason,
        quantity: q,
        variantId: row.isPool ? null : row.variant!.id,
        productId: row.isPool ? row.product.id : null,
        note: _noteCtrl.text.trim().isEmpty ? null : _noteCtrl.text.trim(),
      );
      final after = (res['on_shelf'] as num).toInt();
      if (mounted) {
        Navigator.pop(context, '${row.product.name}${row.isPool ? '' : ' ${row.packLabel}'}: ${row.amount(row.shelf)} → ${row.amount(after)} on shelf');
      }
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
    final width = MediaQuery.of(context).size.width;
    final newShelf = _newShelf;
    final returnByOrder = _reason == 'returned' && _orderCtrl.text.trim().isNotEmpty;
    final belowReserved = !returnByOrder && newShelf != null && newShelf < row.reserved;
    final noChange = !returnByOrder && (newShelf == null || newShelf == row.shelf);
    final canSave = !_saving && !belowReserved && !noChange;
    final delta = newShelf == null ? 0 : newShelf - row.shelf;

    return Material(
      color: Colors.white,
      elevation: 16,
      child: SizedBox(
        width: width < 520 ? width : 500,
        height: double.infinity,
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // header
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 16, 18),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 64, height: 64, child: QbProductImage(product: row.product, radius: 16, iconSize: 26)),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('ADJUST STOCK',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: AppColors.primaryDeep, letterSpacing: 0.6)),
                          const SizedBox(height: 2),
                          Text(row.product.name, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
                          const SizedBox(height: 4),
                          Text(row.isPool ? 'Shared stock · sold as ${row.soldAs}' : '${row.packLabel} pack · ${row.sku}',
                              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: AppColors.divider),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
                  children: [
                    // right now
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF7FAF8),
                        border: Border.all(color: AppColors.border),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(children: [
                            const Expanded(child: Text('Right now', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800))),
                            Text('${row.amount(row.shelf)} on shelf${row.baseOf(row.shelf).isEmpty ? '' : ' · ${row.baseOf(row.shelf)}'}',
                                style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                          ]),
                          const SizedBox(height: 12),
                          _StockBar(row: row, height: 12),
                          const SizedBox(height: 12),
                          Row(children: [
                            Expanded(child: _figure(AppColors.primary, 'Available to sell', row.amount(row.available), row.baseOf(row.available))),
                            Expanded(child: _figure(_reservedColor, 'Reserved for orders', row.amount(row.reserved), row.baseOf(row.reserved))),
                          ]),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),
                    const Text('What happened?', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 10),
                    GridView.count(
                      crossAxisCount: 2,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      childAspectRatio: 1.75,
                      children: [
                        for (final r in _reasons)
                          Semantics(
                            selected: _reason == r.$1,
                            button: true,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(14),
                              onTap: () => _pickReason(r.$1),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 150),
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: _reason == r.$1 ? AppColors.primaryTint : Colors.white,
                                  border: Border.all(color: _reason == r.$1 ? AppColors.primary : AppColors.border, width: _reason == r.$1 ? 2 : 1),
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Container(
                                      width: 30,
                                      height: 30,
                                      decoration: BoxDecoration(color: r.$5, borderRadius: BorderRadius.circular(9)),
                                      child: Icon(r.$4, size: 17, color: r.$6),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(r.$2, maxLines: 1, overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                                    Text(r.$3, maxLines: 1, overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 11, color: AppColors.textSecondary)),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (_reason == 'returned') ...[
                      const SizedBox(height: 16),
                      TextField(
                        controller: _orderCtrl,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(
                          labelText: 'Order number (optional)',
                          hintText: 'e.g. QB-482911',
                          helperText: 'For items from a cancelled or returned order: the whole returnable quantity is restocked once.',
                          helperMaxLines: 2,
                        ),
                      ),
                    ],
                    if (!returnByOrder) ...[
                      const SizedBox(height: 22),
                      Text(
                        _sign == 0 ? 'How much is on the shelf?' : (_sign > 0 ? 'How much are you adding?' : 'How much are you removing?'),
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(color: AppColors.surfaceMuted, borderRadius: BorderRadius.circular(14)),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _stepButton(Icons.remove_rounded, 'Decrease', () => _step(-1)),
                                SizedBox(
                                  width: 84,
                                  child: TextField(
                                    controller: _qtyCtrl,
                                    textAlign: TextAlign.center,
                                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                    onChanged: (_) => setState(() => _error = null),
                                    style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                                    decoration: const InputDecoration(
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      filled: false,
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                _stepButton(Icons.add_rounded, 'Increase', () => _step(1)),
                              ],
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(_inputUnit, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                                if (delta != 0)
                                  Text(
                                    '${delta > 0 ? '+' : '−'}${row.isPool ? StockUnits.base(delta.abs(), row.unit) : (row.baseOf(delta.abs()).isEmpty ? StockUnits.packs(delta.abs()) : row.baseOf(delta.abs()))} ${delta > 0 ? 'to shelf' : 'from shelf'}',
                                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: delta > 0 ? AppColors.primaryDeep : AppColors.error),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                      _preview(newShelf, belowReserved),
                    ],
                    const SizedBox(height: 18),
                    TextField(
                      controller: _noteCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(labelText: 'Note (optional)', hintText: 'Supplier invoice number, damage reason…'),
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(color: AppColors.errorLight, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppColors.errorBorder)),
                        child: Text(_error!, style: const TextStyle(color: AppColors.error, fontWeight: FontWeight.w600, fontSize: 13)),
                      ),
                    ],
                    const SizedBox(height: 24),
                    Row(children: [
                      const Expanded(child: Text('Stock history', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800))),
                      if (_history != null)
                        Text('Latest ${_history!.length}', style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                    ]),
                    const SizedBox(height: 10),
                    if (_history == null)
                      const Padding(padding: EdgeInsets.all(12), child: Center(child: CircularProgressIndicator(strokeWidth: 2)))
                    else if (_history!.isEmpty)
                      const Text('No stock movements recorded yet.', style: TextStyle(fontSize: 13, color: AppColors.textSecondary))
                    else
                      for (final h in _history!) _HistoryLine(movement: h, row: row),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.fromLTRB(24, 14, 24, 16),
                decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppColors.divider))),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(context),
                        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                        child: const Text('Cancel'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: ElevatedButton(
                        onPressed: canSave ? _save : null,
                        style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                        child: Text(_saving ? 'Saving…' : (returnByOrder ? 'Confirm return' : 'Save adjustment')),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _stepButton(IconData icon, String label, VoidCallback onTap) => Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(11),
        child: IconButton(tooltip: label, onPressed: onTap, icon: Icon(icon), constraints: const BoxConstraints(minWidth: 46, minHeight: 46)),
      );

  Widget _figure(Color c, String label, String value, String base) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(margin: const EdgeInsets.only(top: 4), width: 10, height: 10, decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(3))),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.textSecondary)),
                Text(value, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                if (base.isNotEmpty) Text(base, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
              ],
            ),
          ),
        ],
      );

  Widget _preview(int? newShelf, bool belowReserved) {
    if (newShelf == null) return const SizedBox.shrink();
    if (belowReserved) {
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: AppColors.errorLight, border: Border.all(color: AppColors.errorBorder), borderRadius: BorderRadius.circular(16)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.warning_amber_rounded, color: AppColors.error, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Can’t go below ${row.amount(row.reserved)} — reserved for placed orders. Cancel or fulfil those orders first, or remove a smaller amount.',
                style: const TextStyle(fontSize: 13, color: AppColors.error, fontWeight: FontWeight.w600, height: 1.35),
              ),
            ),
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: AppColors.primaryTint, border: Border.all(color: const Color(0xFFCDE8D4)), borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: _ba('ON SHELF NOW', row.amount(row.shelf), row.baseOf(row.shelf), AppColors.textSecondary, AppColors.textPrimary)),
              const Icon(Icons.arrow_forward_rounded, color: AppColors.primaryDeep),
              const SizedBox(width: 12),
              Expanded(child: _ba('AFTER SAVING', row.amount(newShelf), row.baseOf(newShelf), AppColors.primaryDeep, AppColors.primaryDeep)),
            ],
          ),
          const Divider(height: 20, color: Color(0xFFCDE8D4)),
          Text('Customers will be able to buy ${row.amount((newShelf - row.reserved).clamp(0, 1 << 31))}. Saved to stock history with your name and note.',
              style: const TextStyle(fontSize: 12, color: AppColors.textBody)),
        ],
      ),
    );
  }

  Widget _ba(String label, String value, String base, Color labelColor, Color valueColor) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: labelColor, letterSpacing: 0.4)),
          Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: valueColor)),
          if (base.isNotEmpty) Text(base, style: TextStyle(fontSize: 12, color: valueColor)),
        ],
      );
}

class _HistoryLine extends StatelessWidget {
  final InventoryMovement movement;
  final _StockRow row;
  const _HistoryLine({required this.movement, required this.row});

  static const _labels = {
    'opening_balance': ('Opening stock', AppColors.textMuted),
    'reserved': ('Reserved for an order', _reservedColor),
    're_reserved': ('Reserved again (cancel undone)', _reservedColor),
    'released': ('Reservation released', AppColors.primary),
    'fulfilled': ('Picked up by rider', AppColors.error),
    'awaiting_return': ('Cancelled after pickup — awaiting return', _lowColor),
    'received': ('Stock received', AppColors.primary),
    'returned': ('Returned to shelf', AppColors.primary),
    'damaged': ('Damaged or expired', AppColors.error),
    'correction': ('Count correction', _lowColor),
  };

  @override
  Widget build(BuildContext context) {
    final m = movement;
    final style = _labels[m.type] ?? (m.type, AppColors.textMuted);
    String amount(int n) => m.unit == 'pack' ? StockUnits.packs(n) : StockUnits.base(n, m.unit);
    final String change;
    if (m.type == 'reserved' || m.type == 're_reserved') {
      change = '−${amount(m.quantity)} available';
    } else if (m.type == 'released') {
      change = '+${amount(m.quantity)} available';
    } else if (m.type == 'awaiting_return') {
      change = '${amount(m.quantity)} out';
    } else if (m.shelfChange != 0) {
      change = '${m.shelfChange > 0 ? '+' : '−'}${amount(m.shelfChange.abs())} shelf';
    } else {
      change = amount(m.quantity);
    }
    final ref = [
      if (m.orderNumber != null) 'Order ${m.orderNumber}',
      m.actor,
      if (m.note != null && m.type != 'awaiting_return') m.note!,
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 4, right: 12, left: 2),
            width: 12,
            height: 12,
            decoration: BoxDecoration(
              color: style.$2,
              shape: BoxShape.circle,
              boxShadow: [BoxShadow(color: style.$2.withValues(alpha: 0.2), spreadRadius: 4)],
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(style.$1, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                Text('$ref · ${qbFriendlyDate(m.createdAt)}, ${qbTime(m.createdAt)}',
                    style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(change, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
        ],
      ),
    );
  }
}
