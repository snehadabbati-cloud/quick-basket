import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/config/delivery_config.dart';
import '../../../models/delivery_partner_model.dart';
import '../../../models/order_model.dart';
import '../../../models/review_models.dart';
import '../../../models/tip_models.dart';
import '../../../services/supabase_service.dart';
import '../data/test_rider_fixtures.dart';

/// Thrown for user-facing rider login / action failures.
class RiderException implements Exception {
  final String message;
  const RiderException(this.message);
  @override
  String toString() => message;
}

/// Result of [RiderSession.requestOtp].
class RiderOtpRequest {
  final DeliveryPartnerModel rider;
  final String phoneE164;
  /// True for debug-only test riders: no SMS is sent, use [DeliveryConfig.debugTestRiderOtp].
  final bool usesTestCode;
  const RiderOtpRequest({required this.rider, required this.phoneE164, required this.usesTestCode});
}

class EarningsBucket {
  final String label;
  final double amount;
  const EarningsBucket(this.label, this.amount);
}

class EarningsSummary {
  final String title;
  final List<OrderModel> deliveries;
  final List<EarningsBucket> buckets;
  final int highlightIndex;
  /// Tips customers paid after delivery in this period (from the server's
  /// earnings ledger; checkout tips are already on the orders).
  final List<EarningsLedgerEntry> afterDeliveryTips;

  const EarningsSummary({
    required this.title,
    required this.deliveries,
    required this.buckets,
    required this.highlightIndex,
    this.afterDeliveryTips = const [],
  });

  int get count => deliveries.length;
  double get deliveryPay => count * DeliveryConfig.defaultPerDeliveryEarning;
  double get checkoutTips => deliveries.fold(0.0, (s, o) => s + o.tipAmount);
  double get tipsAfterDelivery => afterDeliveryTips.fold(0.0, (s, e) => s + e.amount);
  double get tips => checkoutTips + tipsAfterDelivery;

  /// Test Mode / simulated tips included in [tips] (not real money).
  double get testTips => afterDeliveryTips.where((e) => !e.isRealMoney).fold(0.0, (s, e) => s + e.amount);
  double get total => deliveryPay + tips;
}

class RiderPerformance {
  final double rating;

  /// False until customers have rated the rider at least once.
  final bool hasRating;
  final int lifetimeDeliveries;
  final double? acceptanceRate;
  final double? onTimeRate;
  final double? completionRate;
  const RiderPerformance({
    required this.rating,
    this.hasRating = true,
    required this.lifetimeDeliveries,
    this.acceptanceRate,
    this.onTimeRate,
    this.completionRate,
  });

  String get ratingLabel => hasRating ? rating.toStringAsFixed(1) : 'New';
}

/// One entry in the rider's notification feed (derived from real order events).
class RiderNotification {
  final String title;
  final String body;
  final DateTime time;
  final String kind; // 'request' | 'delivered' | 'cancelled' | 'cash' | 'tip' | 'rating' | 'support' | 'chat'
  final String? orderId;
  const RiderNotification(this.title, this.body, this.time, this.kind, {this.orderId});
}

enum RiderPeriod { day, week, month }

/// Single source of truth for the Delivery Partner app.
///
/// - Login (Supabase phone OTP, matched to a registered delivery partner)
/// - Session restore / logout
/// - Live sync with Admin & Customer (ordersNotifier + 1s polling of shared
///   storage / DB — the same mechanism the Admin and Customer screens use)
/// - Delivery actions delegated to [SupabaseService]
/// - Derived earnings, performance, online time and notifications
class RiderSession extends ChangeNotifier {
  RiderSession._();
  static final RiderSession instance = RiderSession._();
  factory RiderSession() => instance;

  static const String sessionKey = 'active_rider_id';
  static Duration pollInterval = const Duration(seconds: 1);

  /// Injectable clock for tests.
  DateTime Function() clock = DateTime.now;

  DeliveryPartnerModel? _rider;
  DeliveryPartnerModel? get rider => _rider;
  bool get isLoggedIn => _rider != null;

  List<OrderModel> _orders = const [];
  List<OrderModel> get orders => _orders;

  int _rejections = 0;
  Duration _onlineToday = Duration.zero;
  DateTime? _onlineSince;
  DateTime? _notificationsReadAt;
  final Map<String, DateTime> _firstSeen = {};
  DateTime? _orphanSince;
  static Duration orphanGrace = const Duration(seconds: 4);

  RiderOtpRequest? _pendingLogin;

