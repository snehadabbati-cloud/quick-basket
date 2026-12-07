import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../../core/constants/app_colors.dart';
import '../../core/utils/image_upload_helper.dart';
import '../../models/support_models.dart';
import '../../services/supabase_service.dart';
import '../../shared_widgets/qb_ui.dart';

/// Support tickets with live chat (Phase 3), shared by the customer app, the
/// rider app and the Admin Support page. All rules (who may read or write,
/// photos, closing) are enforced by the database; these widgets only show
/// what it returns.

/// What the support widgets need from the server. Injectable for tests.
class SupportBackend {
  final Future<List<SupportTicket>> Function() myTickets;
  final Future<SupportThread> Function(String ticketId) thread;
  final Future<SupportTicketCreated> Function(
      {required String category, required String message, String? orderId, String? attachmentPath}) create;
  final Future<SupportMessage> Function(
      {required String ticketId, String? body, String? attachmentPath, bool internalNote, bool asStaff}) send;
  final Future<void> Function(String ticketId) markRead;
  final Future<String> Function(Uint8List bytes, String fileName) uploadPhoto;
  final Future<String?> Function(String path) photoUrl;
  final Future<ImageFileResult?> Function({bool fromCamera}) pickPhoto;

  /// Fires when tickets or messages change (Realtime).
  final Listenable changes;

  /// Fallback refresh while a chat is open, in case Realtime is unavailable.
  final Duration pollEvery;

  const SupportBackend({
    required this.myTickets,
    required this.thread,
    required this.create,
    required this.send,
    required this.markRead,
    required this.uploadPhoto,
    required this.photoUrl,
    required this.pickPhoto,
    required this.changes,
    this.pollEvery = const Duration(seconds: 10),
  });

  factory SupportBackend.live() {
    final svc = SupabaseService();
    return SupportBackend(
      myTickets: svc.getMySupportTickets,
      thread: svc.getSupportThread,
      create: svc.createSupportTicket,
      send: svc.sendSupportMessage,
      markRead: svc.markSupportTicketRead,
      uploadPhoto: svc.uploadSupportPhoto,
      photoUrl: svc.supportPhotoUrl,
      pickPhoto: ImageUploadHelper.pickImage,
      changes: svc.supportNotifier,
    );
  }
}

String _err(Object e) => e.toString().replaceFirst('Exception: ', '');

/// On Android / iOS asks "Take photo" or "Choose from gallery" and returns
/// true for the camera, false for the gallery, null if cancelled. On the web
/// the browser's file picker handles both, so it returns false right away.
Future<bool?> chooseSupportPhotoSource(BuildContext context) async {
  if (kIsWeb) return false;
  return showModalBottomSheet<bool>(
    context: context,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.photo_camera_outlined, color: AppColors.primary),
          title: const Text('Take photo', style: TextStyle(fontWeight: FontWeight.w700)),
          onTap: () => Navigator.pop(ctx, true),
        ),
        ListTile(
          leading: const Icon(Icons.photo_library_outlined, color: AppColors.primary),
          title: const Text('Choose from gallery', style: TextStyle(fontWeight: FontWeight.w700)),
          onTap: () => Navigator.pop(ctx, false),
        ),
      ]),
    ),
  );
}

/// Picks a photo for a support ticket / message (camera or gallery on
/// phones, file picker on the web). Null when cancelled or unavailable.
Future<ImageFileResult?> pickSupportPhoto(BuildContext context, SupportBackend backend) async {
  final camera = await chooseSupportPhotoSource(context);
  if (camera == null) return null;
  try {
    return await backend.pickPhoto(fromCamera: camera);
  } catch (e) {
    // e.g. camera permission refused
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(camera
            ? 'Could not open the camera. Allow camera access for QuickBasket in your phone settings.'
            : 'Could not open your photos. Allow photo access for QuickBasket in your phone settings.'),
      ));
    }
    return null;
  }
}

// -----------------------------------------------------------------------------
// Small pieces
// -----------------------------------------------------------------------------

class SupportStatusPill extends StatelessWidget {
  final String status;
  const SupportStatusPill(this.status, {super.key});

