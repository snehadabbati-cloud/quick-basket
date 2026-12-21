import 'dart:async';
import 'package:flutter/material.dart';
import '../../core/constants/app_colors.dart';
import '../../models/inventory_models.dart';
import '../../models/order_chat_models.dart';
import '../../services/supabase_service.dart';

/// Rider <-> customer chat during a delivery (Phase 4).
///
/// The same screen serves the customer (tracking screen) and the delivery
/// partner (delivery screen). Who may read or write, and what text is hidden,
/// is decided by the server; this widget only shows what it returns.
class OrderChatBackend {
  final Future<OrderChat> Function(String orderId) load;
  final Future<OrderChatMessage> Function(String orderId, String body) send;
  final Future<void> Function(String orderId) markRead;
  final Future<List<OrderChatUnread>> Function() unread;

  /// Fires when a chat message arrives (Realtime).
  final Listenable changes;

  /// Fallback refresh in case Realtime is not connected.
  final Duration pollEvery;

  const OrderChatBackend({
    required this.load,
    required this.send,
    required this.markRead,
    required this.unread,
    required this.changes,
    this.pollEvery = const Duration(seconds: 8),
  });

  factory OrderChatBackend.live() {
    final svc = SupabaseService();
    return OrderChatBackend(
      load: svc.getOrderChat,
      send: svc.sendOrderChat,
      markRead: svc.markOrderChatRead,
      unread: svc.getMyOrderChatUnread,
      changes: svc.orderChatNotifier,
    );
  }
}

String _chatTime(DateTime t) {
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}';
}

/// Opens the chat for [orderId]. [title] is shown until the chat loads.
Future<void> openOrderChat(BuildContext context, {required String orderId, String? title, OrderChatBackend? backend}) {
  return Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => OrderChatScreen(orderId: orderId, title: title, backend: backend ?? OrderChatBackend.live()),
  ));
}

class OrderChatScreen extends StatefulWidget {
  final String orderId;
  final String? title;
  final OrderChatBackend backend;

  const OrderChatScreen({super.key, required this.orderId, required this.backend, this.title});

  @override
  State<OrderChatScreen> createState() => _OrderChatScreenState();
}

