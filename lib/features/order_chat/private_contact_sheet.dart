import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../core/config/delivery_config.dart';
import '../../core/constants/app_colors.dart';

/// Phase 5: customers and delivery partners never see or dial each other's
/// phone number. "Call" offers the in-app chat or the store's support line
/// (the store phones the other side if needed). A paid call-masking service
/// can be plugged in here later without changing the screens.
///
/// Returns the chosen option: 'chat', 'store' or 'not_responding'.
Future<String?> showPrivateContactSheet(
  BuildContext context, {
  required String otherLabel, // "delivery partner" / "customer"
  required bool canChat,
  bool offerNotResponding = false,
  String? storePhone,
}) {
  final phone = storePhone ?? DeliveryConfig.storeSupportPhone;
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true, // three options need more than the default height on small phones
    backgroundColor: Colors.white,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Contact $otherLabel', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            const Row(children: [
              Icon(Icons.shield_outlined, size: 16, color: AppColors.info),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  'For your privacy, phone numbers are never shared between customers and delivery partners.',
                  style: TextStyle(fontSize: 12.5, color: AppColors.textSecondary),
                ),
              ),
            ]),
            const SizedBox(height: 8),
            ListTile(
              key: const ValueKey('contact-chat'),
              contentPadding: EdgeInsets.zero,
              enabled: canChat,
              leading: const CircleAvatar(
                  backgroundColor: AppColors.primaryLight, child: Icon(Icons.chat_bubble_outline_rounded, color: AppColors.primary)),
              title: Text('Chat with $otherLabel', style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(canChat ? 'Fastest way to reach them' : 'Chat is available for orders placed online'),
              onTap: () => Navigator.of(context).pop('chat'),
            ),
            ListTile(
              key: const ValueKey('contact-store'),
              contentPadding: EdgeInsets.zero,
              enabled: phone.trim().isNotEmpty,
              leading: const CircleAvatar(
                  backgroundColor: AppColors.infoLight, child: Icon(Icons.support_agent_rounded, color: AppColors.info)),
              title: const Text('Call QuickBasket support', style: TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(phone.trim().isNotEmpty
                  ? 'The store can call the $otherLabel for you'
                  : 'Store support number is not set up yet'),
              onTap: () => Navigator.of(context).pop('store'),
            ),
            if (offerNotResponding)
              ListTile(
                key: const ValueKey('contact-not-responding'),
                contentPadding: EdgeInsets.zero,
                leading: const CircleAvatar(
                    backgroundColor: AppColors.errorLight, child: Icon(Icons.phone_disabled_rounded, color: AppColors.error)),
                title: const Text('Customer not responding', style: TextStyle(fontWeight: FontWeight.w700)),
                subtitle: const Text('Alert the store. They will call the customer.'),
                onTap: () => Navigator.of(context).pop('not_responding'),
              ),
          ],
        ),
      ),
    ),
  );
}

/// Dials the store support line. Returns false if it could not be started.
Future<bool> callStoreSupport([String? storePhone]) async {
  final phone = (storePhone ?? DeliveryConfig.storeSupportPhone).replaceAll(RegExp(r'[^\d+]'), '');
  if (phone.isEmpty) return false;
  try {
    return await launchUrl(Uri(scheme: 'tel', path: phone));
  } catch (_) {
    return false;
  }
}

/// "+918888888888" -> "+91 88888 88888".
String formatStorePhone(String raw) {
  final d = raw.replaceAll(RegExp(r'[^\d]'), '');
  if (d.length == 12 && d.startsWith('91')) return '+91 ${d.substring(2, 7)} ${d.substring(7)}';
  if (d.length == 10) return '${d.substring(0, 5)} ${d.substring(5)}';
  return raw;
}

/// Shows the store's support number with Copy and Call. A computer's browser
/// can't place phone calls itself (it hands the number to an app such as
/// Phone Link, if one is set up), so the number is always shown to read or
/// copy. On a phone, "Call" opens the dialer.
Future<void> showStoreSupportCall(BuildContext context, [String? storePhone]) {
  final phone = (storePhone ?? DeliveryConfig.storeSupportPhone).trim();
  return showDialog<void>(
    context: context,
    builder: (dialogContext) {
      String? note;
      return StatefulBuilder(
        builder: (dialogContext, setState) => AlertDialog(
          title: const Text('QuickBasket support'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (phone.isEmpty)
                const Text('The store support number is not set up yet.')
              else ...[
                SelectableText(formatStorePhone(phone),
                    key: const ValueKey('store-phone'),
                    style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: AppColors.primary)),
                const SizedBox(height: 6),
                const Text('On a computer, call this number from your phone.',
                    style: TextStyle(fontSize: 12.5, color: AppColors.textSecondary)),
              ],
              if (note != null) ...[
                const SizedBox(height: 8),
                Text(note!, style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary)),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('Close')),
            if (phone.isNotEmpty) ...[
              TextButton.icon(
                icon: const Icon(Icons.copy_rounded, size: 18),
                label: const Text('Copy'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: phone));
                  setState(() => note = 'Number copied.');
                },
              ),
              FilledButton.icon(
                icon: const Icon(Icons.call_rounded, size: 18),
                label: const Text('Call'),
                onPressed: () async {
                  final ok = await callStoreSupport(phone);
                  if (!ok) setState(() => note = 'No calling app on this device. Dial the number from your phone.');
                },
              ),
            ],
          ],
        ),
      );
    },
  );
}
