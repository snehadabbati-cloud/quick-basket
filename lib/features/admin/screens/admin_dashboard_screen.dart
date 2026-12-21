import 'dart:async';
import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/order_model.dart';
import '../../../models/inventory_models.dart';
import '../../../models/product_model.dart';
import '../../../services/mock_data_service.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import '../pages/admin_customers_page.dart';
import '../pages/admin_delivery_partners_page.dart';
import '../pages/admin_orders_board.dart';
import '../pages/admin_overview_page.dart';
import '../pages/admin_products_page.dart';
import '../pages/admin_reports_page.dart';
import '../pages/admin_reviews_page.dart';
import '../pages/admin_support_page.dart';
import '../pages/admin_settings_page.dart';
import '../widgets/admin_order_details_dialog.dart';
import '../widgets/assign_rider_dialog.dart';
import '../widgets/admin_orders_logic.dart';
import '../widgets/admin_sidebar.dart';
import '../widgets/admin_ui.dart';
import 'admin_categories_screen.dart';
import 'admin_inventory_screen.dart';
import 'admin_login_screen.dart';
import '../../../models/support_models.dart';

/// Dark Store Operations Command Center conforming to PRD Section 6
///
/// Admin shell: collapsible sidebar + top bar hosting every admin page.
/// Holds the shared live order state (realtime notifier + polling) and the
/// order status pipeline with undo.
class AdminDashboardScreen extends StatefulWidget {
  final Map<String, dynamic> managerData;
  final AdminSection initialSection;

  const AdminDashboardScreen({
    super.key,
    required this.managerData,
    this.initialSection = AdminSection.dashboard,
  });

  @override
  State<AdminDashboardScreen> createState() => _AdminDashboardScreenState();
}

