# Razorpay Checkout (post-delivery tips) — rules from Razorpay's Android docs,
# so release (R8-shrunk) builds keep the SDK's callbacks.
-keepattributes *Annotation*
-dontwarn com.razorpay.**
-keep class com.razorpay.** {*;}
-optimizations !method/inlining/
-keepclasseswithmembers class * {
  public void onPayment*(...);
}
