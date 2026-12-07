import 'dart:io';
import 'dart:math';

import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/settings/app_settings.dart';
import 'ios_growth.dart';

/// iOS Firebase Analytics for Debug View.
///
/// Automatic screen reporting stays off. These events are sent by hand, with this app's
/// screens, AdMob, and yearly / monthly plans. Notification delivery events still use
/// their own names; they are not part of this set.
class IosAnalytics {
  IosAnalytics._();

  static String currentScreen = 'none';
  static String previousScreen = 'none';
  static String lastAction = 'none';
  static String previousAction = 'none';
  static String featureCategory = 'general_navigation';

  static DateTime _screenAt = DateTime.now();
  static bool _opened = false;
  static bool _featureOpen = false;
  static bool _tutorialBegan = false;
  static final Map<String, DateTime> _featureAt = {};

  static String? _checkoutItem;
  static String _checkoutCurrency = '';
  static String _checkoutOffer = 'standard_price';

  static String sanitize(String raw) {
    final cleaned = raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_]'), '_');
    if (cleaned.length <= 40) return cleaned;
    return cleaned.substring(0, 40);
  }

  static bool get _on => !kIsWeb && Platform.isIOS && !Platform.environment.containsKey('FLUTTER_TEST') && IosGrowth.ready;

  /// `free`, `pro_monthly`, or `pro_yearly`. This app has no weekly plan.
  static String tierOf(AppSettings settings) {
    if (!settings.premium) return 'free';
    final plan = settings.subscriptionPlan.toLowerCase();
    if (plan.contains('month')) return 'pro_monthly';
    return 'pro_yearly';
  }

  static String planIdOf(String plan) {
    final value = plan.toLowerCase();
    if (value.contains('month')) return 'pro_monthly';
    if (value.contains('year') || value == 'pro') return 'pro_yearly';
    return 'free';
  }

  static Future<void> bindUser(AppSettings settings) async {
    if (!_on) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      var id = prefs.getString('install_id') ?? '';
      if (id.isEmpty) {
        id = _uuid();
        await prefs.setString('install_id', id);
      }
      await FirebaseAnalytics.instance.setUserId(id: id);
      final paying = settings.premium;
      final tier = tierOf(settings);
      final language = settings.languageSystem ? 'system' : settings.languageTag;
      await FirebaseAnalytics.instance.setUserProperty(name: 'subscription_tier', value: tier);
      await FirebaseAnalytics.instance.setUserProperty(name: 'is_paying_user', value: paying ? 'true' : 'false');
      await FirebaseAnalytics.instance.setUserProperty(name: 'user_type', value: paying ? 'pro' : 'free');
      await FirebaseAnalytics.instance.setUserProperty(name: 'subscription_plan', value: paying ? planIdOf(settings.subscriptionPlan) : 'free');
      await FirebaseAnalytics.instance.setUserProperty(name: 'app_language', value: language.length > 36 ? language.substring(0, 36) : language);
    } catch (error) {
      debugPrint('analytics user: $error');
    }
  }

  static void activate(String screen, [Map<String, Object> params = const {}]) {
    final entry = '${params['entry_method'] ?? params['source'] ?? 'none'}';
    final feature = params['feature_category']?.toString();
    screenView(screen, entryMethod: entry, feature: feature);
  }

  static void screenView(String screen, {String entryMethod = 'none', String? feature, String screenClass = ''}) {
    final name = sanitize(screen);
    if (name.isEmpty) return;
    final entry = entryMethod == 'none' && !_opened && name == 'splash' ? 'cold_start' : (entryMethod.isEmpty ? 'none' : entryMethod);
    _opened = true;
    if (currentScreen != name) previousScreen = currentScreen == 'none' ? 'none' : currentScreen;
    currentScreen = name;
    featureCategory = feature == null || feature.isEmpty ? _featureFor(name) : sanitize(feature);
    _screenAt = DateTime.now();
    _sendScreen('screen_view', {
      'screen_name': name,
      'screen_class': screenClass.isEmpty ? name : sanitize(screenClass),
      'previous_screen': previousScreen,
      'entry_method': sanitize(entry),
      'feature_category': featureCategory,
    });
    if (name == 'premium' || name == 'start_trial') {
      viewPromotion(name: name == 'premium' ? 'premium_paywall' : 'start_trial_paywall', slot: name);
    }
  }

  static void left([String? screen]) {
    screenExit(screen ?? currentScreen, exitType: _featureOpen ? 'task_abandoned' : 'navigated');
  }

  /// One exit when the app really goes to the background.
  static void leaveApp() {
    screenExit(currentScreen, exitType: 'app_minimized');
  }

  static void screenExit(String screen, {required String exitType}) {
    final name = sanitize(screen);
    if (name.isEmpty) return;
    final spent = DateTime.now().difference(_screenAt).inSeconds;
    if (exitType == 'task_abandoned') _featureOpen = false;
    _event('screen_exit', {
      'screen_name': name,
      'exit_type': exitType,
      'time_spent_sec': spent < 0 ? 0 : spent,
      'last_action': lastAction,
    });
  }

  static void back(String screen) {
    select('btn_back', screen: screen);
    screenExit(screen, exitType: 'back_pressed');
  }

  static void select(
    String itemId, {
    String contentType = 'button',
    String selectionValue = 'none',
    String? screen,
    String? feature,
  }) {
    final id = sanitize(itemId);
    if (id.isEmpty) return;
    _touch(id);
    final where = sanitize(screen ?? currentScreen);
    _select(contentType, id, {
      'screen_name': where.isEmpty ? 'none' : where,
      'feature_category': feature == null || feature.isEmpty ? featureCategory : sanitize(feature),
      'selection_value': _clip(selectionValue),
    });
  }

  static void planSelected(String plan, String screen, {required String status}) {
    final id = planIdOf(plan);
    select(id == 'free' ? 'plan_none' : id, contentType: 'card', selectionValue: status, screen: screen, feature: 'premium');
  }

  static void featureStart(String feature, {String? source}) {
    final name = sanitize(feature);
    if (name.isEmpty) return;
    featureCategory = name;
    _featureOpen = true;
    _featureAt[name] = DateTime.now();
    _touch(name);
    _event('feature_start', {
      'feature_category': name,
      'source_screen': sanitize(source ?? currentScreen),
    });
  }

  static void featureStep(String feature, {required int step, required String name}) {
    final category = sanitize(feature);
    if (category.isEmpty) return;
    featureCategory = category;
    _touch(name);
    _event('feature_step_progress', {
      'feature_category': category,
      'step_number': step < 1 ? 1 : step,
      'step_name': sanitize(name),
    });
  }

  static void featureComplete(
    String feature, {
    required String status,
    int itemCount = 1,
    double sizeMb = 0,
    String outputAction = 'saved_to_device',
    String dataTypes = 'documents',
    String errorReason = 'none',
  }) {
    final category = sanitize(feature);
    if (category.isEmpty) return;
    final began = _featureAt.remove(category);
    _featureOpen = _featureAt.isNotEmpty;
    final seconds = began == null ? 0 : DateTime.now().difference(began).inSeconds;
    _touch(status);
    _event('feature_complete', {
      'feature_category': category,
      'status': status,
      'duration_sec': seconds < 0 ? 0 : seconds,
      'error_reason': errorReason.isEmpty ? 'none' : sanitize(errorReason),
      'item_count': itemCount < 0 ? 0 : itemCount,
      'data_size_mb': sizeMb < 0 ? 0 : sizeMb,
      'output_action': outputAction,
      'data_types': dataTypes,
    });
  }

  static void converted(String from, String to) {
    final images = from == 'image' || from == 'scan' || to == 'image';
    featureComplete(
      '${from}_to_$to',
      status: 'success',
      dataTypes: images ? 'images' : 'documents',
    );
  }

  static void customAd({
    required String placement,
    required String status,
    required String format,
    String error = 'none',
    String? screen,
    String? feature,
  }) {
    _event('custom_ads', {
      'ad_placement': sanitize(placement),
      'ad_status': status == 'not_ready' ? 'not_ready' : 'shown',
      'ad_format': sanitize(format),
      'ad_network': 'admob',
      'screen_name': sanitize(screen ?? currentScreen),
      'feature_category': sanitize(feature ?? featureCategory),
      'error_code': error.isEmpty ? 'none' : sanitize(error),
    });
  }

  static void adShown(String format, {String status = 'shown', String placement = '', String error = 'none'}) {
    customAd(
      placement: placement.isEmpty ? format : placement,
      status: status,
      format: format,
      error: error,
    );
  }

  /// Closing an ad is not a status on `custom_ads`.
  static void adClosed(String format) {}

  static void permission({
    required String type,
    required String status,
    String popup = 'system_dialog',
    String trigger = 'auto_on_launch',
    int attempt = 1,
  }) {
    final result = switch (status) {
      'granted' || 'authorized' || 'provisional' => 'granted',
      'permanently_denied' || 'restricted' => 'permanently_denied',
      _ => 'denied',
    };
    _event('permission_event', {
      'permission_type': sanitize(type),
      'permission_status': result,
      'popup_type': popup,
      'trigger_source': trigger,
      'request_attempt': attempt < 1 ? 1 : attempt,
    });
  }

  static void tutorialBegin({String type = 'first_launch_intro'}) {
    if (_tutorialBegan) return;
    _tutorialBegan = true;
    _panelAt = DateTime.now();
    _event('tutorial_begin', {'onboarding_type': type});
  }

  static DateTime _panelAt = DateTime.now();

  static void onboardingStep({required int step, required String name, required String action}) {
    final spent = DateTime.now().difference(_panelAt).inSeconds;
    _panelAt = DateTime.now();
    _event('onboarding_step', {
      'step_number': step < 1 ? 1 : step,
      'step_name': sanitize(name),
      'user_action': action,
      'time_spent_sec': spent < 0 ? 0 : spent,
    });
  }

  static void tutorialComplete({String status = 'completed_all_steps'}) {
    _event('tutorial_complete', {'completion_status': status});
  }

  static void viewPromotion({required String name, required String slot}) {
    if (!_on) return;
    FirebaseAnalytics.instance.logViewPromotion(
      promotionName: _clip(name),
      creativeSlot: _clip(slot),
    ).catchError((Object error) {
      debugPrint('analytics view_promotion: $error');
    });
  }

  static void purchaseStart({
    required String plan,
    required String screen,
    String itemId = '',
    double value = 0,
    String currency = '',
    String offer = 'standard_price',
  }) {
    final id = itemId.isEmpty ? planIdOf(plan) : itemId;
    _checkoutItem = id;
    _checkoutCurrency = currency.trim();
    _checkoutOffer = offer == 'free_trial' ? 'free_trial' : 'standard_price';
    _touch('begin_checkout');
    if (!_on) return;
    final code = _checkoutCurrency;
    FirebaseAnalytics.instance.logBeginCheckout(
      value: code.isEmpty ? null : value,
      currency: code.isEmpty ? null : _clip(code),
      items: [AnalyticsEventItem(itemId: _clip(id))],
      parameters: {
        'screen_name': sanitize(screen),
        'offer_type': _checkoutOffer,
        'plan_id': planIdOf(plan),
      },
    ).catchError((Object error) {
      debugPrint('analytics begin_checkout: $error');
    });
  }

  /// Store purchase. [transactionId] is the StoreKit id. No purchase token.
  static void recommendedPurchase({
    required String itemId,
    required double value,
    required String currency,
    String transactionId = '',
  }) {
    if (!_on) return;
    final id = itemId.isEmpty ? (_checkoutItem ?? 'none') : itemId;
    final code = currency.trim().isEmpty ? _checkoutCurrency : currency.trim();
    final tx = transactionId.trim();
    FirebaseAnalytics.instance.logPurchase(
      currency: code.isEmpty ? null : _clip(code),
      value: code.isEmpty ? null : value,
      transactionId: tx.isEmpty ? null : _clip(tx),
      items: [AnalyticsEventItem(itemId: _clip(id))],
      parameters: {
        'plan_id': id.contains('month') ? 'pro_monthly' : 'pro_yearly',
        'offer_type': _checkoutOffer,
      },
    ).catchError((Object error) {
      debugPrint('analytics purchase: $error');
    });
  }

  static void purchaseFinished({
    required String plan,
    required String screen,
    required String outcome,
    String? reason,
  }) {
    final status = switch (outcome) {
      'success' => _checkoutOffer == 'free_trial' ? 'trial_started' : '',
      'canceled' => 'checkout_cancelled',
      'pending' => '',
      _ => 'payment_failed',
    };
    if (status.isEmpty) return;
    subscriptionEvent(status: status, plan: plan, screen: screen, offer: _checkoutOffer, error: reason);
  }

  static void subscriptionEvent({
    required String status,
    required String plan,
    required String screen,
    String offer = 'standard_price',
    String? error,
  }) {
    _event('subscription_event', {
      'sub_status': status,
      'plan_id': planIdOf(plan),
      'offer_type': offer == 'free_trial' ? 'free_trial' : 'standard_price',
      'screen_name': sanitize(screen),
      'billing_error_code': _billingCode(error),
    });
  }

  static void restoreResult(String screen, {required bool restored, required String reason, String plan = 'yearly'}) {
    if (!restored) return;
    subscriptionEvent(status: 'restored', plan: plan, screen: screen, error: 'none');
  }

  static void appError(String area, String reason) {
    final message = _clip(reason.replaceAll(RegExp(r'[/\\][^\s]*'), '').replaceAll('\n', ' ').trim());
    _event('app_error', {
      'error_category': sanitize(area),
      'error_code': sanitize(reason.isEmpty ? 'unknown' : reason),
      'error_message': message.isEmpty ? 'none' : message,
      'screen_name': currentScreen,
      'feature_category': featureCategory,
      'trigger_action': lastAction,
      'previous_screen': previousScreen,
      'previous_action': previousAction,
      'network_status': 'unknown',
      'is_fatal': 'false',
    });
  }

  /// GA4 recommended `search`. The query is sent only on this event.
  static void searched(String term, int count) {
    if (!_on) return;
    final query = term.trim();
    if (query.isEmpty) return;
    FirebaseAnalytics.instance.logSearch(searchTerm: _clip(query), parameters: {'result_count': count}).catchError((Object error) {
      debugPrint('analytics search: $error');
    });
  }

  /// GA4 recommended `share`.
  static void shared({required String contentType, required int count}) {
    if (!_on) return;
    final type = sanitize(contentType);
    FirebaseAnalytics.instance.logShare(
      contentType: type,
      itemId: type,
      method: 'system',
      parameters: {'count': count},
    ).catchError((Object error) {
      debugPrint('analytics share: $error');
    });
  }

  /// Notification delivery only (`notification_scheduled`, `notification_received`, and the rest).
  /// Permission prompts go through [permission].
  static void log(String event, [Map<String, Object> params = const {}]) {
    if (!event.startsWith('notification_')) return;
    if (event.startsWith('notification_permission_') || event == 'notification_settings_changed') return;
    _event(event, params);
  }

  static String _featureFor(String screen) {
    if (screen.contains('premium') || screen == 'start_trial') return 'premium';
    if (screen.contains('image_to_pdf') || screen.contains('scan')) return 'scan_to_pdf';
    if (screen.contains('merge')) return 'merge_pdf';
    if (screen.contains('split')) return 'split_pdf';
    if (screen.contains('template')) return 'templates';
    if (screen.contains('pdf_edit') || screen.contains('signature') || screen.contains('manage_pages')) return 'pdf_edit';
    if (screen.contains('word') || screen.contains('ppt') || screen.contains('create_pdf') || screen.contains('convert')) return 'convert';
    if (screen == 'tools') return 'tools';
    if (screen == 'settings' || screen == 'feedback' || screen == 'faq' || screen == 'terms') return 'settings';
    return 'general_navigation';
  }

  static String _billingCode(String? reason) {
    final value = (reason ?? '').toLowerCase();
    if (value.isEmpty || value == 'none' || value == 'success') return 'none';
    if (value.contains('cancel')) return 'user_canceled';
    if (value.contains('unavailable') || value.contains('store')) return 'billing_unavailable';
    if (value.contains('already') || value.contains('owned') || value.contains('plan_not_changed')) return 'item_already_owned';
    return sanitize(value);
  }

  static void _touch(String action) {
    final name = sanitize(action);
    if (name.isEmpty || name == lastAction) return;
    previousAction = lastAction;
    lastAction = name;
  }

  static void _sendScreen(String name, Map<String, Object> params) {
    if (!_on) return;
    FirebaseAnalytics.instance.logScreenView(
      screenName: '${params['screen_name']}',
      screenClass: '${params['screen_class']}',
      parameters: _safe(params),
    ).catchError((Object error) {
      debugPrint('analytics $name: $error');
    });
  }

  static void _select(String contentType, String itemId, Map<String, Object> params) {
    if (!_on) return;
    FirebaseAnalytics.instance.logSelectContent(
      contentType: _clip(contentType),
      itemId: _clip(itemId),
      parameters: _safe(params),
    ).catchError((Object error) {
      debugPrint('analytics select_content: $error');
    });
  }

  static void _event(String name, Map<String, Object> params) {
    if (!_on) return;
    final safeName = sanitize(name);
    if (safeName.isEmpty) return;
    final safe = _safe(params);
    FirebaseAnalytics.instance.logEvent(name: safeName, parameters: safe.isEmpty ? null : safe).catchError((Object error) {
      debugPrint('analytics $safeName: $error');
    });
  }

  static Map<String, Object> _safe(Map<String, Object> params) {
    final safe = <String, Object>{};
    params.forEach((key, value) {
      final k = sanitize(key);
      if (k.isEmpty) return;
      if (value is num) {
        safe[k] = value;
        return;
      }
      final text = _clip(value.toString());
      if (text.isNotEmpty) safe[k] = text;
    });
    return safe;
  }

  static String _clip(String text) {
    final clean = text.replaceAll('\n', ' ').trim();
    if (clean.length <= 100) return clean;
    return clean.substring(0, 100);
  }

  static String _uuid() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }
}

/// Logs [name] while this state is on screen, and the matching screen exit when it goes away.
mixin IosScreenTrack<T extends StatefulWidget> on State<T> {
  String get iosScreenName;
  Map<String, Object> get iosScreenParams => const {};
  bool _iosShown = false;

  void iosShowScreen() {
    if (_iosShown) return;
    _iosShown = true;
    IosAnalytics.activate(iosScreenName, iosScreenParams);
  }

  void iosLeaveScreen() {
    if (!_iosShown) return;
    _iosShown = false;
    IosAnalytics.left(iosScreenName);
  }

  @override
  void dispose() {
    iosLeaveScreen();
    super.dispose();
  }
}
