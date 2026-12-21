import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../../../core/constants/app_colors.dart';
import '../../../models/support_models.dart';
import '../../../services/supabase_service.dart';
import '../../../shared_widgets/qb_ui.dart';
import '../../support/support_widgets.dart';
import '../widgets/ticket_resolution_panel.dart';

/// Staff-only server calls for the Support page. Injectable for tests.
class AdminSupportBackend {
  final Future<List<SupportTicket>> Function() queue;
  final Future<void> Function(String ticketId, {String? status, String? priority, bool? assignToMe}) update;
  final SupportBackend chat;

  /// Replacement / refund actions. Null hides them (e.g. in tests).
  final ResolutionBackend? resolutions;

  const AdminSupportBackend({required this.queue, required this.update, required this.chat, this.resolutions});

  factory AdminSupportBackend.live() {
    final svc = SupabaseService();
    return AdminSupportBackend(
      queue: svc.getAdminSupportQueue,
      update: svc.updateSupportTicket,
      chat: SupportBackend.live(),
      resolutions: ResolutionBackend.live(),
    );
  }
}

// -----------------------------------------------------------------------------
// Look and feel
// -----------------------------------------------------------------------------

const _statusOrder = ['open', 'in_progress', 'resolved', 'closed'];

Color _statusColor(String s) => switch (s) {
      'open' => AppColors.primary,
      'in_progress' => AppColors.indigo,
      'resolved' => AppColors.primaryAccent,
      _ => AppColors.textMuted,
    };

String _statusLabel(String s) => switch (s) {
      'open' => 'Open',
      'in_progress' => 'In Progress',
      'resolved' => 'Resolved',
      'closed' => 'Closed',
      _ => s,
    };

(Color, Color) _statusPillColors(String s) => switch (s) {
      'open' => (AppColors.primaryLight, AppColors.primaryDeep),
      'in_progress' => (AppColors.infoLight, AppColors.info),
      'resolved' => (const Color(0xFFE3F7EE), const Color(0xFF0B7A4B)),
      _ => (AppColors.surfaceMuted, AppColors.textSecondary),
    };

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _clock(DateTime d) {
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h:${d.minute.toString().padLeft(2, '0')} ${d.hour < 12 ? 'AM' : 'PM'}';
}

/// "10:24 AM" today, "Yesterday", otherwise "Dec 2".
String supportListTime(DateTime d, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(d.year, d.month, d.day);
  if (day == today) return _clock(d);
  if (day == today.subtract(const Duration(days: 1))) return 'Yesterday';
  return '${_months[d.month - 1]} ${d.day}';
}

String _fullDate(DateTime d) => '${_months[d.month - 1]} ${d.day}, ${d.year} • ${_clock(d)}';

String _initials(String? name) {
  final parts = (name ?? '').split(' ').where((s) => s.trim().isNotEmpty).take(2).toList();
  return parts.isEmpty ? 'QB' : parts.map((s) => s[0].toUpperCase()).join();
}

class _Pill extends StatelessWidget {
  final String label;
  final Color bg;
  final Color fg;
  final bool dot;
  final bool arrow;
  const _Pill(this.label, this.bg, this.fg, {this.dot = false, this.arrow = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (dot) ...[
          Container(width: 7, height: 7, decoration: BoxDecoration(color: fg, shape: BoxShape.circle)),
          const SizedBox(width: 6),
        ],
        Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: fg)),
        if (arrow) ...[
          const SizedBox(width: 2),
          Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: fg),
        ],
      ]),
    );
  }
}

class _Avatar extends StatelessWidget {
  final String? initials;
  final bool staff;
  final double size;
  const _Avatar({this.initials, this.staff = false, this.size = 34});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: staff ? AppColors.accent : AppColors.primaryLight,
        shape: BoxShape.circle,
      ),
      child: staff
          ? Text(initials ?? 'QB', style: TextStyle(fontSize: size * 0.34, fontWeight: FontWeight.w800, color: AppColors.primaryDark))
          : Icon(Icons.person_rounded, size: size * 0.6, color: AppColors.primary),
    );
  }
}

// -----------------------------------------------------------------------------
// Page
// -----------------------------------------------------------------------------