  /// The Supabase login this rider session runs as (online only).
  String? _authUserId;

  /// Why the rider was signed out automatically; shown once on the login screen.
  String? signedOutReason;

  Timer? _poll;
  int _syncUsers = 0;
  bool _refreshing = false;
  String _signature = '';

  // Tips and ratings for the notification feed (fetched every 15 s, not every poll).
  static Duration extrasInterval = const Duration(seconds: 15);
  DateTime? _extrasFetchedAt;
  List<RiderNotification> _tipNotes = const [];
  List<RiderNotification> _ratingNotes = const [];
  List<RiderNotification> _supportNotes = const [];

  /// Tips paid after delivery (server ledger), for the earnings totals.
  List<EarningsLedgerEntry> _afterDeliveryTips = const [];

  /// Unread replies from the support team (Profile → Help & support).
  final ValueNotifier<int> supportUnread = ValueNotifier<int>(0);

  /// Unread customer chat messages on active deliveries (Phase 4).
  final ValueNotifier<int> chatUnread = ValueNotifier<int>(0);
  List<RiderNotification> _chatNotes = const [];

  SupabaseService get _svc => SupabaseService();

  /// Built-in test riders (fictional numbers, fixed OTP, no SMS) are allowed in
  /// debug builds, or in a build run with --dart-define=ENABLE_TEST_RIDERS=true.
  /// They are OFF in release builds by default. When Supabase is connected,
  /// riders always sign in with real phone OTP (test numbers are configured
  /// under Supabase Auth > Phone > Test OTPs), so the database knows who they are.
  static const bool _testRidersFlag = bool.fromEnvironment('ENABLE_TEST_RIDERS', defaultValue: false);
  static bool get testRidersEnabled => kDebugMode || _testRidersFlag;

  static bool isTestRider(DeliveryPartnerModel r) =>
      TestRiderFixtures.defaultTestRiders.any((t) => t.id == r.id);

  static String _digits10(String s) {
    final d = s.replaceAll(RegExp(r'\D'), '');
    return d.length > 10 ? d.substring(d.length - 10) : d;
  }

  // ---------------------------------------------------------------------------
  // AUTH
  // ---------------------------------------------------------------------------

  /// Step 1: validate the number belongs to a registered partner and send OTP.
  Future<RiderOtpRequest> requestOtp(String rawPhone) async {
    final digits = rawPhone.replaceAll(RegExp(r'\D'), '');
    if (digits.length != 10) {
      throw const RiderException('Enter a valid 10-digit mobile number.');
    }
    final e164 = '+91$digits';
    DeliveryPartnerModel? rider;
    if (_svc.isInitialized) {
      // Online: ask the database only whether the number is registered (the
      // riders table itself is private until the rider has signed in).
      try {
        final found = await _svc.riderLookup(digits);
        if (found.registered) {
          rider = DeliveryPartnerModel(
            id: '',
            name: found.firstName ?? 'Partner',
            phone: e164,
            vehicleNumber: '',
          );
        }
      } catch (_) {
        throw const RiderException('Couldn\'t reach the server. Check your connection and try again.');
      }
    } else {
      rider = await _svc.findDeliveryPartnerByPhone(digits);
    }
    if (rider == null) {
      throw const RiderException('This number isn\'t registered as a Quick Basket delivery partner. Ask your store manager to add you.');
    }
    if (isTestRider(rider) && !testRidersEnabled) {
      // Fixture numbers are fictional; never send them a real SMS.
      throw const RiderException('This is a built-in test rider, available only in debug builds or with ENABLE_TEST_RIDERS=true.');
    }
    // The fixed test OTP only works offline; online, Supabase verifies the code.
    final useTestCode = testRidersEnabled && isTestRider(rider) && !_svc.isInitialized;
    if (!useTestCode) {
      try {
        await _svc.sendOtp(phoneNumber: e164);
      } catch (e) {
        throw RiderException('Couldn\'t send OTP: ${e.toString().replaceFirst('Exception: ', '')}');
      }
    }
    _pendingLogin = RiderOtpRequest(rider: rider, phoneE164: e164, usesTestCode: useTestCode);
    return _pendingLogin!;
  }

