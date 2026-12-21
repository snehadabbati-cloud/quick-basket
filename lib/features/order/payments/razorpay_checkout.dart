import '../../../models/tip_models.dart';
import 'razorpay_checkout_mobile.dart' if (dart.library.js_interop) 'razorpay_checkout_web.dart' as impl;

/// What happened in Razorpay Checkout. This is only the app's view; the
/// server re-checks every payment with Razorpay before anything counts.
sealed class CheckoutResult {
  const CheckoutResult();
}

class CheckoutSuccess extends CheckoutResult {
  final String paymentId;
  final String orderId;
  final String signature;
  const CheckoutSuccess({required this.paymentId, required this.orderId, required this.signature});
}

class CheckoutFailed extends CheckoutResult {
  final String message;
  const CheckoutFailed(this.message);
}

class CheckoutCancelled extends CheckoutResult {
  const CheckoutCancelled();
}

class CheckoutUnavailable extends CheckoutResult {
  final String message;
  const CheckoutUnavailable(this.message);
}

/// Opens Razorpay Checkout: checkout.js on the web, the native SDK
/// (razorpay_flutter) on Android and iOS.
abstract class RazorpayCheckout {
  Future<CheckoutResult> open(
    TipPaymentSession session, {
    required String description,
    String? contact,
    String? email,
  });

  static RazorpayCheckout platform() => impl.createCheckout();
}

/// Checkout options shared by both platforms.
/// Indian mobile number as Razorpay expects it (+91 and 10 digits starting
/// 6-9), or null when [raw] isn't one. Supabase stores phones as
/// "91XXXXXXXXXX", which Razorpay rejects as invalid.
String? razorpayContact(String? raw) {
  final d = (raw ?? '').replaceAll(RegExp(r'\D'), '');
  final ten = d.length == 12 && d.startsWith('91') ? d.substring(2) : d;
  return RegExp(r'^[6-9]\d{9}$').hasMatch(ten) ? '+91$ten' : null;
}

/// Email to prefill, or null when it isn't a real-looking address.
String? razorpayEmail(String? raw) {
  final e = (raw ?? '').trim();
  return RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(e) ? e : null;
}

Map<String, dynamic> checkoutOptions(TipPaymentSession s, {required String description, String? contact, String? email}) {
  final phone = razorpayContact(contact);
  final mail = razorpayEmail(email);
  return {
      'key': s.keyId,
      'order_id': s.razorpayOrderId,
      'amount': s.amountPaise,
      'currency': s.currency,
      'name': 'Quick Basket',
      'description': s.testMode ? '$description (TEST MODE)' : description,
      'prefill': {
        if (phone != null) 'contact': phone,
        if (mail != null) 'email': mail,
      },
      'notes': {'purpose': 'post_delivery_tip', 'tip_id': s.tipId},
      'theme': {'color': '#0C831F'},
    };
}