  static (Color, Color, String) styleOf(String status) => switch (status) {
        'open' => (AppColors.accentLight, AppColors.accentInk, 'Open'),
        'in_progress' => (AppColors.infoLight, AppColors.info, 'In progress'),
        'resolved' => (AppColors.primaryLight, AppColors.primaryDeep, 'Resolved'),
        'closed' => (AppColors.surfaceMuted, AppColors.textSecondary, 'Closed'),
        _ => (AppColors.surfaceMuted, AppColors.textSecondary, status),
      };

  @override
  Widget build(BuildContext context) {
    final (bg, fg, label) = styleOf(status);
    return QbPill(label: label, background: bg, foreground: fg);
  }
}

class SupportPriorityPill extends StatelessWidget {
  final String priority;
  const SupportPriorityPill(this.priority, {super.key});

  @override
  Widget build(BuildContext context) {
    final (bg, fg) = switch (priority) {
      'urgent' => (AppColors.error, Colors.white),
      'high' => (AppColors.errorLight, AppColors.error),
      'low' => (AppColors.surfaceMuted, AppColors.textSecondary),
      _ => (AppColors.surfaceMuted, AppColors.textBody),
    };
    return QbPill(label: '${priority[0].toUpperCase()}${priority.substring(1)}', background: bg, foreground: fg);
  }
}

/// A private support photo, fetched through a short-lived signed link.
class SupportPhoto extends StatelessWidget {
  final String path;
  final SupportBackend backend;
  final double size;
  const SupportPhoto({super.key, required this.path, required this.backend, this.size = 180});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      future: backend.photoUrl(path),
      builder: (context, snap) {
        final url = snap.data;
        Widget box(Widget child) => ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Container(width: size, height: size * 0.75, color: AppColors.surfaceMuted, child: child),
            );
        if (snap.connectionState != ConnectionState.done) {
          return box(const Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))));
        }
        if (url == null) {
          return box(const Center(child: Icon(Icons.image_not_supported_outlined, color: AppColors.textMuted)));
        }
        return GestureDetector(
          onTap: () => showDialog(
            context: context,
            builder: (_) => Dialog(child: InteractiveViewer(child: Image.network(url, fit: BoxFit.contain))),
          ),
          child: box(Image.network(url, fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image_outlined, color: AppColors.textMuted)))),
        );
      },
    );
  }
}

// -----------------------------------------------------------------------------
// Conversation (used full-screen by customers / riders, embedded for staff)
// -----------------------------------------------------------------------------

class SupportConversation extends StatefulWidget {
  final String ticketId;
  final SupportBackend backend;

  /// Staff view: shows internal notes and lets staff write them.
  final bool staffMode;

  /// Called after every load (e.g. so the admin page can refresh the queue).
  final ValueChanged<SupportTicket>? onTicket;

  const SupportConversation({
    super.key,
    required this.ticketId,
    required this.backend,
    this.staffMode = false,
    this.onTicket,
  });

  @override
  State<SupportConversation> createState() => _SupportConversationState();
}

class _SupportConversationState extends State<SupportConversation> {
  SupportThread? _thread;
  String? _error;
  bool _sending = false;
  bool _internal = false;
  String? _photoPath;
  Uint8List? _photoBytes;
  final _text = TextEditingController();
  final _scroll = ScrollController();
  Timer? _poll;
  int _shownCount = 0;

  @override
  void initState() {
    super.initState();
    _load();
    widget.backend.changes.addListener(_load);
    _poll = Timer.periodic(widget.backend.pollEvery, (_) => _load());
  }

  @override
  void didUpdateWidget(SupportConversation old) {
    super.didUpdateWidget(old);
    if (old.ticketId != widget.ticketId) {
      _thread = null;
      _error = null;
      _shownCount = 0;
      _text.clear();
      _photoPath = null;
      _photoBytes = null;
      _load();
    }
  }