  /// Step 2: verify the OTP and start the session.
  Future<DeliveryPartnerModel> verifyOtp(String code) async {
    final pending = _pendingLogin;
    if (pending == null) throw const RiderException('Session expired. Please request a new OTP.');
    final token = code.trim();
    if (token.length != 6) throw const RiderException('Enter the 6-digit OTP.');

    var rider = pending.rider;
    if (pending.usesTestCode) {
      if (token != DeliveryConfig.debugTestRiderOtp) throw const RiderException('Incorrect OTP. Please try again.');
    } else if (_svc.isInitialized) {
      try {
        final res = await _svc.verifyOtp(phoneNumber: pending.phoneE164, token: token);
        final user = res?.user ?? _svc.currentUser;
        if (user == null) throw const RiderException('Invalid or expired OTP. Please try again.');
      } on RiderException {
        rethrow;
      } catch (_) {
        throw const RiderException('Invalid or expired OTP. Please try again.');
      }
      // The database links this verified login to the partner record.
      try {
        rider = await _svc.linkRiderAccount();
      } catch (e) {
        try {
          await _svc.signOut();
        } catch (_) {}
        throw RiderException(e.toString());
      }
    }
    // (Supabase not configured → offline dev mode, same as the customer app.)

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(sessionKey, rider.id);
    _pendingLogin = null;
    _authUserId = _svc.isInitialized ? _svc.currentUser?.id : null;
    signedOutReason = null;
    _rider = rider;
    await refresh(force: true);
    return _rider!;
  }

  /// Restores a saved session. Real partners also need a live Supabase auth
  /// session for the same phone number.
  Future<bool> restore() async {
    final prefs = await SharedPreferences.getInstance();
    final savedId = prefs.getString(sessionKey);
    if (savedId == null) return false;
    if (_svc.isInitialized) {
      // Online: a rider session is only valid with a live Supabase login that
      // is linked to this partner record.
      if (_svc.currentUser == null) {
        await prefs.remove(sessionKey);
        return false;
      }
      try {
        final linked = await _svc.linkRiderAccount();
        if (linked.id != savedId) await prefs.setString(sessionKey, linked.id);
        _authUserId = _svc.currentUser?.id;
        _rider = linked;
        await refresh(force: true);
        return true;
      } catch (_) {
        await prefs.remove(sessionKey);
        return false;
      }
    }
    final riders = await _svc.getDeliveryPartners();
    final match = riders.where((r) => r.id == savedId).toList();
    if (match.isEmpty) {
      await prefs.remove(sessionKey);
      return false;
    }
    final r = match.first;
    if (_svc.isInitialized && !(testRidersEnabled && isTestRider(r))) {
      final user = _svc.currentUser;
      if (user == null || _digits10(user.phone ?? '') != _digits10(r.phone)) {
        await prefs.remove(sessionKey);
        return false;
      }
    }
    _rider = r;
    await refresh(force: true);
    return true;
  }

  /// Logs out. Returns an error message if logging out isn't allowed right now.
  Future<String?> logout() async {
    final r = _rider;
    if (r == null) return null;
    if (activeOrder != null || pendingRequest != null) {
      return 'Finish or report your current delivery before logging out.';
    }
    if (!r.isOffline) await setOnline(false);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(sessionKey);
    try {
      await _svc.signOut();
    } catch (_) {}
    _rider = null;
    _authUserId = null;
    _orders = const [];
    _signature = '';
    notifyListeners();
    return null;
  }

  /// Online, every rider action runs as the signed-in Supabase user. The admin
  /// panel and the rider app share that login within a browser tab, so if the
  /// store manager (or anyone else) signs in, or the login expires, the database
  /// no longer sees this rider. End the rider session instead of failing every
  /// action (e.g. "Sign in as the delivery partner for this order").
  bool get loginReplaced =>
      _svc.isInitialized && _rider != null && _authUserId != null && _svc.currentUser?.id != _authUserId;

  Future<bool> _endIfLoginReplaced() async {
    if (!loginReplaced) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(sessionKey);
    // Not signOut(): the current login belongs to someone else (e.g. the admin).
    signedOutReason = _svc.currentUser == null
        ? 'Your login expired. Please log in again.'
        : 'You were logged out because another account (for example the store admin) signed in in this '
            'browser tab. Log in again. Tip: keep the admin panel in its own tab or an Incognito window.';
    _rider = null;
    _authUserId = null;
    _orders = const [];
    _signature = '';
    notifyListeners();
    return true;
  }

  // ---------------------------------------------------------------------------
  // LIVE SYNC
  // ---------------------------------------------------------------------------

