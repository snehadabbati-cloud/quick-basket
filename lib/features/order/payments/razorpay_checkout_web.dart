import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import '../../../models/tip_models.dart';
import 'razorpay_checkout.dart';

RazorpayCheckout createCheckout() => _WebRazorpayCheckout();

/// window.Razorpay from https://checkout.razorpay.com/v1/checkout.js
/// (loaded in web/index.html).
@JS('Razorpay')
extension type _Razorpay._(JSObject _) implements JSObject {
  external factory _Razorpay(JSObject options);
  external void open();
  external void on(JSString event, JSFunction handler);
}

String? _str(JSObject? o, String key) {
  if (o == null) return null;
  final v = o.getProperty<JSAny?>(key.toJS);
  return v.isA<JSString>() ? (v as JSString).toDart : null;
}

/// Web: Razorpay's own Checkout script.
class _WebRazorpayCheckout implements RazorpayCheckout {
  @override
  Future<CheckoutResult> open(TipPaymentSession session, {required String description, String? contact, String? email}) async {
    if (!globalContext.has('Razorpay')) {
      return const CheckoutUnavailable('The payment page could not load. Check your connection and try again.');
    }
    final done = Completer<CheckoutResult>();
    String? lastError;
    void finish(CheckoutResult r) {
      if (!done.isCompleted) done.complete(r);
    }

    final options = checkoutOptions(session, description: description, contact: contact, email: email).jsify() as JSObject;
    options.setProperty(
      'handler'.toJS,
      ((JSObject r) => finish(CheckoutSuccess(
            paymentId: _str(r, 'razorpay_payment_id') ?? '',
            orderId: _str(r, 'razorpay_order_id') ?? session.razorpayOrderId,
            signature: _str(r, 'razorpay_signature') ?? '',
          ))).toJS,
    );
    final modal = JSObject();
    // Closing the window: cancelled, unless a payment attempt failed first.
    modal.setProperty('ondismiss'.toJS,
        (() => finish(lastError != null ? CheckoutFailed(lastError!) : const CheckoutCancelled())).toJS);
    options.setProperty('modal'.toJS, modal);

    try {
      final rzp = _Razorpay(options);
      // A failed attempt keeps the window open so the customer can retry.
      rzp.on('payment.failed'.toJS, ((JSObject r) {
        final err = r.getProperty<JSAny?>('error'.toJS);
        lastError = (err != null && err.isA<JSObject>() ? _str(err as JSObject, 'description') : null) ?? 'Payment failed.';
      }).toJS);
      rzp.open();
    } catch (e) {
      finish(CheckoutFailed('Could not open the payment screen: $e'));
    }
    return done.future;
  }
}