/// Admin → Support: every ticket (customers, riders, internal low-rating
/// follow-ups) with status tabs, filters, unread counts and the live chat.
class AdminSupportPage extends StatefulWidget {
  final AdminSupportBackend? backend;

  /// Total unread customer / rider messages, for the sidebar badge.
  final ValueChanged<int>? onUnreadChanged;

  /// Ticket to open first (e.g. from a notification).
  final String? initialTicketId;

  /// Opens the order details dialog for an order id, if available.
  final ValueChanged<String>? onOpenOrder;

  /// Signed-in staff member's name, for their avatar initials.
  final String? staffName;

  const AdminSupportPage({
    super.key,
    this.backend,
    this.onUnreadChanged,
    this.initialTicketId,
    this.onOpenOrder,
    this.staffName,
  });

  @override
  State<AdminSupportPage> createState() => _AdminSupportPageState();
}

class _AdminSupportPageState extends State<AdminSupportPage> {
  late final AdminSupportBackend _backend = widget.backend ?? AdminSupportBackend.live();
  List<SupportTicket> _tickets = [];
  bool _loading = true;
  String? _error;
  String _tab = 'all';
  String _sort = 'latest';
  String _priority = 'any';
  String _source = 'all';
  String _search = '';
  late String? _selectedId = widget.initialTicketId;
  Timer? _poll;
  bool _wide = true;

  @override
  void initState() {
    super.initState();
    _load();
    _backend.chat.changes.addListener(_load);
    _poll = Timer.periodic(const Duration(seconds: 20), (_) => _load());
  }