class _AdminDashboardScreenState extends State<AdminDashboardScreen> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  late AdminSection _section = widget.initialSection;
  bool _collapsed = false;
  bool _storeOpen = true;

  List<OrderModel> _orders = [];
  bool _isLoading = true;
  Timer? _pollingTimer;
  String _search = '';
  final TextEditingController _searchController = TextEditingController();
  AdminOrderAction? _lastAction;
  final Map<String, String> _customerNames = {};
  int _supportUnread = 0;
  int _ticks = 0;

  /// Support tickets for the notification bell (staff queue).
  List<SupportTicket> _supportQueue = const [];
  Set<String>? _seenTicketIds;
  String? _supportFocus;
  bool _supportLoading = false;

  @override
  void initState() {
    super.initState();
    _fetchOrders();
    // 1. Subscribe to reactive order events (instant local updates)
    SupabaseService().ordersNotifier.addListener(_onOrdersNotifierChanged);
    // New tickets / messages arrive through Realtime.
    SupabaseService().supportNotifier.addListener(_refreshSupportUnread);
    // 2. Fallback polling for remote database syncing (1s for instant cross-tab order state)
    _pollingTimer = Timer.periodic(const Duration(milliseconds: 1000), (_) {
      if (_staffLoginReplaced()) return;
      _fetchOrders(silent: true);
      if (_ticks++ % 15 == 0) _refreshSupportUnread();
    });
  }

  /// Sidebar badge, notification bell and "new ticket" alerts.
  Future<void> _refreshSupportUnread() async {
    final svc = SupabaseService();
    if (!svc.supportAvailable || _supportLoading || _ended) return;
    _supportLoading = true;
    try {
      final list = await svc.getAdminSupportQueue();
      if (!mounted) return;
      final ids = list.map((t) => t.id).toSet();
      final fresh = _seenTicketIds == null
          ? const <SupportTicket>[]
          : list.where((t) => !_seenTicketIds!.contains(t.id) && t.raisedByRole != 'system').toList();
      setState(() {
        _supportQueue = list;
        _supportUnread = _needsAttention(list).length;
        _seenTicketIds = {...?_seenTicketIds, ...ids};
      });
      // Already on the Support page: the new ticket shows in the list there.
      if (_section == AdminSection.support) return;
      for (final t in fresh.take(3)) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          duration: const Duration(seconds: 8),
          // With an action, Flutter keeps the toast until tapped; close it by itself.
          persist: false,
          showCloseIcon: true,
          content: Text('New support ticket ${t.number} · ${SupportCategory.labelFor(t.category)}'
              '${t.raiserName != null ? ' from ${t.raiserName}' : ''}'),
          action: SnackBarAction(label: 'Open', onPressed: () => _openSupportTicket(t.id)),
        ));
      }
    } catch (_) {
      // Support not set up on the server yet, or not staff: no badge.
    } finally {
      _supportLoading = false;
    }
  }

  /// Tickets staff should look at: unread messages from the customer or
  /// rider, or a new ticket nobody has picked up yet (counted even when the
  /// ticket was raised from the same account, e.g. while testing).
  List<SupportTicket> _needsAttention(List<SupportTicket> list) => list
      .where((t) => t.unread > 0 || (t.status == 'open' && t.assignedName == null && t.raisedByRole != 'system'))
      .toList();

  void _openSupportTicket(String? ticketId) {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    setState(() {
      _supportFocus = ticketId;
      _section = AdminSection.support;
    });
  }

  /// The admin and rider apps share one Supabase login per browser tab. If
  /// another account signs in here (e.g. a rider in the Delivery Partner app),
  /// every database call would run as that account, so the admin session ends.
  bool _ended = false;
  bool _staffLoginReplaced() {
    final svc = SupabaseService();
    final staffId = widget.managerData['id'];
    if (_ended || !svc.isInitialized || staffId == null) return _ended;
    if (svc.currentUser?.id == staffId) return false;
    _ended = true;
    _pollingTimer?.cancel();
    if (mounted) {
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (_) => const AdminLoginScreen(
            notice: 'You were signed out of the admin panel because another account (for example a delivery '
                'partner) signed in in this browser tab. Sign in again. Tip: keep the Delivery Partner app in '
                'its own tab or an Incognito window.',
          ),
        ),
        (r) => false,
      );
    }
    return true;
  }

  @override
  void dispose() {
    SupabaseService().ordersNotifier.removeListener(_onOrdersNotifierChanged);
    SupabaseService().supportNotifier.removeListener(_refreshSupportUnread);
    _pollingTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onOrdersNotifierChanged() {
    if (mounted) {
      setState(() {
        _orders = List.from(SupabaseService().localOrders);
        _isLoading = false;
      });
    }
  }

  Future<void> _fetchOrders({bool silent = false}) async {
    if (!silent && mounted) setState(() => _isLoading = true);
    final orders = await SupabaseService().getAllStoreOrders();
    if (mounted) {
      setState(() {
        _orders = orders;
        _isLoading = false;
      });
      _resolveCustomerNames(orders);
    }
  }

  Future<void> _resolveCustomerNames(List<OrderModel> orders) async {
    final ids = orders.map((o) => o.userId).toSet().where((id) => !_customerNames.containsKey(id)).toList();
    for (final id in ids) {
      _customerNames[id] = _fallbackName(id);
      if (id.isEmpty || id.startsWith('00000000')) continue;
      try {
        final profile = await SupabaseService().getProfile(id);
        final name = profile?['full_name'] as String?;
        if (name != null && name.trim().isNotEmpty && mounted) {
          setState(() => _customerNames[id] = name.trim());
        }
      } catch (_) {}
    }
  }

  String _fallbackName(String userId) {
    if (userId.isEmpty || userId.startsWith('00000000') || userId == 'guest-user') return 'Guest customer';
    final clean = userId.replaceAll('-', '');
    return 'Customer ${clean.substring(0, clean.length < 4 ? clean.length : 4).toUpperCase()}';
  }

  String _customerName(OrderModel o) => _customerNames[o.userId] ?? _fallbackName(o.userId);

  // ---------------------------------------------------------------------------
  // Order pipeline
  // ---------------------------------------------------------------------------

  Future<void> _setStatus(
    OrderModel order,
    OrderStatus to, {
    String? reason,
    String? cancelledBy,
  }) async {
    final from = order.status;
    final isCancel = to == OrderStatus.cancelled;
    final by = isCancel ? (cancelledBy ?? 'store') : null;
    final cancelReason = isCancel ? (reason ?? 'Cancelled by store') : null;
    // A free replacement had nothing paid, so nothing to refund.
    final refundStatus = isCancel ? (order.isCod || order.isFreeOfCharge ? 'none' : 'initiated') : null;
    final paymentStatus = isCancel && !order.isFreeOfCharge ? (order.isCod ? 'pending' : 'refunded') : null;

    final accepted = await SupabaseService().updateOrderStatus(
      order.id,
      to,
      cancellationReason: cancelReason,
      cancelledBy: by,
      refundStatus: refundStatus,
      paymentStatus: paymentStatus,
    );
    // Stock is reserved / released / deducted by the database with the status.
    if (!mounted) return;
    if (!accepted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(SupabaseService().lastOrderStatusError ?? 'Could not update ${order.orderNumber}'),
      ));
      return;
    }
    setState(() {
      _lastAction = AdminOrderAction(
        orderId: order.id,
        orderNumber: order.orderNumber,
        customer: _customerName(order),
        from: from,
        to: to,
      );
    });
    _fetchOrders(silent: true);
  }

  /// Primary action on an order card. The store accepts and packs; then it
  /// assigns a rider, and the rider's app drives pickup and OTP delivery.
  Future<void> _advanceOrder(OrderModel order) async {
    switch (OrderFlow.step(order)) {
      case AdminStep.accept:
        await _setStatus(order, OrderStatus.confirmed);
      case AdminStep.startPacking:
        await _setStatus(order, OrderStatus.packing);
      case AdminStep.assignRider:
      case AdminStep.resolveIssue:
        final assigned = await AssignRiderDialog.show(context, order: order);
        if (assigned == true && mounted) {
          setState(() => _lastAction = null); // assignment isn't a status undo
          _fetchOrders(silent: true);
        }
      case AdminStep.trackRider:
      case AdminStep.none:
        _openOrderDetails(order);
    }
  }

  Future<void> _rejectOrder(OrderModel order) => _setStatus(
    order,
    OrderStatus.cancelled,
    reason: 'Cancelled by store',
    cancelledBy: 'store',
  );

  Future<void> _undoLastAction() async {
    final action = _lastAction;
    if (action == null) return;
    final accepted = await SupabaseService().updateOrderStatus(action.orderId, action.from);
    if (!mounted) return;
    if (!accepted) {
      setState(() => _lastAction = null);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Can\'t undo — ${SupabaseService().lastOrderStatusError ?? 'the order could not be restored'}'),
      ));
      return;
    }
    setState(() => _lastAction = null);
    _fetchOrders(silent: true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Undone — ${action.orderNumber} is back in ${OrderFlow.stageTitle(action.from)}')),
    );
  }

  void _openOrderDetails(OrderModel order) {
    AdminOrderDetailsDialog.show(context, order: order, onOrderUpdated: () => _fetchOrders(silent: true));
  }

  /// Quick restock from the overview: records 20 packs received (for a shared
  /// pool, 20 of this pack size in weight/volume) through adjust_stock.
  Future<void> _restock(ProductModel product, ProductVariant variant) async {
    String message;
    try {
      if (product.isSharedStock) {
        await SupabaseService().adjustStock(
          type: 'received',
          quantity: 20 * variant.packSize,
          productId: product.id,
          note: 'Quick restock from overview',
        );
        message = 'Restocked ${product.name} (+${StockUnits.base(20 * variant.packSize, product.stockBaseUnit ?? variant.baseUnit)})';
      } else {
        await SupabaseService().adjustStock(
          type: 'received',
          quantity: 20,
          variantId: variant.id,
          note: 'Quick restock from overview',
        );
        message = 'Restocked ${product.name} ${variant.unit} (+20 packs)';
      }
      await SupabaseService().getProducts();
    } catch (e) {
      message = e.toString().replaceAll('Exception: ', '');
    }
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  // ---------------------------------------------------------------------------

  int get _newOrders => _orders.where((o) => o.status == OrderStatus.placed).length;

  int get _lowStock => MockDataService.products
      .expand((p) => p.variants)
      .where((v) => v.stockQuantity <= v.reorderLevel)
      .length;

  void _select(AdminSection s) {
    if (s == AdminSection.support) {
      _supportFocus = null;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    }
    setState(() => _section = s);
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) Navigator.pop(context);
  }

  Future<void> _logout() async {
    await SupabaseService().signOut();
    if (mounted) {
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const AdminLoginScreen()));
    }
  }

  void _openCustomerApp() => Navigator.pushReplacementNamed(context, '/');

  AdminSidebar _sidebar({required bool collapsible}) {
    return AdminSidebar(
      selected: _section,
      onSelect: _select,
      collapsed: collapsible && _collapsed,
      onToggleCollapse: collapsible ? () => setState(() => _collapsed = !_collapsed) : null,
      newOrders: _newOrders,
      lowStock: _lowStock,
      supportUnread: _supportUnread,
      managerName: (widget.managerData['name'] as String?) ?? 'Store Manager',
      managerEmail: (widget.managerData['email'] as String?) ?? 'manager@quickbasket.com',
      storeOpen: _storeOpen,
      onLogout: _logout,
      onOpenCustomerApp: _openCustomerApp,
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = Responsive.width(context) >= 900;

    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: AppColors.adminBackground,
      drawer: wide ? null : Drawer(width: 260, child: _sidebar(collapsible: false)),
      body: Row(
        children: [
          if (wide) _sidebar(collapsible: true),
          Expanded(
            child: Column(
              children: [
                _buildTopBar(wide),
                Expanded(child: _buildPage()),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar(bool wide) {
    final name = (widget.managerData['name'] as String?) ?? 'Store Manager';
    final initials = name.split(' ').where((s) => s.isNotEmpty).take(2).map((s) => s[0].toUpperCase()).join();
    final compact = Responsive.width(context) < 640;

    return Container(
      height: 68,
      padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 32),
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(bottom: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        children: [
          if (!wide) ...[
            IconButton(
              tooltip: 'Open menu',
              onPressed: () => _scaffoldKey.currentState?.openDrawer(),
              icon: const Icon(Icons.menu_rounded),
            ),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: SizedBox(
                  height: 42,
                  child: AdminSearchField(
                    controller: _searchController,
                    hint: compact ? 'Search orders…' : 'Search orders by #, customer, item or address…',
                    onChanged: (v) {
                      setState(() {
                        _search = v;
                        if (v.isNotEmpty && _section != AdminSection.orders) _section = AdminSection.orders;
                      });
                    },
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          if (!compact)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(color: AppColors.primaryLight, borderRadius: BorderRadius.circular(999)),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: AppColors.primary,
                      shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: AppColors.primary.withValues(alpha: 0.18), spreadRadius: 4)],
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text('Live · Realtime sync on',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.primaryDeep)),
                ],
              ),
            ),
          const SizedBox(width: 8),
          IconButton.outlined(
            tooltip: 'Refresh orders',
            onPressed: () => _fetchOrders(),
            style: IconButton.styleFrom(side: const BorderSide(color: AppColors.border)),
            icon: const Icon(Icons.refresh_rounded, size: 20),
          ),
          const SizedBox(width: 8),
          _notificationBell(),
          if (!compact) ...[
            const SizedBox(width: 14),
            Container(
              width: 38,
              height: 38,
              decoration: const BoxDecoration(color: AppColors.accent, shape: BoxShape.circle),
              alignment: Alignment.center,
              child: Text(initials.isEmpty ? 'SM' : initials,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: AppColors.primaryDark)),
            ),
            const SizedBox(width: 10),
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                const Text('Nizampet, 500090 (Telangana)', style: TextStyle(fontSize: 11, color: AppColors.textSecondary)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// Bell: new orders and support tickets waiting for a reply.
  Widget _notificationBell() {
    final waiting = _needsAttention(_supportQueue)
      ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
    final count = _newOrders + waiting.length;
    return PopupMenuButton<String>(
      key: const Key('admin-notifications'),
      tooltip: 'Notifications',
      offset: const Offset(0, 46),
      constraints: const BoxConstraints(minWidth: 320, maxWidth: 360),
      onSelected: (v) {
        if (v == 'orders') {
          _select(AdminSection.orders);
        } else if (v == 'support') {
          _openSupportTicket(null);
        } else {
          _openSupportTicket(v);
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(
          enabled: false,
          height: 36,
          child: Text('Notifications', style: TextStyle(fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
        ),
        if (_newOrders > 0)
          PopupMenuItem(
            value: 'orders',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(
                  backgroundColor: AppColors.primaryLight, child: Icon(Icons.receipt_long_outlined, color: AppColors.primary)),
              title: Text('$_newOrders new ${_newOrders == 1 ? 'order' : 'orders'}',
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: const Text('Waiting to be accepted'),
            ),
          ),
        for (final t in waiting.take(6))
          PopupMenuItem(
            value: t.id,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(
                  backgroundColor: AppColors.infoLight, child: Icon(Icons.support_agent_rounded, color: AppColors.info)),
              title: Text('${t.number} · ${SupportCategory.labelFor(t.category)}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(
                '${t.raiserName ?? 'Customer'}: ${t.lastMessage ?? ''}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Text(t.unread > 0 ? '${t.unread}' : 'New',
                  style: const TextStyle(color: AppColors.primary, fontWeight: FontWeight.w800)),
            ),
          ),
        if (count == 0)
          const PopupMenuItem(enabled: false, child: Text("You're all caught up.")),
        if (waiting.length > 6) const PopupMenuItem(value: 'support', child: Text('See all support tickets')),
      ],
      child: Badge(
        isLabelVisible: count > 0,
        label: Text('$count'),
        backgroundColor: const Color(0xFFE5484D),
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: AppColors.border)),
          child: const Icon(Icons.notifications_none_rounded, size: 20),
        ),
      ),
    );
  }

  Widget _buildPage() {
    switch (_section) {
      case AdminSection.dashboard:
        return AdminOverviewPage(
          orders: _orders,
          customerName: _customerName,
          onAdvance: _advanceOrder,
          onOpenSection: _select,
          onRestock: _restock,
        );
      case AdminSection.orders:
        return AdminOrdersBoard(
          orders: _orders,
          isLoading: _isLoading,
          search: _search,
          customerName: _customerName,
          lastAction: _lastAction,
          onAdvance: _advanceOrder,
          onReject: _rejectOrder,
          onUndo: _undoLastAction,
          onDismiss: () => setState(() => _lastAction = null),
          onOpenDetails: _openOrderDetails,
          onClearSearch: () {
            _searchController.clear();
            setState(() => _search = '');
          },
        );
      case AdminSection.reports:
        return AdminReportsPage(orders: _orders);
      case AdminSection.products:
        return const AdminProductsPage();
      case AdminSection.categories:
        return const AdminCategoriesScreen(embedded: true);
      case AdminSection.inventory:
        return const AdminInventoryScreen();
      case AdminSection.customers:
        return AdminCustomersPage(
          orders: _orders,
          customerName: _customerName,
          onViewOrders: (query) {
            _searchController.text = query;
            setState(() {
              _search = query;
              _section = AdminSection.orders;
            });
          },
        );
      case AdminSection.deliveryPartners:
        return AdminDeliveryPartnersPage(
          orders: _orders,
          onOpenOrder: _openOrderDetails,
        );
      case AdminSection.reviews:
        return const AdminReviewsPage();
      case AdminSection.support:
        return AdminSupportPage(
          key: ValueKey('support-${_supportFocus ?? ''}'),
          initialTicketId: _supportFocus,
          staffName: widget.managerData['name'] as String?,
          onOpenOrder: (orderId) {
            final match = _orders.where((o) => o.id == orderId).toList();
            if (match.isNotEmpty) {
              _openOrderDetails(match.first);
            } else {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('That order is not in the current order list.')));
            }
          },
          onUnreadChanged: (n) {
            // Reading or replying changes what needs attention: recount.
            _refreshSupportUnread();
          },
        );
      case AdminSection.settings:
        return AdminSettingsPage(
          managerData: widget.managerData,
          storeOpen: _storeOpen,
          onStoreOpenChanged: (v) => setState(() => _storeOpen = v),
        );
    }
  }
}