class _OrderChatScreenState extends State<OrderChatScreen> {
  final _text = TextEditingController();
  OrderChat? _chat;
  String? _loadError;
  String? _sendError;
  bool _sending = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _load();
    widget.backend.changes.addListener(_load);
    _poll = Timer.periodic(widget.backend.pollEvery, (_) => _load());
  }

  @override
  void dispose() {
    widget.backend.changes.removeListener(_load);
    _poll?.cancel();
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final chat = await widget.backend.load(widget.orderId);
      if (!mounted) return;
      setState(() {
        _chat = chat;
        _loadError = null;
      });
      if (chat.unread > 0) await widget.backend.markRead(widget.orderId);
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = e is InventoryException ? e.message : 'Could not load the chat. Check your connection.');
    }
  }

  Future<void> _send([String? quick]) async {
    final body = (quick ?? _text.text).trim();
    if (body.isEmpty || _sending) return;
    setState(() {
      _sending = true;
      _sendError = null;
    });
    try {
      final m = await widget.backend.send(widget.orderId, body);
      if (!mounted) return;
      setState(() {
        if (quick == null) _text.clear();
        final chat = _chat;
        if (chat != null && !chat.messages.any((x) => x.id == m.id)) {
          _chat = OrderChat(
            orderId: chat.orderId,
            orderNumber: chat.orderNumber,
            role: chat.role,
            canSend: chat.canSend,
            closedReason: chat.closedReason,
            riderName: chat.riderName,
            customerName: chat.customerName,
            messages: [...chat.messages, m],
          );
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _sendError = e is InventoryException ? e.message : 'Message not sent. Check your connection.');
      if (e is InventoryException && e.code == 'CHAT_CLOSED') _load();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final chat = _chat;
    return Scaffold(
      backgroundColor: const Color(0xFFF4F6F5),
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(chat?.otherName ?? widget.title ?? 'Chat',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800), maxLines: 1, overflow: TextOverflow.ellipsis),
            if (chat?.orderNumber != null)
              Text(
                '${chat!.role == 'customer' ? 'Delivery partner' : chat.role == 'rider' ? 'Customer' : 'Delivery chat'} · ${chat.orderNumber}',
                style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
              ),
          ],
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            const _PrivacyBanner(),
            Expanded(child: _body(chat)),
            if (chat != null) _footer(chat),
          ],
        ),
      ),
    );
  }

  Widget _body(OrderChat? chat) {
    if (chat == null) {
      return Center(
        child: _loadError == null
            ? const CircularProgressIndicator()
            : Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.chat_bubble_outline_rounded, size: 40, color: AppColors.textMuted),
                  const SizedBox(height: 10),
                  Text(_loadError!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondary)),
                  const SizedBox(height: 10),
                  TextButton(onPressed: _load, child: const Text('Try again')),
                ]),
              ),
      );
    }
    if (chat.messages.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            chat.canSend
                ? 'No messages yet. Say hello to ${chat.otherName}, or tap a quick reply below.'
                : 'No messages in this chat.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.textSecondary),
          ),
        ),
      );
    }
    final list = chat.messages.reversed.toList();
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      itemCount: list.length,
      itemBuilder: (context, i) => OrderChatBubble(message: list[i], chat: chat),
    );
  }

  Widget _footer(OrderChat chat) {
    if (!chat.canSend) {
      return Container(
        width: double.infinity,
        color: Colors.white,
        padding: const EdgeInsets.all(14),
        child: Row(children: [
          const Icon(Icons.lock_outline_rounded, size: 18, color: AppColors.textMuted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(chat.closedReason ?? 'This chat is read-only.',
                style: const TextStyle(fontSize: 13, color: AppColors.textSecondary)),
          ),
        ]),
      );
    }
    final quick = OrderChatQuickReplies.forRole(chat.role);
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (quick.isNotEmpty)
            SizedBox(
              height: 36,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: quick.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (_, i) => ActionChip(
                  label: Text(quick[i], style: const TextStyle(fontSize: 12.5)),
                  onPressed: _sending ? null : () => _send(quick[i]),
                  backgroundColor: AppColors.primaryLight,
                  side: BorderSide.none,
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ),
          if (_sendError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_sendError!, style: const TextStyle(fontSize: 12.5, color: AppColors.error)),
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('order-chat-input'),
                  controller: _text,
                  maxLength: 500,
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _send(),
                  decoration: InputDecoration(
                    hintText: 'Message ${chat.otherName}',
                    counterText: '',
                    isDense: true,
                    filled: true,
                    fillColor: const Color(0xFFF4F6F5),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(22), borderSide: BorderSide.none),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: 'Send',
                onPressed: _sending ? null : () => _send(),
                style: IconButton.styleFrom(backgroundColor: AppColors.primary),
                icon: _sending
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.send_rounded, color: Colors.white),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PrivacyBanner extends StatelessWidget {
  const _PrivacyBanner();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: AppColors.infoLight,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: const Row(children: [
        Icon(Icons.shield_outlined, size: 16, color: AppColors.info),
        SizedBox(width: 8),
        Expanded(
          child: Text(
            'Phone numbers stay private. Numbers, e-mails and the delivery OTP typed here are hidden.',
            style: TextStyle(fontSize: 12, color: AppColors.info),
          ),
        ),
      ]),
    );
  }
}

/// One chat message. Staff (read-only transcript) see who sent each one.
class OrderChatBubble extends StatelessWidget {
  final OrderChatMessage message;
  final OrderChat chat;

  const OrderChatBubble({super.key, required this.message, required this.chat});