  @override
  void dispose() {
    widget.backend.changes.removeListener(_load);
    _poll?.cancel();
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final id = widget.ticketId;
    try {
      final t = await widget.backend.thread(id);
      if (!mounted || id != widget.ticketId) return;
      final grew = t.messages.length != _shownCount;
      setState(() {
        _thread = t;
        _error = null;
        _shownCount = t.messages.length;
      });
      widget.onTicket?.call(t.ticket);
      if (grew) {
        unawaited(widget.backend.markRead(id));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    } catch (e) {
      if (mounted && _thread == null) setState(() => _error = _err(e));
    }
  }

  Future<void> _pickPhoto() async {
    final picked = await pickSupportPhoto(context, widget.backend);
    if (!mounted || picked == null) return;
    setState(() => _sending = true);
    try {
      final path = await widget.backend.uploadPhoto(picked.bytes, picked.fileName);
      if (!mounted) return;
      setState(() {
        _photoPath = path;
        _photoBytes = picked.bytes;
      });
    } catch (e) {
      _snack(_err(e));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _send() async {
    final body = _text.text.trim();
    if (body.isEmpty && _photoPath == null) return;
    setState(() => _sending = true);
    try {
      await widget.backend.send(
        ticketId: widget.ticketId,
        body: body,
        attachmentPath: _photoPath,
        internalNote: widget.staffMode && _internal,
        asStaff: widget.staffMode,
      );
      _text.clear();
      setState(() {
        _photoPath = null;
        _photoBytes = null;
      });
      await _load();
    } catch (e) {
      _snack(_err(e));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _snack(String m) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(m)));

  @override
  Widget build(BuildContext context) {
    final t = _thread;
    if (t == null) {
      return Center(
        child: _error != null
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondary)),
                  const SizedBox(height: 10),
                  OutlinedButton(onPressed: _load, child: const Text('Try again')),
                ]),
              )
            : const CircularProgressIndicator(),
      );
    }
    final ticket = t.ticket;
    final staffOnInternal = widget.staffMode && ticket.isInternal;
    final closed = ticket.isClosed && !staffOnInternal;
    return Column(
      children: [
        Expanded(
          child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            children: [
              _header(ticket),
              const SizedBox(height: 12),
              if (t.messages.isEmpty && ticket.description != null)
                _bubble(SupportMessage(
                    id: 'desc', senderRole: 'system', senderName: 'Ticket', body: ticket.description, createdAt: ticket.createdAt)),
              for (final m in t.messages) _bubble(m),
            ],
          ),
        ),
        if (closed)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            color: AppColors.surfaceMuted,
            child: Text(
              widget.staffMode
                  ? 'This ticket is closed. Reopen it to reply.'
                  : 'This ticket is closed. Raise a new ticket if you still need help.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: AppColors.textSecondary, fontWeight: FontWeight.w600),
            ),
          )
        else
          _composer(staffOnInternal),
      ],
    );
  }

  Widget _header(SupportTicket t) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: qbCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text('${t.number} · ${SupportCategory.labelFor(t.category)}',
                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
            ),
            SupportStatusPill(t.status),
          ]),
          const SizedBox(height: 4),
          Text(
            [
              if (t.orderNumber != null) 'Order ${t.orderNumber}',
              'Raised ${qbFriendlyDate(t.createdAt)}',
              if (widget.staffMode && t.raiserName != null) 'by ${t.raiserName}',
            ].join(' · '),
            style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
          ),
          if (widget.staffMode && t.isInternal) ...[
            const SizedBox(height: 6),
            const Text('Internal ticket — nobody outside the team sees it. Messages here are notes.',
                style: TextStyle(fontSize: 12, color: AppColors.accentInk, fontWeight: FontWeight.w600)),
          ],
        ],
      ),
    );
  }

  Widget _bubble(SupportMessage m) {
    if (m.isSystem) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(color: AppColors.surfaceMuted, borderRadius: BorderRadius.circular(20)),
            child: Text(m.body ?? '', textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
          ),
        ),
      );
    }
    // Customer / rider messages on the left for staff, on the right for the
    // participant themselves; staff the other way round.
    final right = widget.staffMode ? m.isStaff : !m.isStaff;
    final bg = m.internalNote
        ? AppColors.accentLight
        : right
            ? AppColors.primaryLight
            : Colors.white;
    return Align(
      alignment: right ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: m.internalNote ? AppColors.accentBorder : AppColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _senderLabel(m),
                style: TextStyle(
                    fontSize: 11, fontWeight: FontWeight.w800, color: m.internalNote ? AppColors.accentInk : AppColors.textSecondary),
              ),
              if (m.attachmentPath != null) ...[
                const SizedBox(height: 6),
                SupportPhoto(path: m.attachmentPath!, backend: widget.backend),
              ],
              if ((m.body ?? '').isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(m.body!, style: const TextStyle(fontSize: 14, color: AppColors.textPrimary)),
              ],
              const SizedBox(height: 4),
              Text(qbFriendlyDate(m.createdAt), style: const TextStyle(fontSize: 10.5, color: AppColors.textMuted)),
            ],
          ),
        ),
      ),
    );
  }

  /// Who wrote a message, from the reader's point of view.
  String _senderLabel(SupportMessage m) {
    if (m.internalNote) return 'Internal note (only staff see this)';
    if (widget.staffMode) {
      if (m.isStaff) return 'QuickBasket Support (you)';
      final who = m.senderRole == 'rider' ? 'Delivery partner' : 'Customer';
      return '$who · ${m.senderName ?? 'unknown'}';
    }
    return m.isStaff ? 'QuickBasket Support' : 'You';
  }

  Widget _composer(bool notesOnly) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      decoration: const BoxDecoration(color: Colors.white, border: Border(top: BorderSide(color: AppColors.border))),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.staffMode && !notesOnly)
              Wrap(spacing: 8, runSpacing: 4, children: [
                ChoiceChip(
                  label: const Text('Reply to customer'),
                  selected: !_internal,
                  onSelected: (_) => setState(() => _internal = false),
                ),
                ChoiceChip(
                  label: const Text('Internal note'),
                  selected: _internal,
                  onSelected: (_) => setState(() => _internal = true),
                ),
              ]),
            if (_photoBytes != null)
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 4),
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
                      child: const CircleAvatar(radius: 11, backgroundColor: Colors.black54, child: Icon(Icons.close, size: 14, color: Colors.white)),
                    ),
                  ),
                ]),
              ),
            Row(
              children: [
                IconButton(
                  tooltip: 'Add a photo',
                  onPressed: _sending ? null : _pickPhoto,
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                ),
                Expanded(
                  child: TextField(
                    key: const Key('support-composer'),
                    controller: _text,
                    minLines: 1,
                    maxLines: 4,
                    maxLength: 2000,
                    decoration: InputDecoration(
                      hintText: widget.staffMode && (_internal || notesOnly) ? 'Note for the team (not sent)' : 'Type a message',
                      counterText: '',
                    ),
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filled(
                  key: const Key('support-send'),
                  tooltip: 'Send',
                  onPressed: _sending ? null : _send,
                  icon: _sending
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.send_rounded),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-screen chat for customers and riders.
class SupportChatScreen extends StatelessWidget {
  final String ticketId;
  final String? title;
  final SupportBackend? backend;
  const SupportChatScreen({super.key, required this.ticketId, this.title, this.backend});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(title: Text(title ?? 'Support chat')),
      body: SupportConversation(ticketId: ticketId, backend: backend ?? SupportBackend.live()),
    );
  }
}

// -----------------------------------------------------------------------------
// Raising a ticket
// -----------------------------------------------------------------------------

class RaiseTicketScreen extends StatefulWidget {
  final List<SupportCategory> categories;
  final String? orderId;
  final String? orderNumber;
  final SupportBackend? backend;
  final String? initialCategory;

  /// Explanation shown at the top (e.g. why an order cannot be linked).
  final String? notice;

  /// Added in front of the customer's message (e.g. the order number when
  /// the order itself cannot be linked).
  final String? messagePrefix;

  const RaiseTicketScreen({
    super.key,
    required this.categories,
    this.orderId,
    this.orderNumber,
    this.backend,
    this.initialCategory,
    this.notice,
    this.messagePrefix,
  });

  @override
  State<RaiseTicketScreen> createState() => _RaiseTicketScreenState();
}

class _RaiseTicketScreenState extends State<RaiseTicketScreen> {
  late final SupportBackend _backend = widget.backend ?? SupportBackend.live();
  late String? _cat = widget.initialCategory;
  final _text = TextEditingController();
  String? _photoPath;
  Uint8List? _photoBytes;
  bool _busy = false;
  String? _error;

  List<SupportCategory> get _choices =>
      widget.orderId == null ? widget.categories.where((c) => !c.needsOrder).toList() : widget.categories;

  SupportCategory? get _selected {
    for (final c in widget.categories) {
      if (c.code == _cat) return c;
    }
    return null;
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _pickPhoto() async {
    final picked = await pickSupportPhoto(context, _backend);
    if (!mounted || picked == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final path = await _backend.uploadPhoto(picked.bytes, picked.fileName);
      if (mounted) {
        setState(() {
          _photoPath = path;
          _photoBytes = picked.bytes;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = _err(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    final c = _selected;
    if (c == null) return;
    if (_text.text.trim().isEmpty && _photoPath == null) {
      setState(() => _error = 'Tell us what happened.');
      return;
    }
    if (c.needsPhoto && _photoPath == null) {
      setState(() => _error = 'Add a photo of the damaged item.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await _backend.create(
        category: c.code,
        message: '${widget.messagePrefix ?? ''}${_text.text.trim()}'.trim(),
        orderId: widget.orderId,
        attachmentPath: _photoPath,
      );
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(res.reused
            ? 'Added to your open ticket ${res.ticketNumber}.'
            : 'Ticket ${res.ticketNumber} raised. Our team will reply here.'),
      ));
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => SupportChatScreen(ticketId: res.ticketId, title: res.ticketNumber, backend: _backend)),
      );
    } catch (e) {
      if (mounted) setState(() => _error = _err(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _selected;
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(title: Text(widget.orderNumber != null ? 'Help with ${widget.orderNumber}' : 'Contact support')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (widget.notice != null) ...[
            Container(
              key: const Key('support-notice'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.accentLight,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.accentBorder),
              ),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Icon(Icons.info_outline_rounded, color: AppColors.accentInk, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text(widget.notice!, style: const TextStyle(color: AppColors.accentInk, fontSize: 13))),
              ]),
            ),
            const SizedBox(height: 14),
          ],
          const Text('What is the problem?', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
          const SizedBox(height: 10),
          for (final opt in _choices)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: InkWell(
                key: Key('support-cat-${opt.code}'),
                borderRadius: BorderRadius.circular(14),
                onTap: () => setState(() {
                  _cat = opt.code;
                  _error = null;
                }),
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _cat == opt.code ? AppColors.primaryTint : Colors.white,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: _cat == opt.code ? AppColors.primary : AppColors.border),
                  ),
                  child: Row(children: [
                    Icon(opt.icon, color: _cat == opt.code ? AppColors.primaryDeep : AppColors.textBody),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(opt.label, style: const TextStyle(fontWeight: FontWeight.w800)),
                        Text(opt.hint, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                      ]),
                    ),
                    QbRadioDot(selected: _cat == opt.code),
                  ]),
                ),
              ),
            ),
          if (c != null) ...[
            const SizedBox(height: 8),
            TextField(
              key: const Key('support-message'),
              controller: _text,
              maxLines: 4,
              maxLength: 2000,
              decoration: const InputDecoration(hintText: 'Describe what happened'),
            ),
            Row(children: [
              OutlinedButton.icon(
                onPressed: _busy ? null : _pickPhoto,
                icon: const Icon(Icons.add_photo_alternate_outlined),
                label: Text(_photoPath == null ? (c.needsPhoto ? 'Add a photo (required)' : 'Add a photo') : 'Change photo'),
              ),
              const SizedBox(width: 12),
              if (_photoBytes != null)
                ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.memory(_photoBytes!, width: 56, height: 56, fit: BoxFit.cover)),
            ]),
            const SizedBox(height: 6),
            const Text('Photos are private: only you and the QuickBasket support team can see them.',
                style: TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
          ],
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Shown next to the button so it is never scrolled out of view.
              if (_error != null) ...[
                Text(_error!,
                    key: const Key('support-error'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppColors.error, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
              ],
              ElevatedButton(
                key: const Key('support-submit'),
                onPressed: c == null || _busy ? null : _submit,
                style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                child: Text(_busy ? 'Please wait…' : 'Send to support'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// My tickets
// -----------------------------------------------------------------------------

class MyTicketsScreen extends StatefulWidget {
  /// Categories for a new ticket raised from this screen (no order).
  final List<SupportCategory> newTicketCategories;
  final SupportBackend? backend;
  const MyTicketsScreen({super.key, required this.newTicketCategories, this.backend});

  @override
  State<MyTicketsScreen> createState() => _MyTicketsScreenState();
}

class _MyTicketsScreenState extends State<MyTicketsScreen> {
  late final SupportBackend _backend = widget.backend ?? SupportBackend.live();
  List<SupportTicket>? _tickets;

  @override
  void initState() {
    super.initState();
    _load();
    _backend.changes.addListener(_load);
  }

  @override
  void dispose() {
    _backend.changes.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final list = await _backend.myTickets();
    if (mounted) setState(() => _tickets = list);
  }

  @override
  Widget build(BuildContext context) {
    final list = _tickets;
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(title: const Text('Help & support')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () async {
          await Navigator.push(context,
              MaterialPageRoute(builder: (_) => RaiseTicketScreen(categories: widget.newTicketCategories, backend: _backend)));
          _load();
        },
        icon: const Icon(Icons.add_comment_outlined),
        label: const Text('New ticket'),
      ),
      body: list == null
          ? const Center(child: CircularProgressIndicator())
          : list.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: Text('No tickets yet.\nFor a problem with an order, open the order and tap "Get help".',
                        textAlign: TextAlign.center, style: TextStyle(color: AppColors.textSecondary)),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                    itemCount: list.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 10),
                    itemBuilder: (context, i) => SupportTicketTile(
                      ticket: list[i],
                      onTap: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => SupportChatScreen(ticketId: list[i].id, title: list[i].number, backend: _backend)),
                        );
                        _load();
                      },
                    ),
                  ),
                ),
    );
  }
}