  @override
  void dispose() {
    _backend.chat.changes.removeListener(_load);
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final list = await _backend.queue();
      if (!mounted) return;
      setState(() {
        _tickets = list;
        _loading = false;
        _error = null;
      });
      widget.onUnreadChanged?.call(list.fold<int>(0, (t, x) => t + x.unread));
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = e.toString().replaceFirst('Exception: ', '');
        });
      }
    }
  }

  int _count(String tab) => tab == 'all' ? _tickets.length : _tickets.where((t) => t.status == tab).length;

  static const _priorityRank = {'urgent': 0, 'high': 1, 'normal': 2, 'low': 3};

  List<SupportTicket> get _visible {
    final q = _search.trim().toLowerCase();
    final rows = _tickets.where((t) {
      if (_tab != 'all' && t.status != _tab) return false;
      if (_priority != 'any' && t.priority != _priority) return false;
      switch (_source) {
        case 'customer':
          if (t.raisedByRole != 'customer') return false;
        case 'rider':
          if (t.raisedByRole != 'rider') return false;
        case 'internal':
          if (!t.isInternal) return false;
      }
      if (q.isEmpty) return true;
      return t.number.toLowerCase().contains(q) ||
          (t.orderNumber ?? '').toLowerCase().contains(q) ||
          (t.raiserName ?? '').toLowerCase().contains(q) ||
          (t.lastMessage ?? '').toLowerCase().contains(q) ||
          SupportCategory.labelFor(t.category).toLowerCase().contains(q);
    }).toList();
    rows.sort((a, b) {
      switch (_sort) {
        case 'oldest':
          return a.lastActivity.compareTo(b.lastActivity);
        case 'priority':
          final p = (_priorityRank[a.priority] ?? 9).compareTo(_priorityRank[b.priority] ?? 9);
          if (p != 0) return p;
        case 'unread':
          final u = b.unread.compareTo(a.unread);
          if (u != 0) return u;
      }
      return b.lastActivity.compareTo(a.lastActivity);
    });
    return rows;
  }

  SupportTicket? get _selected {
    for (final t in _tickets) {
      if (t.id == _selectedId) return t;
    }
    return null;
  }

  Future<void> _update(String id, {String? status, String? priority, bool? assignToMe}) async {
    try {
      await _backend.update(id, status: status, priority: priority, assignToMe: assignToMe);
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
      }
    }
  }

  void _open(SupportTicket t) {
    setState(() => _selectedId = t.id);
    if (_wide) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => Scaffold(
          backgroundColor: Colors.white,
          body: SafeArea(child: _chatFor(t, onBack: () => Navigator.pop(context))),
        ),
      ),
    ).then((_) => _load());
  }

  Widget _chatFor(SupportTicket t, {VoidCallback? onBack}) => AdminTicketChat(
        key: ValueKey(t.id),
        ticket: t,
        backend: _backend,
        staffName: widget.staffName,
        onBack: onBack,
        onUpdate: ({status, priority, assignToMe}) =>
            _update(t.id, status: status, priority: priority, assignToMe: assignToMe),
        onChanged: _load,
        onOpenOrder: t.orderId != null && widget.onOpenOrder != null ? () => widget.onOpenOrder!(t.orderId!) : null,
      );

  @override
  Widget build(BuildContext context) {
    final mobile = Responsive.isMobile(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(mobile ? 14 : 28, 22, mobile ? 14 : 28, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Support', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, letterSpacing: -0.5)),
                    SizedBox(height: 4),
                    Text('Manage customer and delivery partner tickets and queries',
                        style: TextStyle(fontSize: 14, color: AppColors.textSecondary)),
                  ],
                ),
              ),
              OutlinedButton.icon(
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Refresh'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.textPrimary,
                  side: const BorderSide(color: AppColors.border),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final tab in ['all', ..._statusOrder])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: _TabChip(
                      key: Key('support-tab-$tab'),
                      label: '${tab == 'all' ? 'All Tickets' : _statusLabel(tab)} (${_count(tab)})',
                      selected: _tab == tab,
                      onTap: () => setState(() => _tab = tab),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Expanded(
            child: LayoutBuilder(builder: (context, c) {
              _wide = c.maxWidth >= 860;
              final list = _listPanel();
              if (!_wide) return list;
              final sel = _selected;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(width: c.maxWidth >= 1200 ? 400 : 340, child: list),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Container(
                      clipBehavior: Clip.antiAlias,
                      decoration: qbCard(),
                      child: sel == null
                          ? const _EmptyChat()
                          : _chatFor(sel, onBack: () => setState(() => _selectedId = null)),
                    ),
                  ),
                ],
              );
            }),
          ),
        ],
      ),
    );
  }

  Widget _listPanel() {
    final rows = _visible;
    final filtered = _priority != 'any' || _source != 'all';
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: qbCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
            child: Row(children: [
              const Expanded(child: Text('Support Tickets', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
              _SortMenu(value: _sort, onChanged: (v) => setState(() => _sort = v)),
              PopupMenuButton<(String, String)>(
                tooltip: 'Filter',
                icon: Badge(
                  isLabelVisible: filtered,
                  smallSize: 8,
                  child: const Icon(Icons.filter_list_rounded, size: 20, color: AppColors.textBody),
                ),
                onSelected: (v) => setState(() {
                  if (v.$1 == 'p') _priority = v.$2;
                  if (v.$1 == 's') _source = v.$2;
                }),
                itemBuilder: (_) => [
                  const PopupMenuItem(enabled: false, height: 30, child: Text('PRIORITY', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800))),
                  for (final p in const [('any', 'Any priority'), ('urgent', 'Urgent'), ('high', 'High'), ('normal', 'Normal'), ('low', 'Low')])
                    CheckedPopupMenuItem(value: ('p', p.$1), checked: _priority == p.$1, child: Text(p.$2)),
                  const PopupMenuDivider(),
                  const PopupMenuItem(enabled: false, height: 30, child: Text('RAISED BY', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800))),
                  for (final s in const [('all', 'Everyone'), ('customer', 'Customers'), ('rider', 'Delivery partners'), ('internal', 'Internal (low ratings)')])
                    CheckedPopupMenuItem(value: ('s', s.$1), checked: _source == s.$1, child: Text(s.$2)),
                ],
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: SizedBox(
              height: 40,
              child: TextField(
                onChanged: (v) => setState(() => _search = v),
                style: const TextStyle(fontSize: 13.5),
                decoration: InputDecoration(
                  hintText: 'Search name, ticket or order',
                  prefixIcon: const Icon(Icons.search_rounded, size: 19, color: AppColors.textSecondary),
                  filled: true,
                  fillColor: const Color(0xFFF3F6F4),
                  contentPadding: EdgeInsets.zero,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                ),
              ),
            ),
          ),
          const Divider(height: 1, color: AppColors.border),
          Expanded(child: _listBody(rows)),
        ],
      ),
    );
  }

  Widget _listBody(List<SupportTicket> rows) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondary)),
            const SizedBox(height: 10),
            OutlinedButton(onPressed: _load, child: const Text('Try again')),
          ]),
        ),
      );
    }
    if (rows.isEmpty) {
      return const Center(child: Text('No tickets here.', style: TextStyle(color: AppColors.textSecondary)));
    }
    return ListView.separated(
      itemCount: rows.length,
      separatorBuilder: (_, _) => const Divider(height: 1, color: AppColors.border),
      itemBuilder: (context, i) => AdminTicketRow(
        ticket: rows[i],
        selected: _wide && rows[i].id == _selectedId,
        onTap: () => _open(rows[i]),
      ),
    );
  }
}