  String? get _label {
    if (chat.role != 'staff') return null;
    return switch (message.senderRole) {
      'customer' => 'Customer${chat.customerName != null ? ' · ${chat.customerName}' : ''}',
      'rider' => 'Delivery partner',
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    final m = message;
    if (m.senderRole == 'system') {
      return Center(
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: const Color(0xFFE6EAE8), borderRadius: BorderRadius.circular(10)),
          child: Text(m.body, style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
        ),
      );
    }
    // Staff view: customer on the left, rider on the right.
    final right = chat.role == 'staff' ? m.senderRole == 'rider' : m.mine;
    final bg = right ? AppColors.primary : Colors.white;
    final fg = right ? Colors.white : AppColors.textPrimary;
    return Align(
      alignment: right ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 300),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(14),
              topRight: const Radius.circular(14),
              bottomLeft: Radius.circular(right ? 14 : 4),
              bottomRight: Radius.circular(right ? 4 : 14),
            ),
            boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 3, offset: Offset(0, 1))],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_label != null)
                Text(_label!, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: fg.withValues(alpha: 0.8))),
              Text(m.body, style: TextStyle(fontSize: 14, color: fg, height: 1.3)),
              const SizedBox(height: 2),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (m.redacted) ...[
                    Icon(Icons.visibility_off_outlined, size: 11, color: fg.withValues(alpha: 0.7)),
                    const SizedBox(width: 3),
                    Text('Some details hidden · ', style: TextStyle(fontSize: 10.5, color: fg.withValues(alpha: 0.7))),
                  ],
                  Text(_chatTime(m.createdAt), style: TextStyle(fontSize: 10.5, color: fg.withValues(alpha: 0.7))),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A chat button with an unread badge, for the customer's rider card and the
/// rider's delivery screen. Hidden when the order has no online chat.
class OrderChatButton extends StatefulWidget {
  final String orderId;
  final String? title;
  final OrderChatBackend? backend;

  /// Builds the button around [onTap] and the unread count.
  final Widget Function(BuildContext context, VoidCallback onTap, int unread) builder;

  const OrderChatButton({super.key, required this.orderId, required this.builder, this.title, this.backend});

  @override
  State<OrderChatButton> createState() => _OrderChatButtonState();
}

class _OrderChatButtonState extends State<OrderChatButton> {
  late final OrderChatBackend _backend = widget.backend ?? OrderChatBackend.live();
  int _unread = 0;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _refresh();
    _backend.changes.addListener(_refresh);
    _poll = Timer.periodic(const Duration(seconds: 15), (_) => _refresh());
  }

  @override
  void dispose() {
    _backend.changes.removeListener(_refresh);
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final list = await _backend.unread();
      final id = widget.orderId.replaceAll('#', '').trim();
      final n = list.where((u) => u.orderId == id).fold<int>(0, (t, u) => t + u.unread);
      if (mounted && n != _unread) setState(() => _unread = n);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return widget.builder(context, () async {
      await openOrderChat(context, orderId: widget.orderId, title: widget.title, backend: _backend);
      _refresh();
    }, _unread);
  }
}

/// Small red count, for a chat icon.
class OrderChatBadge extends StatelessWidget {
  final int count;
  final Widget child;
  const OrderChatBadge({super.key, required this.count, required this.child});

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return child;
    return Badge(
      label: Text(count > 9 ? '9+' : '$count'),
      backgroundColor: AppColors.error,
      child: child,
    );
  }
}

/// Read-only transcript for the admin order details (disputes).
class OrderChatTranscript extends StatelessWidget {
  final String orderId;
  final OrderChatBackend? backend;
  const OrderChatTranscript({super.key, required this.orderId, this.backend});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<OrderChat>(
      future: (backend ?? OrderChatBackend.live()).load(orderId),
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Padding(padding: EdgeInsets.all(12), child: LinearProgressIndicator());
        }
        if (snap.hasError) {
          final e = snap.error;
          return Text(e is InventoryException ? e.message : 'Chat unavailable.',
              style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary));
        }
        final chat = snap.data!;
        if (chat.messages.isEmpty) {
          return const Text('No messages between the customer and the delivery partner.',
              style: TextStyle(fontSize: 12.5, color: AppColors.textSecondary));
        }
        return Container(
          constraints: const BoxConstraints(maxHeight: 280),
          decoration: BoxDecoration(color: const Color(0xFFF4F6F5), borderRadius: BorderRadius.circular(10)),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(8),
            children: [for (final m in chat.messages) OrderChatBubble(message: m, chat: chat)],
          ),
        );
      },
    );
  }
}