class SupportTicketTile extends StatelessWidget {
  final SupportTicket ticket;
  final VoidCallback onTap;
  final bool selected;
  final bool staffMode;
  const SupportTicketTile({super.key, required this.ticket, required this.onTap, this.selected = false, this.staffMode = false});

  @override
  Widget build(BuildContext context) {
    final t = ticket;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: selected ? AppColors.primaryTint : Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: selected ? AppColors.primary : AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(
                child: Text('${t.number} · ${SupportCategory.labelFor(t.category)}',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w800)),
              ),
              if (t.unread > 0)
                Container(
                  key: const Key('support-unread'),
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(10)),
                  child: Text('${t.unread}', style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
                ),
              SupportStatusPill(t.status),
            ]),
            const SizedBox(height: 4),
            Text(
              [
                if (staffMode) (t.raiserName ?? (t.raisedByRole == 'system' ? 'System' : 'Unknown')),
                if (staffMode && t.raisedByRole != null) t.raisedByRole!,
                if (t.orderNumber != null) 'Order ${t.orderNumber}',
                qbFriendlyDate(t.lastActivity),
              ].join(' · '),
              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
            if ((t.lastMessage ?? t.description) != null) ...[
              const SizedBox(height: 4),
              Text(t.lastMessage ?? t.description!,
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: AppColors.textBody)),
            ],
            if (staffMode) ...[
              const SizedBox(height: 6),
              Row(children: [
                SupportPriorityPill(t.priority),
                const SizedBox(width: 6),
                if (t.isInternal)
                  const QbPill(label: 'Internal', background: AppColors.accentLight, foreground: AppColors.accentInk),
                const Spacer(),
                if (t.assignedName != null)
                  Text(t.assignedToMe ? 'Assigned to you' : 'With ${t.assignedName}',
                      style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
              ]),
            ],
          ],
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Entry points
// -----------------------------------------------------------------------------