class _TabChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _TabChip({super.key, required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? AppColors.primary : Colors.white,
      shape: StadiumBorder(side: BorderSide(color: selected ? AppColors.primary : AppColors.border)),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Text(label,
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w700, color: selected ? Colors.white : AppColors.textPrimary)),
        ),
      ),
    );
  }
}

class _SortMenu extends StatelessWidget {
  final String value;
  final ValueChanged<String> onChanged;
  const _SortMenu({required this.value, required this.onChanged});

  static const _options = [
    ('latest', 'Latest First'),
    ('oldest', 'Oldest First'),
    ('priority', 'Priority'),
    ('unread', 'Unread First'),
  ];

  @override
  Widget build(BuildContext context) {
    final label = _options.firstWhere((o) => o.$1 == value).$2;
    return PopupMenuButton<String>(
      tooltip: 'Sort',
      onSelected: onChanged,
      itemBuilder: (_) => [for (final o in _options) CheckedPopupMenuItem(value: o.$1, checked: o.$1 == value, child: Text(o.$2))],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(border: Border.all(color: AppColors.border), borderRadius: BorderRadius.circular(8)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          const SizedBox(width: 4),
          const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
        ]),
      ),
    );
  }
}

/// One ticket in the list.
class AdminTicketRow extends StatelessWidget {
  final SupportTicket ticket;
  final bool selected;
  final VoidCallback onTap;
  const AdminTicketRow({super.key, required this.ticket, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = ticket;
    final (pillBg, pillFg) = _statusPillColors(t.status);
    final who = t.raisedByRole == 'system'
        ? 'Internal · low rating'
        : '${t.raiserName ?? 'Unknown'}${t.raisedByRole == 'rider' ? ' · Delivery partner' : ''}';
    return Material(
      color: selected ? AppColors.primaryTint : Colors.white,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: selected ? AppColors.primary : Colors.transparent, width: 3)),
          ),
          padding: const EdgeInsets.fromLTRB(10, 12, 8, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 7, right: 8),
                child: Container(
                    width: 7, height: 7, decoration: BoxDecoration(color: _statusColor(t.status), shape: BoxShape.circle)),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Expanded(
                        child: Wrap(spacing: 6, runSpacing: 4, children: [
                          _Pill(_statusLabel(t.status), pillBg, pillFg),
                          if (t.priority == 'urgent' || t.priority == 'high')
                            _Pill(t.priority == 'urgent' ? 'Urgent' : 'High',
                                t.priority == 'urgent' ? AppColors.error : AppColors.errorLight,
                                t.priority == 'urgent' ? Colors.white : AppColors.error),
                        ]),
                      ),
                      const SizedBox(width: 6),
                      Text(supportListTime(t.lastActivity), style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
                    ]),
                    const SizedBox(height: 6),
                    Row(children: [
                      Expanded(
                        child: Text(SupportCategory.labelFor(t.category),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, fontWeight: t.unread > 0 ? FontWeight.w900 : FontWeight.w800)),
                      ),
                      if (t.unread > 0)
                        Container(
                          key: const Key('support-unread'),
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                          decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(10)),
                          child: Text('${t.unread}',
                              style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
                        ),
                    ]),
                    const SizedBox(height: 2),
                    Text('$who · ${t.number}',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: AppColors.textMuted)),
                    if ((t.lastMessage ?? t.description) != null) ...[
                      const SizedBox(height: 3),
                      Text(t.lastMessage ?? t.description!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12.5, color: AppColors.textBody)),
                    ],
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.only(top: 22),
                child: Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.forum_outlined, size: 44, color: AppColors.borderStrong),
        SizedBox(height: 10),
        Text('Choose a ticket to read and reply', style: TextStyle(color: AppColors.textSecondary, fontWeight: FontWeight.w600)),
      ]),
    );
  }
}