  /// Screens call [startSync] in initState and [stopSync] in dispose.
  void startSync() {
    _syncUsers++;
    if (_syncUsers == 1) {
      _svc.ordersNotifier.addListener(_onExternalChange);
      _svc.ridersNotifier.addListener(_onExternalChange);
      _svc.orderChatNotifier.addListener(_onChatChange);
      _poll = Timer.periodic(pollInterval, (_) => refresh());
    }
  }

  void stopSync() {
    if (_syncUsers == 0) return;
    _syncUsers--;
    if (_syncUsers == 0) {
      _poll?.cancel();
      _poll = null;
      _svc.ordersNotifier.removeListener(_onExternalChange);
      _svc.ridersNotifier.removeListener(_onExternalChange);
      _svc.orderChatNotifier.removeListener(_onChatChange);
    }
  }

  void _onExternalChange() => refresh();

  /// A chat message arrived (Realtime): update badges and notifications now.
  Future<void> _onChatChange() async {
    if (_rider == null) return;
    final before = chatUnread.value;
    await _refreshChat();
    if (chatUnread.value != before) notifyListeners();
  }

  Future<void> _refreshChat() async {
    if (!_svc.supportAvailable) return;
    try {
      final list = await _svc.getMyOrderChatUnread();
      _chatNotes = [
        for (final u in list)
          RiderNotification(
            'Customer message${u.unread > 1 ? 's (${u.unread})' : ''} · ${u.orderNumber ?? 'Order'}',
            u.lastMessage ?? 'New message',
            u.lastAt,
            'chat',
            orderId: u.orderId,
          ),
      ];
      chatUnread.value = list.fold<int>(0, (n, u) => n + u.unread);
    } catch (_) {}
  }

  /// Pulls the latest rider + orders. Notifies only when something changed.
  Future<void> refresh({bool force = false}) async {
    final current = _rider;
    if (current == null || (_refreshing && !force)) return;
    if (await _endIfLoginReplaced()) return;
    _refreshing = true;
    try {
      final riders = await _svc.getDeliveryPartners();
      final fresh = riders.where((r) => r.id == current.id).toList();
      var rider = fresh.isNotEmpty ? fresh.first : current;
      final orders = await _svc.getRiderOrders(rider.id);
      _rejections = await _svc.getRiderRejectionCount(rider.id);
      await _loadLocalStats(rider.id);

      // Free the rider if their active order was ended elsewhere (cancelled by
      // customer/store, or delivered on another device).
      if (rider.activeOrderId != null) {
        final active = rider.activeOrderId!;
        bool isActive(OrderModel o) => o.id == active || o.orderNumber == active || o.orderNumber == '#$active';
        final ended = orders.where((o) =>
            isActive(o) && (o.status == OrderStatus.cancelled || o.status == OrderStatus.delivered));
        // Also self-heal a rider stuck "busy" with an order that is no longer
        // assigned to them (e.g. reassigned, or an assignment that never synced).
        // Only after it stays missing for a few seconds, so a fresh assignment
        // that hasn't synced to this tab yet isn't released by mistake.
        final missing = !orders.any(isActive);
        if (!missing) {
          _orphanSince = null;
        } else {
          _orphanSince ??= clock();
        }
        final orphaned = missing && clock().difference(_orphanSince!) >= orphanGrace;
        if (ended.isNotEmpty || orphaned) {
          _orphanSince = null;
          await _svc.releaseRider(rider.id,
              note: ended.isNotEmpty ? 'active order ${ended.first.orderNumber} ended' : 'active order $active is not assigned to this rider');
          final again = (await _svc.getDeliveryPartners()).where((r) => r.id == rider.id);
          if (again.isNotEmpty) rider = again.first;
        }
      }

      if (_rider?.id != current.id) return; // logged out meanwhile
      await _refreshExtras(rider.id, force: force);
      final sig = '${_signatureOf(rider, orders)}|t${_tipNotes.length}:${_afterDeliveryTips.length}|r${_ratingNotes.length}|s${supportUnread.value}|c${chatUnread.value}';
      _rider = rider;
      _orders = orders;
      if (force || sig != _signature) {
        _signature = sig;
        notifyListeners();
      }
    } finally {
      _refreshing = false;
    }
  }

  String _signatureOf(DeliveryPartnerModel r, List<OrderModel> orders) {
    final b = StringBuffer('${r.status.value}|${r.activeOrderId}|${r.totalDeliveries}|${r.rating}|$_rejections|${_onlineSince != null}|');
    for (final o in orders) {
      b.write('${o.id}:${o.status.value}:${o.deliveryStage}:${o.otpAttempts}:${o.items.length};');
    }
    return b.toString();
  }

