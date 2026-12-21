import 'dart:async';

import 'package:flutter/services.dart';
import 'package:razorpay_flutter/razorpay_flutter.dart';

import '../../../models/tip_models.dart';
import 'razorpay_checkout.dart';

RazorpayCheckout createCheckout() => _NativeRazorpayCheckout();

/// Android / iOS: the official Razorpay SDK.
class _NativeRazorpayCheckout implements RazorpayCheckout {
  @override
  Future<CheckoutResult> open(TipPaymentSession session, {required String description, String? contact, String? email}) async {
    final razorpay = Razorpay();
    final done = Completer<CheckoutResult>();
    void finish(CheckoutResult r) {
      if (!done.isCompleted) done.complete(r);
    }

    razorpay.on(Razorpay.EVENT_PAYMENT_SUCCESS, (PaymentSuccessResponse r) {
      finish(CheckoutSuccess(paymentId: r.paymentId ?? '', orderId: r.orderId ?? session.razorpayOrderId, signature: r.signature ?? ''));
    });
    razorpay.on(Razorpay.EVENT_PAYMENT_ERROR, (PaymentFailureResponse r) {
      finish(r.code == Razorpay.PAYMENT_CANCELLED
          ? const CheckoutCancelled()
          : CheckoutFailed(r.message?.isNotEmpty == true ? r.message! : 'Payment failed.'));
    });
    razorpay.on(Razorpay.EVENT_EXTERNAL_WALLET, (ExternalWalletResponse r) {
      // External wallets complete outside the app; the server confirms the result.
      finish(CheckoutFailed('Finish the payment in ${r.walletName ?? 'your wallet app'}, then tap "Check payment".'));
    });

    try {
      razorpay.open(checkoutOptions(session, description: description, contact: contact, email: email));
    } on MissingPluginException {
      finish(const CheckoutUnavailable('Online tipping works in the Android, iOS and web apps.'));
    } catch (e) {
      finish(CheckoutFailed('Could not open the payment screen: $e'));
    }
    try {
      return await done.future;
    } finally {
      razorpay.clear();
    }
  }
}