// -----------------------------------------------------------------------------
// Ticket chat (staff)
// -----------------------------------------------------------------------------

class AdminTicketChat extends StatefulWidget {
  final SupportTicket ticket;
  final AdminSupportBackend backend;
  final String? staffName;
  final VoidCallback? onBack;
  final Future<void> Function({String? status, String? priority, bool? assignToMe}) onUpdate;
  final VoidCallback onChanged;
  final VoidCallback? onOpenOrder;

  const AdminTicketChat({
    super.key,
    required this.ticket,
    required this.backend,
    required this.onUpdate,
    required this.onChanged,
    this.staffName,
    this.onBack,
    this.onOpenOrder,
  });

  @override
  State<AdminTicketChat> createState() => _AdminTicketChatState();
}

class _AdminTicketChatState extends State<AdminTicketChat> {
  SupportThread? _thread;
  String? _error;
  bool _busy = false;
  bool _note = false;
  String? _photoPath;
  Uint8List? _photoBytes;
  final _text = TextEditingController();
  final _scroll = ScrollController();
  Timer? _poll;
  int _shown = 0;

  SupportBackend get _chat => widget.backend.chat;

  @override
  void initState() {
    super.initState();
    _load();
    _chat.changes.addListener(_load);
    _poll = Timer.periodic(_chat.pollEvery, (_) => _load());
  }