  // ---------------------------------------------------------------------------
  // DERIVED STATE
  // ---------------------------------------------------------------------------

  static bool _terminal(OrderModel o) => o.status == OrderStatus.delivered || o.status == OrderStatus.cancelled;

  /// A delivery request awaiting accept / decline.
  OrderModel? get pendingRequest {
    for (final o in _orders) {
      if (!_terminal(o) && (o.deliveryStage ?? 'assigned') == 'assigned') return o;
    }
    return null;
  }

  /// The accepted delivery currently in progress.
  OrderModel? get activeOrder {
    for (final o in _orders) {
      if (!_terminal(o) && (o.deliveryStage ?? 'assigned') != 'assigned') return o;
    }
    return null;
  }

  List<OrderModel> get activeDeliveries => [?pendingRequest, ?activeOrder];
  List<OrderModel> get completedDeliveries => _orders.where((o) => o.status == OrderStatus.delivered).toList()
    ..sort((a, b) => _doneAt(b).compareTo(_doneAt(a)));
  List<OrderModel> get cancelledDeliveries => _orders.where((o) => o.status == OrderStatus.cancelled).toList();

  OrderModel? orderById(String id) {
    for (final o in _orders) {
      if (o.id == id) return o;
    }
    return null;
  }

  static DateTime _doneAt(OrderModel o) => o.deliveredAt ?? o.createdAt;

  static double earningFor(OrderModel o) =>
      o.status == OrderStatus.delivered ? DeliveryConfig.defaultPerDeliveryEarning + o.tipAmount : 0;

  /// When the current request auto-declines (gives the rider a full window
  /// from the moment they first see it, even if it was assigned earlier).
  DateTime requestDeadline(OrderModel o) {
    final seen = _firstSeen.putIfAbsent(o.id, clock);
    final fromAssign = (o.assignedAt ?? seen).add(DeliveryConfig.requestResponseWindow);
    final fromSeen = seen.add(DeliveryConfig.requestResponseWindow);
    return fromAssign.isAfter(fromSeen) ? fromAssign : fromSeen;
  }

  bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

  List<OrderModel> get todaysDeliveries {
    final now = clock();
    return completedDeliveries.where((o) => _sameDay(_doneAt(o), now)).toList();
  }