/// Opens support from the customer app.
class CustomerSupport {
  CustomerSupport._();

  static bool _ready(BuildContext context) {
    if (SupabaseService().supportAvailable) return true;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Sign in with your phone number to chat with support.')),
    );
    return false;
  }

  /// "Get help" on an order: choose the problem, then chat.
  static Future<void> openForOrder(BuildContext context, {required String orderId, required String orderNumber}) async {
    if (!_ready(context)) return;
    final linked = SupabaseService().isDatabaseOrder(orderId);
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => linked
            ? RaiseTicketScreen(categories: SupportCategory.customer, orderId: orderId, orderNumber: orderNumber)
            // Orders kept only in this browser (older / offline orders) are not
            // in the database, so a ticket cannot be linked to them.
            : RaiseTicketScreen(
                categories: SupportCategory.customer,
                orderNumber: orderNumber,
                notice: "Order $orderNumber is saved only on this device, not in our system, so it can't be "
                    "attached to a ticket. Choose a topic below and describe the problem. We'll include "
                    'the order number in your message.',
                messagePrefix: 'About order $orderNumber: ',
              ),
      ),
    );
  }

  /// Help & support: the customer's tickets, and new questions without an order.
  static Future<void> openMyTickets(BuildContext context) async {
    if (!_ready(context)) return;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const MyTicketsScreen(newTicketCategories: SupportCategory.customer)),
    );
  }
}