  @override
  void dispose() {
    _chat.changes.removeListener(_load);
    _poll?.cancel();
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final t = await _chat.thread(widget.ticket.id);
      if (!mounted) return;
      final grew = t.messages.length != _shown;
      setState(() {
        _thread = t;
        _error = null;
        _shown = t.messages.length;
      });
      if (grew) {
        await _chat.markRead(widget.ticket.id);
        widget.onChanged();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    } catch (e) {
      if (mounted && _thread == null) setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// The freshest view: the thread's ticket when loaded, else the queue row.
  SupportTicket get _t => _thread?.ticket ?? widget.ticket;
  bool get _internalTicket => _t.isInternal;
  bool get _closed => _t.isClosed;

  Future<void> _do({String? status, String? priority, bool? assignToMe}) async {
    setState(() => _busy = true);
    await widget.onUpdate(status: status, priority: priority, assignToMe: assignToMe);
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _pickPhoto() async {
    final picked = await pickSupportPhoto(context, _chat);
    if (!mounted || picked == null) return;
    setState(() => _busy = true);
    try {
      final path = await _chat.uploadPhoto(picked.bytes, picked.fileName);
      if (mounted) {
        setState(() {
          _photoPath = path;
          _photoBytes = picked.bytes;
        });
      }
    } catch (e) {
      _snack(e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    final body = _text.text.trim();
    if (body.isEmpty && _photoPath == null) return;
    setState(() => _busy = true);
    try {
      await _chat.send(
        ticketId: widget.ticket.id,
        body: body,
        attachmentPath: _photoPath,
        internalNote: _note || _internalTicket,
        asStaff: true,
      );
      _text.clear();
      setState(() {
        _photoPath = null;
        _photoBytes = null;
      });
      await _load();
    } catch (e) {
      _snack(e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _snack(String m) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(m)));

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _topBar(),
        const Divider(height: 1, color: AppColors.border),
        _person(),
        const Divider(height: 1, color: AppColors.border),
        // Replacement / refund for customer tickets about an order.
        if (widget.backend.resolutions != null && _t.orderId != null && _t.raisedByRole != 'rider') ...[
          TicketResolutionPanel(
            ticketId: _t.id,
            backend: widget.backend.resolutions!,
            refreshToken: _shown,
            onChanged: () {
              _load();
              widget.onChanged();
            },
          ),
          const Divider(height: 1, color: AppColors.border),
        ],
        Expanded(child: _messages()),
        if (_closed && !_internalTicket)
          Container(
            padding: const EdgeInsets.all(14),
            color: AppColors.surfaceMuted,
            child: Row(children: [
              const Expanded(
                child: Text('This ticket is closed. Reopen it to reply.',
                    style: TextStyle(color: AppColors.textSecondary, fontWeight: FontWeight.w600)),
              ),
              TextButton(onPressed: _busy ? null : () => _do(status: 'open'), child: const Text('Reopen')),
            ]),
          )
        else
          _composer(),
      ],
    );
  }

  Widget _topBar() {
    final t = _t;
    final (bg, fg) = _statusPillColors(t.status);
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 8, 6, 8),
      child: Row(children: [
        if (widget.onBack != null)
          IconButton(tooltip: 'Back', onPressed: widget.onBack, icon: const Icon(Icons.arrow_back_rounded)),
        const SizedBox(width: 4),
        Flexible(
          child: Text('Ticket #${t.number}',
              overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        ),
        const SizedBox(width: 10),
        PopupMenuButton<String>(
          key: const Key('support-status-menu'),
          tooltip: 'Change status',
          enabled: !_busy,
          onSelected: (s) => _do(status: s),
          itemBuilder: (_) => [
            for (final s in _statusOrder)
              CheckedPopupMenuItem(value: s, checked: s == t.status, child: Text(_statusLabel(s))),
          ],
          child: _Pill(_statusLabel(t.status), bg, fg, dot: true, arrow: true),
        ),
        const SizedBox(width: 6),
        PopupMenuButton<String>(
          tooltip: 'Change priority',
          enabled: !_busy,
          onSelected: (p) => _do(priority: p),
          itemBuilder: (_) => [
            for (final p in const ['urgent', 'high', 'normal', 'low'])
              CheckedPopupMenuItem(value: p, checked: p == t.priority, child: Text('${p[0].toUpperCase()}${p.substring(1)}')),
          ],
          child: _Pill('${t.priority[0].toUpperCase()}${t.priority.substring(1)} priority',
              t.priority == 'urgent' || t.priority == 'high' ? AppColors.errorLight : AppColors.surfaceMuted,
              t.priority == 'urgent' || t.priority == 'high' ? AppColors.error : AppColors.textBody,
              arrow: true),
        ),
        const Spacer(),
        PopupMenuButton<String>(
          tooltip: 'More',
          icon: const Icon(Icons.more_horiz_rounded),
          enabled: !_busy,
          onSelected: (v) {
            switch (v) {
              case 'assign':
                _do(assignToMe: true);
              case 'release':
                _do(assignToMe: false);
              case 'order':
                widget.onOpenOrder?.call();
              case 'resolve':
                _do(status: 'resolved');
              case 'close':
                _do(status: 'closed');
            }
          },
          itemBuilder: (_) => [
            if (t.assignedToMe)
              const PopupMenuItem(value: 'release', child: Text('Release ticket'))
            else
              PopupMenuItem(value: 'assign', child: Text(t.assignedName == null ? 'Assign to me' : 'Take over from ${t.assignedName}')),
            if (widget.onOpenOrder != null) const PopupMenuItem(value: 'order', child: Text('View order')),
            if (t.status != 'resolved') const PopupMenuItem(value: 'resolve', child: Text('Mark resolved')),
            if (t.status != 'closed') const PopupMenuItem(value: 'close', child: Text('Close ticket')),
          ],
        ),
      ]),
    );
  }

  Widget _person() {
    final t = _t;
    final role = switch (t.raisedByRole) {
      'rider' => 'Delivery partner',
      'system' => 'Internal ticket',
      _ => 'Customer',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Row(children: [
        _Avatar(size: 42, staff: t.raisedByRole == 'system', initials: 'QB'),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(t.raisedByRole == 'system' ? 'Low rating follow-up' : (t.raiserName ?? 'Unknown'),
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
            const SizedBox(height: 2),
            Text(
              [role, if (t.raiserPhone != null) t.raiserPhone!, SupportCategory.labelFor(t.category)].join(' · '),
              style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary),
            ),
            if (t.assignedName != null)
              Text(t.assignedToMe ? 'Assigned to you' : 'Assigned to ${t.assignedName}',
                  style: const TextStyle(fontSize: 12, color: AppColors.primaryDeep, fontWeight: FontWeight.w600)),
          ]),
        ),
        if (t.orderNumber != null)
          InkWell(
            onTap: widget.onOpenOrder,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text('Order #${t.orderNumber!.replaceAll('#', '')}',
                    style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: widget.onOpenOrder != null ? AppColors.primaryDeep : AppColors.textPrimary)),
                if (t.orderCreatedAt != null)
                  Text('Placed on ${_fullDate(t.orderCreatedAt!)}',
                      style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
              ]),
            ),
          ),
      ]),
    );
  }

  Widget _messages() {
    final th = _thread;
    if (th == null) {
      return Center(
        child: _error != null
            ? Column(mainAxisSize: MainAxisSize.min, children: [
                Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondary)),
                const SizedBox(height: 10),
                OutlinedButton(onPressed: _load, child: const Text('Try again')),
              ])
            : const CircularProgressIndicator(),
      );
    }
    final staffInitials = _initials(widget.staffName);
    return ColoredBox(
      color: const Color(0xFFFAFBFA),
      child: ListView(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        children: [
          if (th.messages.isEmpty && th.ticket.description != null)
            _systemChip(th.ticket.description!, Icons.info_outline_rounded),
          for (final m in th.messages)
            if (m.isSystem)
              _systemChip(m.body ?? '', m.internalNote ? Icons.lock_outline_rounded : Icons.check_circle_rounded,
                  time: m.createdAt)
            else
              _bubble(m, staffInitials),
        ],
      ),
    );
  }

  Widget _systemChip(String text, IconData icon, {DateTime? time}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
              color: Colors.white, borderRadius: BorderRadius.circular(20), border: Border.all(color: AppColors.border)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 15, color: AppColors.primary),
            const SizedBox(width: 6),
            Flexible(
              child: Text(time == null ? text : '$text • ${_clock(time)}',
                  style: const TextStyle(fontSize: 12, color: AppColors.textBody)),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _bubble(SupportMessage m, String staffInitials) {
    final staff = m.isStaff;
    final bg = m.internalNote
        ? AppColors.accentLight
        : staff
            ? AppColors.primaryLight
            : const Color(0xFFF0F2F1);
    final bubble = Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 7),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(14),
          topRight: const Radius.circular(14),
          bottomLeft: Radius.circular(staff ? 14 : 4),
          bottomRight: Radius.circular(staff ? 4 : 14),
        ),
        border: m.internalNote ? Border.all(color: AppColors.accentBorder) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (m.internalNote)
            const Padding(
              padding: EdgeInsets.only(bottom: 3),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.lock_outline_rounded, size: 12, color: AppColors.accentInk),
                SizedBox(width: 4),
                Text('Internal note · only staff see this',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: AppColors.accentInk)),
              ]),
            ),
          if (m.attachmentPath != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: SupportPhoto(path: m.attachmentPath!, backend: _chat, size: 200),
            ),
          if ((m.body ?? '').isNotEmpty)
            Text(m.body!, style: const TextStyle(fontSize: 14, color: AppColors.textPrimary, height: 1.35)),
          const SizedBox(height: 3),
          Row(mainAxisSize: MainAxisSize.min, children: [
            Text(_clock(m.createdAt), style: const TextStyle(fontSize: 10.5, color: AppColors.textMuted)),
            if (staff && !m.internalNote) ...[
              const SizedBox(width: 4),
              const Icon(Icons.done_rounded, size: 13, color: AppColors.textMuted),
            ],
          ]),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        mainAxisAlignment: staff ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!staff) ...[const _Avatar(size: 32), const SizedBox(width: 8)],
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                crossAxisAlignment: staff ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3, left: 2, right: 2),
                    child: Text(
                      staff
                          ? (m.mine ? 'You · QuickBasket Support' : 'QuickBasket Support')
                          : '${m.senderName ?? 'Customer'} · ${m.senderRole == 'rider' ? 'Delivery partner' : 'Customer'}',
                      style: const TextStyle(fontSize: 11, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
                    ),
                  ),
                  bubble,
                ],
              ),
            ),
          ),
          if (staff) ...[const SizedBox(width: 8), _Avatar(size: 32, staff: true, initials: m.mine ? staffInitials : 'QB')],
        ],
      ),
    );
  }

  Widget _composer() {
    final replyLabel = _t.raisedByRole == 'rider' ? 'Reply to Delivery Partner' : 'Reply to Customer';
    final noteMode = _note || _internalTicket;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppColors.border))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(spacing: 8, runSpacing: 6, children: [
            if (!_internalTicket)
              _ModeChip(
                key: const Key('support-mode-reply'),
                label: replyLabel,
                icon: Icons.check_rounded,
                selected: !noteMode,
                onTap: () => setState(() => _note = false),
              ),
            _ModeChip(
              key: const Key('support-mode-note'),
              label: 'Internal Note',
              icon: Icons.lock_outline_rounded,
              selected: noteMode,
              note: true,
              onTap: () => setState(() => _note = true),
            ),
          ]),
          const SizedBox(height: 8),
          if (_photoBytes != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Stack(children: [
                ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.memory(_photoBytes!, width: 72, height: 72, fit: BoxFit.cover)),
                Positioned(
                  right: 0,
                  top: 0,
                  child: InkWell(
                    onTap: () => setState(() {
                      _photoPath = null;
                      _photoBytes = null;
                    }),
                    child: const CircleAvatar(
                        radius: 11, backgroundColor: Colors.black54, child: Icon(Icons.close, size: 14, color: Colors.white)),
                  ),
                ),
              ]),
            ),
          TextField(
            key: const Key('support-composer'),
            controller: _text,
            minLines: 2,
            maxLines: 5,
            maxLength: 2000,
            decoration: InputDecoration(
              hintText: noteMode ? 'Write a note for the team (the customer won\'t see it)…' : 'Type your message…',
              counterText: '',
              filled: true,
              fillColor: noteMode ? AppColors.accentLight : Colors.white,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
              enabledBorder:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
            ),
          ),
          const SizedBox(height: 8),
          Row(children: [
            TextButton.icon(
              onPressed: _busy ? null : _pickPhoto,
              icon: const Icon(Icons.attach_file_rounded, size: 18),
              label: const Text('Attach photo'),
              style: TextButton.styleFrom(foregroundColor: AppColors.textBody),
            ),
            PopupMenuButton<String>(
              tooltip: 'Emoji',
              icon: const Icon(Icons.sentiment_satisfied_alt_outlined, color: AppColors.textBody),
              onSelected: (e) {
                final sel = _text.selection;
                final at = sel.isValid ? sel.start : _text.text.length;
                _text.text = _text.text.replaceRange(at, sel.isValid ? sel.end : at, e);
                _text.selection = TextSelection.collapsed(offset: at + e.length);
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  enabled: false,
                  child: Wrap(spacing: 4, children: [
                    for (final e in const ['🙏', '😊', '👍', '✅', '🚚', '📦', '🙂', '😔'])
                      InkWell(
                        onTap: () => Navigator.pop(context, e),
                        child: Padding(padding: const EdgeInsets.all(4), child: Text(e, style: const TextStyle(fontSize: 20))),
                      ),
                  ]),
                ),
              ],
            ),
            const Spacer(),
            ElevatedButton.icon(
              key: const Key('support-send'),
              onPressed: _busy ? null : _send,
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.send_rounded, size: 17),
              label: Text(noteMode ? 'Add note' : 'Send'),
              style: ElevatedButton.styleFrom(
                backgroundColor: noteMode ? AppColors.accentInk : AppColors.primary,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final bool note;
  final VoidCallback onTap;
  const _ModeChip({super.key, required this.label, required this.icon, required this.selected, required this.onTap, this.note = false});

  @override
  Widget build(BuildContext context) {
    final fg = selected ? (note ? AppColors.accentInk : AppColors.primaryDeep) : AppColors.textBody;
    return Material(
      color: selected ? (note ? AppColors.accentLight : AppColors.primaryLight) : Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: selected ? (note ? AppColors.accentBorder : AppColors.primary) : AppColors.border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (selected || note) ...[Icon(icon, size: 15, color: fg), const SizedBox(width: 6)],
            Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: fg)),
          ]),
        ),
      ),
    );
  }
}
