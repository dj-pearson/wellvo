# Extra rules for the full flavour, added to proguard-rules.pro.

# ============================================================
# Google Play Billing
# ============================================================
-keep class com.android.vending.billing.** { *; }
-keep class com.android.billingclient.** { *; }