  EarningsSummary earnings(RiderPeriod period) {
    final now = clock();
    final done = completedDeliveries;
    switch (period) {
      case RiderPeriod.day:
        const labels = ['6a', '8a', '10a', '12p', '2p', '4p', '6p', '8p'];
        final list = done.where((o) => _sameDay(_doneAt(o), now)).toList();
        final tips = _afterDeliveryTips.where((e) => _sameDay(e.createdAt, now)).toList();
        final amounts = List<double>.filled(labels.length, 0);
        for (final o in list) {
          final slot = ((_doneAt(o).hour - 6) ~/ 2).clamp(0, labels.length - 1);
          amounts[slot] += earningFor(o);
        }
        for (final e in tips) {
          amounts[((e.createdAt.hour - 6) ~/ 2).clamp(0, labels.length - 1)] += e.amount;
        }
        return EarningsSummary(
          afterDeliveryTips: tips,
          title: 'Today · ${_dm(now)}',
          deliveries: list,
          buckets: [for (int i = 0; i < labels.length; i++) EarningsBucket(labels[i], amounts[i])],
          highlightIndex: ((now.hour - 6) ~/ 2).clamp(0, labels.length - 1),
        );
      case RiderPeriod.week:
        const labels = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];
        final start = DateTime(now.year, now.month, now.day).subtract(Duration(days: now.weekday - 1));
        final end = start.add(const Duration(days: 7));
        final list = done.where((o) => !_doneAt(o).isBefore(start) && _doneAt(o).isBefore(end)).toList();
        final tips = _afterDeliveryTips.where((e) => !e.createdAt.isBefore(start) && e.createdAt.isBefore(end)).toList();
        final amounts = List<double>.filled(7, 0);
        for (final o in list) {
          amounts[_doneAt(o).weekday - 1] += earningFor(o);
        }
        for (final e in tips) {
          amounts[e.createdAt.weekday - 1] += e.amount;
        }
        return EarningsSummary(
          afterDeliveryTips: tips,
          title: '${_dm(start)} – ${_dm(end.subtract(const Duration(days: 1)))}',
          deliveries: list,
          buckets: [for (int i = 0; i < 7; i++) EarningsBucket(labels[i], amounts[i])],
          highlightIndex: now.weekday - 1,
        );
      case RiderPeriod.month:
        final list = done.where((o) => _doneAt(o).year == now.year && _doneAt(o).month == now.month).toList();
        final tips = _afterDeliveryTips.where((e) => e.createdAt.year == now.year && e.createdAt.month == now.month).toList();
        final daysInMonth = DateTime(now.year, now.month + 1, 0).day;
        final weeks = ((daysInMonth - 1) ~/ 7) + 1;
        final amounts = List<double>.filled(weeks, 0);
        for (final o in list) {
          amounts[(_doneAt(o).day - 1) ~/ 7] += earningFor(o);
        }
        for (final e in tips) {
          amounts[(e.createdAt.day - 1) ~/ 7] += e.amount;
        }
        return EarningsSummary(
          afterDeliveryTips: tips,
          title: '${_monthNames[now.month - 1]} ${now.year}',
          deliveries: list,
          buckets: [for (int i = 0; i < weeks; i++) EarningsBucket('W${i + 1}', amounts[i])],
          highlightIndex: (now.day - 1) ~/ 7,
        );
    }
  }

  /// Cash collected today for cash-on-delivery orders (to hand over at the store).
  List<OrderModel> get codCollectedToday => todaysDeliveries.where((o) => o.isCod).toList();
  double get codCashToday => codCollectedToday.fold(0.0, (s, o) => s + o.grandTotal);

  RiderPerformance get performance {
    final r = _rider;
    final accepted = _orders.where((o) => (o.deliveryStage ?? 'assigned') != 'assigned' || o.status == OrderStatus.delivered).length;
    final decided = accepted + _rejections;
    final delivered = completedDeliveries;
    final onTime = delivered.where((o) {
      final promised = Duration(minutes: o.estimatedDeliveryMinutes) + DeliveryConfig.onTimeGrace;
      return _doneAt(o).difference(o.createdAt) <= promised;
    }).length;
    final ended = _orders.where((o) =>
        _terminal(o) && ((o.deliveryStage ?? 'assigned') != 'assigned' || o.status == OrderStatus.delivered)).length;
    return RiderPerformance(
      rating: r?.rating ?? 5.0,
      hasRating: r?.hasRating ?? true,
      lifetimeDeliveries: r?.totalDeliveries ?? 0,
      acceptanceRate: decided == 0 ? null : accepted / decided,
      onTimeRate: delivered.isEmpty ? null : onTime / delivered.length,
      completionRate: ended == 0 ? null : delivered.length / ended,
    );
  }

  Duration get onlineTimeToday {
    final since = _onlineSince;
    if (since == null) return _onlineToday;
    final now = clock();
    final dayStart = DateTime(now.year, now.month, now.day);
    return _onlineToday + now.difference(since.isBefore(dayStart) ? dayStart : since);
  }

  List<RiderNotification> get notifications {
    final list = <RiderNotification>[];
    for (final o in _orders) {
      if (o.assignedAt != null) {
        list.add(RiderNotification('Delivery request', '${o.orderNumber} assigned by ${DeliveryConfig.defaultStoreName}', o.assignedAt!, 'request', orderId: o.id));
      }
      if (o.status == OrderStatus.delivered) {
        list.add(RiderNotification('Delivered · earned ₹${earningFor(o).round()}', '${o.orderNumber} completed with OTP verification', _doneAt(o), 'delivered', orderId: o.id));
      }
      if (o.status == OrderStatus.cancelled) {
        list.add(RiderNotification('Order cancelled', '${o.orderNumber}${o.cancellationReason != null ? ' · ${o.cancellationReason}' : ''}', o.cancelledAt ?? o.createdAt, 'cancelled', orderId: o.id));
      }
    }
    if (codCashToday > 0) {
      final last = codCollectedToday.map(_doneAt).reduce((a, b) => a.isAfter(b) ? a : b);
      list.add(RiderNotification('Hand over COD cash', '₹${codCashToday.round()} collected today — hand it over at the store before your shift ends.', last, 'cash'));
    }
    list.addAll(_tipNotes);
    list.addAll(_ratingNotes);
    list.addAll(_supportNotes);
    list.addAll(_chatNotes);
    list.sort((a, b) => b.time.compareTo(a.time));
    return list;
  }

  /// Tips (from the server's earnings ledger) and new customer ratings.
  /// Ratings are not linked to an order or customer (Phase 1 privacy), so a
  /// rating notification is created when the rider's rating count goes up.
  Future<void> _refreshExtras(String riderId, {bool force = false}) async {
    if (!_svc.isInitialized) return;
    final now = clock();
    if (!force && _extrasFetchedAt != null && now.difference(_extrasFetchedAt!) < extrasInterval) return;
    _extrasFetchedAt = now;
    try {
      final ledger = await _svc.getMyRiderEarnings();
      if (ledger != null) {
        _afterDeliveryTips = ledger.entries.where((e) => e.entryType == 'post_delivery_tip').toList();
        _tipNotes = [
          for (final e in ledger.entries)
            RiderNotification(
              '${e.entryType == 'checkout_tip' ? 'Checkout tip' : 'Tip received'} · ₹${e.amount.round()}',
              '${e.orderNumber ?? 'An order'}${e.isRealMoney ? '' : ' · ${TipModes.label(e.transactionMode)} — not real money'}',
              e.createdAt,
              'tip',
            ),
        ];
      }
      final fb = await _svc.getMyRiderFeedback();
      if (fb != null) await _trackRatings(riderId, fb.ratingCount, fb.recent);
      if (_svc.supportAvailable) {
        final tickets = await _svc.getMySupportTickets();
        _supportNotes = [
          for (final t in tickets.where((t) => t.unread > 0))
            RiderNotification('Support replied · ${t.number}', t.lastMessage ?? t.subject, t.lastActivity, 'support'),
        ];
        supportUnread.value = tickets.fold<int>(0, (n, t) => n + t.unread);
      }
      await _refreshChat();
    } catch (_) {}
  }

  Future<void> _trackRatings(String riderId, int count, List<({int rating, List<String> tags, DateTime? date})> recent) async {
    final prefs = await SharedPreferences.getInstance();
    final countKey = 'qb_rider_rating_count_$riderId';
    final notesKey = 'qb_rider_rating_notes_$riderId';
    final seen = prefs.getInt(countKey);
    final stored = <Map<String, dynamic>>[];
    try {
      stored.addAll((jsonDecode(prefs.getString(notesKey) ?? '[]') as List).map((e) => Map<String, dynamic>.from(e as Map)));
    } catch (_) {}
    if (seen == null || count > seen) {
      // First run: show the recent ratings at their (date-only) time.
      // Afterwards: the newly arrived ones, at the time they were noticed.
      final fresh = seen == null ? recent : recent.take(count - seen).toList();
      for (final r in fresh.reversed) {
        stored.add({
          'rating': r.rating,
          'tags': r.tags,
          'time': (seen == null ? (r.date ?? clock()) : clock()).toIso8601String(),
        });
      }
      while (stored.length > 20) {
        stored.removeAt(0);
      }
      await prefs.setString(notesKey, jsonEncode(stored));
      await prefs.setInt(countKey, count);
    } else if (count < seen) {
      await prefs.setInt(countKey, count); // a review was hidden by staff
    }
    _ratingNotes = [
      for (final n in stored)
        RiderNotification(
          'New rating · ${n['rating']}★',
          (n['tags'] as List?)?.isNotEmpty == true
              ? (n['tags'] as List).map((t) => RiderReviewTags.label('$t')).join(', ')
              : 'A customer rated your delivery',
          DateTime.tryParse(n['time'] as String? ?? '') ?? clock(),
          'rating',
        ),
    ];
  }

  int get unreadNotifications {
    final readAt = _notificationsReadAt;
    return notifications.where((n) => readAt == null || n.time.isAfter(readAt)).length;
  }

  Future<void> markNotificationsRead() async {
    final r = _rider;
    if (r == null) return;
    _notificationsReadAt = clock();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('qb_rider_notif_read_${r.id}', _notificationsReadAt!.toIso8601String());
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // ACTIONS
  // ---------------------------------------------------------------------------

  DeliveryPartnerModel _requireRider() {
    final r = _rider;
    if (r == null) throw const RiderException('You are logged out.');
    return r;
  }

  /// Returns an error message if the toggle isn't allowed.
  Future<String?> setOnline(bool online) async {
    final r = _requireRider();
    if (!online && (r.isBusy || activeOrder != null || pendingRequest != null)) {
      return 'Finish your active delivery before going offline.';
    }
    final status = online ? DeliveryPartnerStatus.online : DeliveryPartnerStatus.offline;
    await _svc.updateDeliveryPartnerStatus(r.id, status);
    await _trackOnline(r.id, online);
    _rider = r.copyWith(status: status);
    await refresh(force: true);
    return null;
  }

  Future<void> accept(OrderModel o) async {
    _requireRider();
    await _svc.updateRiderDeliveryStage(o.id, 'accepted');
    await refresh(force: true);
  }

  Future<void> decline(OrderModel o, String reason) async {
    final r = _requireRider();
    await _svc.rejectOrderAssignment(o.id, r.id, reason: reason);
    _firstSeen.remove(o.id);
    await refresh(force: true);
  }

  Future<void> reachedStore(OrderModel o) async {
    await _svc.updateRiderDeliveryStage(o.id, 'reached_store');
    await refresh(force: true);
  }

  /// Items verified at the counter → picked up → out for delivery.
  Future<void> confirmPickup(OrderModel o) async {
    await _svc.updateRiderDeliveryStage(o.id, 'picked_up');
    await _svc.updateRiderDeliveryStage(o.id, 'out_for_delivery');
    await refresh(force: true);
  }

  /// Secure doorstep OTP check (backend RPC with 3-attempt lockout; the OTP
  /// itself is never sent to the rider app).
  Future<Map<String, dynamic>> verifyDeliveryOtp(OrderModel o, String otp) async {
    final r = _requireRider();
    final res = await _svc.verifyDoorstepOtp(orderId: o.id, enteredOtp: otp, riderId: r.id);
    await refresh(force: true);
    return res;
  }

  /// Flags the order for the store and (when online) opens a support ticket.
  /// Returns the ticket number, if one was opened.
  Future<String?> reportIssue(OrderModel o, String reason, String? note, {String? category}) async {
    final r = _requireRider();
    final ok = await _svc.reportDeliveryIssue(orderId: o.id, riderId: r.id, reason: reason, note: note, category: category);
    if (!ok) throw const RiderException('You are not assigned to this delivery.');
    final ticket = _svc.lastIssueTicketNumber;
    await refresh(force: true);
    return ticket;
  }

  // ---------------------------------------------------------------------------
  // LOCAL STATS (online time, notification read marker)
  // ---------------------------------------------------------------------------

  String _dayKey(DateTime d) => '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

  Future<void> _loadLocalStats(String riderId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = clock();
      _onlineToday = Duration(milliseconds: prefs.getInt('qb_rider_online_ms_${riderId}_${_dayKey(now)}') ?? 0);
      final since = prefs.getString('qb_rider_online_since_$riderId');
      _onlineSince = since != null ? DateTime.tryParse(since) : null;
      final read = prefs.getString('qb_rider_notif_read_$riderId');
      _notificationsReadAt = read != null ? DateTime.tryParse(read) : null;
    } catch (_) {}
  }

  Future<void> _trackOnline(String riderId, bool online) async {
    final prefs = await SharedPreferences.getInstance();
    final now = clock();
    final sinceKey = 'qb_rider_online_since_$riderId';
    if (online) {
      if (prefs.getString(sinceKey) == null) await prefs.setString(sinceKey, now.toIso8601String());
    } else {
      final since = DateTime.tryParse(prefs.getString(sinceKey) ?? '');
      if (since != null) {
        final dayStart = DateTime(now.year, now.month, now.day);
        final counted = now.difference(since.isBefore(dayStart) ? dayStart : since);
        final key = 'qb_rider_online_ms_${riderId}_${_dayKey(now)}';
        await prefs.setInt(key, (prefs.getInt(key) ?? 0) + counted.inMilliseconds);
      }
      await prefs.remove(sinceKey);
    }
    await _loadLocalStats(riderId);
  }

  /// Test helper: resets in-memory session state.
  @visibleForTesting
  void resetForTest() {
    _poll?.cancel();
    _poll = null;
    if (_syncUsers > 0) {
      _svc.ordersNotifier.removeListener(_onExternalChange);
      _svc.ridersNotifier.removeListener(_onExternalChange);
      _svc.orderChatNotifier.removeListener(_onChatChange);
    }
    _chatNotes = const [];
    chatUnread.value = 0;
    _syncUsers = 0;
    _rider = null;
    _orders = const [];
    _signature = '';
    _pendingLogin = null;
    _firstSeen.clear();
    _orphanSince = null;
    clock = DateTime.now;
  }

  /// Test helper: start a session for [r] without the OTP step.
  @visibleForTesting
  Future<void> debugSignIn(DeliveryPartnerModel r) async {
    _rider = r;
    await refresh(force: true);
  }

  static const _monthNames = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  static const _shortMonths = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  static String _dm(DateTime d) => '${d.day} ${_shortMonths[d.month - 1]}';
}
