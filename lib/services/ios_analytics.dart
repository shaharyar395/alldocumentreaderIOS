import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:firebase_core/firebase_core.dart';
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

  /// Screen that the last `screen_exit` actually left. The next `screen_view` uses this as `previous_screen`.
  static String _lastExited = 'none';
  static bool _live = false;

  /// How the next screen was opened, taken from the tap that happened before it.
  static String _entryHint = '';

  /// Why the next paywall opened: crown, settings banner, locked tool, or a file-type offer.
  static String _paywallSlot = '';

  /// Last control tapped, kept when the screen changes. The one before it is [_buttonBefore].
  static String _button = 'none';
  static String _buttonBefore = 'none';

  static DateTime _screenAt = DateTime.now();
  static bool _opened = false;
  static bool _tutorialBegan = false;
  static final Map<String, DateTime> _featureAt = {};
  static final Map<String, List<String>> _steps = {};

  static String _checkoutCurrency = '';
  static String _checkoutOffer = 'standard_price';
  static String _subOffer = 'standard_price';
  static int _subTrialDays = 0;

  static String sanitize(String raw) {
    final cleaned = raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_]'), '_');
    if (cleaned.length <= 40) return cleaned;
    return cleaned.substring(0, 40);
  }

  static bool get _on => !kIsWeb && Platform.isIOS && !Platform.environment.containsKey('FLUTTER_TEST') && IosGrowth.ready;

  /// `free`, `trial_active`, `pro_monthly`, or `pro_yearly`. This app has no weekly plan.
  static String tierOf(AppSettings settings) {
    if (!settings.premium) return 'free';
    if (settings.subscriptionTrial) return 'trial_active';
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
    final entry = '${params['entry_method'] ?? 'none'}';
    final feature = params['feature_category']?.toString();
    final screenClass = params['screen_class']?.toString() ?? '';
    screenView(screen, entryMethod: entry, feature: feature, screenClass: screenClass);
  }

  static void screenView(String screen, {String entryMethod = 'none', String? feature, String screenClass = ''}) {
    final name = sanitize(screen);
    if (name.isEmpty) return;
    if (_live && name == currentScreen) return;
    final entry = _entryOf(entryMethod, name);
    if (_live && currentScreen != 'none' && currentScreen != name) {
      _emitExit(currentScreen, _exitKind(entry));
    }
    _opened = true;
    _live = true;
    previousScreen = _lastExited;
    currentScreen = name;
    featureCategory = feature == null || feature.isEmpty ? _featureFor(name) : sanitize(feature);
    _screenAt = DateTime.now();
    lastAction = 'none';
    final kind = screenClass.trim().isEmpty ? _classFor(name) : screenClass.trim();
    _sendScreen('screen_view', {
      'screen_name': name,
      'screen_class': kind,
      'previous_screen': previousScreen,
      'entry_method': entry,
      'feature_category': featureCategory,
    });
    // A paywall pushed on top of the page being opened must not take the events
    // that belong after that page's screen_view.
    if (name != 'premium' && name != 'start_trial') _flushOpen();
    if (name == 'premium' || name == 'start_trial') {
      final slot = _paywallSlot.isEmpty ? _paywallSlotFor(previousScreen) : _paywallSlot;
      _paywallSlot = '';
      viewPromotion(name: name == 'premium' ? 'premium_paywall' : 'start_trial_paywall', slot: slot);
    }
  }

  static void left([String? screen]) {
    final name = sanitize(screen ?? currentScreen);
    if (!_live || name.isEmpty || name != currentScreen) return;
    _emitExit(name, 'back_pressed');
  }

  /// One exit when the app really goes to the background.
  static void leaveApp() {
    if (!_live || currentScreen == 'none') return;
    _emitExit(currentScreen, 'app_minimized');
  }

  /// The screen is on screen again after [leaveApp]. Time on this visit starts over.
  static void resumeApp() {
    if (_live || currentScreen == 'none') return;
    _live = true;
    _screenAt = DateTime.now();
  }

  static void screenExit(String screen, {required String exitType}) {
    final name = sanitize(screen);
    if (!_live || name.isEmpty || name != currentScreen) return;
    _emitExit(name, _exitKind('', forced: exitType));
  }

  static void back(String screen) {
    select('btn_back', screen: screen);
    screenExit(screen, exitType: 'back_pressed');
  }

  /// `back_pressed` when they go back, `app_minimized` when the app backgrounds,
  /// `task_abandoned` when they leave a screen for another one or quit a tool mid-way.
  static String _exitKind(String entry, {String forced = ''}) {
    if (forced == 'app_minimized' || forced == 'back_pressed' || forced == 'task_abandoned') return forced;
    if (entry == 'back_button' || lastAction == 'btn_back') return 'back_pressed';
    return 'task_abandoned';
  }

  static void _emitExit(String screen, String exitType) {
    final name = sanitize(screen);
    if (!_live || name.isEmpty || name == 'none') return;
    _live = false;
    _lastExited = name;
    final spent = DateTime.now().difference(_screenAt).inSeconds;
    final action = lastAction.trim().isEmpty ? 'none' : lastAction;
    _event('screen_exit', {
      'screen_name': name,
      'exit_type': exitType,
      'time_spent_sec': spent < 0 ? 0 : spent,
      'last_action': action,
    });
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
    rememberAction(id);
    _touch(id);
    _rememberEntry(id);
    final where = sanitize(screen ?? currentScreen);
    const hubs = {'all_files', 'tools', 'settings', 'search'};
    final passed = feature == null || feature.isEmpty ? featureCategory : sanitize(feature);
    final category = hubs.contains(where.isEmpty ? 'none' : where) ? 'general_navigation' : (passed.isEmpty ? 'general_navigation' : passed);
    const types = {'button', 'bottom_tab', 'toggle', 'chip', 'card'};
    final type = types.contains(contentType) ? contentType : 'button';
    final picked = selectionValue.trim().isEmpty ? 'none' : selectionValue;
    _select(type, id, {
      'content_type': type,
      'item_id': id,
      'screen_name': where.isEmpty ? 'none' : where,
      'feature_category': category,
      'selection_value': _clip(picked),
    });
  }

  static void planSelected(String plan, String screen, {required String status}) {
    final id = planIdOf(plan);
    select(id == 'free' ? 'plan_none' : id, contentType: 'card', selectionValue: status, screen: screen, feature: 'premium');
  }

  static String _featureName(String feature) {
    final raw = sanitize(feature);
    const names = {
      'tool_templates': 'templates',
      'use_templates': 'templates',
      'tool_merge_pdf': 'merge_pdf',
      'tool_split_pdf': 'split_pdf',
    };
    return names[raw] ?? raw;
  }

  /// An ad or another event that belongs after the screen change of this open.
  static void beginOpen() {
    _holdOpen = true;
  }

  /// Sends anything still waiting. A no-op once [screenView] has already flushed this open.
  static void endOpen() {
    _flushOpen();
  }

  static void _flushOpen() {
    if (!_holdOpen && _heldFeature == null && _heldAfter.isEmpty) return;
    final feature = _heldFeature;
    final tail = List<void Function()>.from(_heldAfter);
    _heldFeature = null;
    _heldAfter.clear();
    _holdOpen = false;
    feature?.call();
    for (final send in tail) {
      send();
    }
  }

  static void _afterScreen(void Function() send) {
    if (!_holdOpen) {
      send();
      return;
    }
    _heldAfter.add(send);
  }

  static void featureStart(String feature, {String? source, bool afterScreen = false}) {
    final name = _featureName(feature);
    if (name.isEmpty || name == 'recycle_bin') return;
    final from = sanitize(source ?? '');
    final where = from.isEmpty ? sanitize(currentScreen) : from;
    if (where == 'tools' || where == 'templates') {
      _entryHint = 'tool_tile';
    } else if (where == 'viewer' || where.endsWith('_viewer')) {
      _entryHint = 'viewer';
    } else if (where == 'all_files' || where == 'settings' || where == 'search') {
      _entryHint = 'create_sheet';
    }
    featureCategory = name;
    _featureAt[name] = DateTime.now();
    _steps.remove(name);
    _touch(name);
    void send() {
      _event('feature_start', {
        'feature_category': name,
        'source_screen': where.isEmpty || where == 'none' ? 'none' : where,
      });
    }

    if (afterScreen) {
      _holdOpen = true;
      _heldFeature = send;
      return;
    }
    send();
  }

  static void featureStep(String feature, {required int step, required String name}) {
    _flushOpen();
    final category = _featureName(feature);
    final stepName = sanitize(name);
    if (category.isEmpty || stepName.isEmpty || step < 0) return;
    final done = _steps.putIfAbsent(category, () => []);
    if (done.contains(stepName)) return;
    done.add(stepName);
    featureCategory = category;
    _event('feature_step_progress', {
      'feature_category': category,
      'step_number': done.length,
      'step_name': stepName,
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
    var category = _featureName(feature);
    if (category.isEmpty) return;
    if (!_featureAt.containsKey(category)) {
      const editors = {'edit_text', 'annotate', 'add_text', 'sign', 'pdf_edit'};
      if (category == 'pdf_edit' || editors.contains(category)) {
        for (final key in editors) {
          if (_featureAt.containsKey(key)) {
            category = key;
            break;
          }
        }
      }
    }
    final outcome = switch (status) {
      'success' || 'failed' || 'cancelled' => status,
      _ => 'failed',
    };
    final finished = outcome == 'success' || outcome == 'cancelled';
    final began = finished ? _featureAt.remove(category) : _featureAt[category];
    if (finished) _steps.remove(category);
    final seconds = began == null ? 0 : DateTime.now().difference(began).inSeconds;
    const outputs = {'saved_to_device', 'shared_external', 'transfer_done', 'none'};
    final action = outcome == 'success' ? (outputs.contains(outputAction) ? outputAction : 'saved_to_device') : 'none';
    final types = switch (sanitize(dataTypes)) {
      'images' || 'photos' || 'photos_videos' => 'images',
      'mixed' => 'mixed',
      _ => 'documents',
    };
    final reason = outcome == 'success' ? 'none' : sanitize(errorReason.isEmpty ? 'none' : errorReason);
    _flushOpen();
    _event('feature_complete', {
      'feature_category': category,
      'status': outcome,
      'duration_sec': seconds < 0 ? 0 : seconds,
      'error_reason': reason.isEmpty ? 'none' : reason,
      'item_count': itemCount < 0 ? 0 : itemCount,
      'data_size_mb': sizeMb < 0 ? 0 : sizeMb,
      'output_action': action,
      'data_types': types,
    });
  }

  static void converted(String from, String to, {int itemCount = 1, double sizeMb = 0}) {
    final name = from == 'create' ? 'create_pdf' : '${from}_to_$to';
    final images = from == 'image' || from == 'scan';
    featureComplete(name, status: 'success', itemCount: itemCount, sizeMb: sizeMb, dataTypes: images ? 'images' : 'documents');
  }

  static void customAd({
    required String placement,
    required String status,
    required String format,
    String error = 'none',
    String? screen,
    String? feature,
  }) {
    final shown = status != 'not_ready';
    final where = sanitize(screen ?? currentScreen);
    final category = sanitize(feature ?? featureCategory);
    _afterScreen(() => _event('custom_ads', {
      'placement': _orNone(placement),
      'ad_status': shown ? 'shown' : 'not_ready',
      'ad_format': _orNone(format),
      'screen_name': where.isEmpty ? 'none' : where,
      'feature_category': category.isEmpty ? 'general_navigation' : category,
      'ad_network': 'admob',
      'error_code': shown ? 'none' : _adError(error),
    }));
  }

  static void adShown(
    String format, {
    String status = 'shown',
    String placement = '',
    String error = 'none',
    String? screen,
    String? feature,
  }) {
    customAd(
      placement: placement,
      status: status,
      format: format,
      error: error,
      screen: screen,
      feature: feature,
    );
  }

  static String _orNone(String value) {
    final cleaned = sanitize(value);
    return cleaned.isEmpty ? 'none' : cleaned;
  }

  /// `none` when the ad showed. A missing ad is `no_fill`. Anything else is the SDK code.
  static String _adError(String error) {
    if (error.isEmpty || error == 'none' || error == 'not_loaded' || error == 'no_fill' || error == '3') return 'no_fill';
    return sanitize(error);
  }

  /// Closing an ad is not a status on `custom_ads`.
  static void adClosed(String format) {}

  static final Map<String, int> _asks = {};
  static String _lastPermission = '';
  static DateTime _lastPermissionAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// While a screen or tool is opening, [feature_start], [permission_event] and [custom_ads]
  /// wait until [screen_exit] and [screen_view] have been sent.
  static bool _holdOpen = false;
  static void Function()? _heldFeature;
  static final List<void Function()> _heldAfter = [];

  /// 1 the first time this permission is asked, 2 if it is asked again after a denial.
  static int beginAsk(String type) {
    final key = sanitize(type);
    final next = (_asks[key] ?? 0) + 1;
    final attempt = next > 2 ? 2 : next;
    _asks[key] = attempt;
    return attempt;
  }

  static int currentAsk(String type) {
    final n = _asks[sanitize(type)] ?? 1;
    if (n < 1) return 1;
    return n > 2 ? 2 : n;
  }

  /// Photo (and any other) prompt reported from the iOS side at the moment the system dialog opens.
  static void noteNativePrompt(Object? raw) {
    if (raw is! Map) return;
    final type = raw['type']?.toString() ?? 'photos';
    final status = raw['status']?.toString() ?? 'prompt_shown';
    final attempt = status == 'prompt_shown' ? beginAsk(type) : currentAsk(type);
    permission(
      type: type,
      status: status,
      popup: raw['popup']?.toString() ?? 'system_dialog',
      trigger: raw['trigger']?.toString() ?? 'feature_click',
      attempt: attempt,
    );
  }

  static void permission({
    required String type,
    required String status,
    String popup = 'system_dialog',
    String trigger = 'auto_on_launch',
    int attempt = 1,
    String? screen,
    String? feature,
  }) {
    final kind = switch (sanitize(type)) {
      'photos' || 'photo' || 'photo_library' => 'storage_media',
      'notifications' || 'camera' || 'storage_media' || 'location' || 'microphone' || 'app_tracking' => sanitize(type),
      _ => sanitize(type),
    };
    final result = switch (status) {
      'granted' || 'authorized' || 'provisional' || 'limited' => 'granted',
      'prompt_shown' => 'prompt_shown',
      'permanently_denied' || 'restricted' => 'permanently_denied',
      'settings_redirect' => 'settings_redirect',
      _ => 'denied',
    };
    final popupType = switch (popup) {
      'custom_rationale' || 'system_dialog' || 'settings_redirect_popup' => popup,
      _ => trigger == 'settings' ? 'settings_redirect_popup' : 'system_dialog',
    };
    final source = switch (trigger) {
      'auto_on_launch' || 'feature_click' || 'rationale_popup' => trigger,
      _ => 'auto_on_launch',
    };
    final where = sanitize(screen ?? currentScreen);
    final category = sanitize(feature ?? (kind == 'notifications' ? 'general_navigation' : featureCategory));
    final tries = attempt < 1 ? 1 : (attempt > 2 ? 2 : attempt);
    final fingerprint = '$kind|$result|$popupType';
    final now = DateTime.now();
    if (fingerprint == _lastPermission && now.difference(_lastPermissionAt).inMilliseconds < 1500) return;
    _lastPermission = fingerprint;
    _lastPermissionAt = now;
    final params = <String, Object>{
      'permission_type': kind.isEmpty ? 'notifications' : kind,
      'permission_status': result,
      'screen_name': where.isEmpty ? 'none' : where,
      'feature_category': category.isEmpty ? 'general_navigation' : category,
      'trigger_source': source,
      'request_attempt': tries,
      'popup_type': popupType,
    };
    // Send now. A prompt on a screen that is already open (All files access) must not
    // wait for a later screen_view, or DebugView never receives it.
    if (!kIsWeb && Platform.isAndroid && !Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(_sendPermission(params));
      return;
    }
    _event('permission_event', params);
  }

  static Future<void> _sendPermission(Map<String, Object> params) async {
    if (Firebase.apps.isEmpty) return;
    final safe = _safe(params);
    try {
      await FirebaseAnalytics.instance.logEvent(name: 'permission_event', parameters: safe.isEmpty ? null : safe);
    } catch (error) {
      debugPrint('analytics permission_event: $error');
    }
  }

  static void tutorialBegin({String type = 'first_launch_intro'}) {
    if (_tutorialBegan || !_on) return;
    final kind = type == 'whats_new_update' ? 'whats_new_update' : 'first_launch_intro';
    _tutorialBegan = true;
    _panelAt = DateTime.now();
    _onboardingAt ??= _panelAt;
    FirebaseAnalytics.instance.logTutorialBegin(parameters: {'onboarding_type': kind}).catchError((Object error) {
      debugPrint('analytics tutorial_begin: $error');
    });
  }

  static DateTime _panelAt = DateTime.now();
  static DateTime? _onboardingAt;

  /// The clock for the onboarding panel now on screen.
  static void onboardingShown() {
    final now = DateTime.now();
    _panelAt = now;
    _onboardingAt ??= now;
  }

  static void onboardingStep({required int step, required String name, required String action}) {
    final spent = DateTime.now().difference(_panelAt).inSeconds;
    _panelAt = DateTime.now();
    const actions = {'viewed', 'next_clicked', 'swiped', 'skipped'};
    final move = actions.contains(action) ? action : 'next_clicked';
    final number = step < 1 ? 1 : (step > 4 ? 4 : step);
    _event('onboarding_step', {
      'step_number': number,
      'step_name': sanitize(name),
      'user_action': move,
      'time_spent_sec': spent < 0 ? 0 : spent,
    });
  }

  static void tutorialComplete({String status = 'completed_all_steps'}) {
    if (!_on) return;
    final kind = status == 'skipped_early' ? 'skipped_early' : 'completed_all_steps';
    final began = _onboardingAt ?? _panelAt;
    final spent = DateTime.now().difference(began).inSeconds;
    _onboardingAt = null;
    FirebaseAnalytics.instance.logTutorialComplete(parameters: {
      'completion_type': kind,
      'total_time_sec': spent < 0 ? 0 : spent,
    }).catchError((Object error) {
      debugPrint('analytics tutorial_complete: $error');
    });
  }

  /// Call just before opening Get Premium, so [view_promotion] keeps the real trigger.
  static void paywallFrom(String slot) {
    _paywallSlot = sanitize(slot);
  }

  static String _paywallSlotFor(String from) {
    return switch (from) {
      'tools' => 'tools_crown',
      'settings' => 'settings_crown',
      _ => 'home_crown',
    };
  }

  static void viewPromotion({required String name, required String slot}) {
    if (!_on) return;
    const paywalls = {'premium_paywall', 'start_trial_paywall', 'tool_unlock_paywall'};
    const slots = {
      'home_crown',
      'tools_crown',
      'settings_crown',
      'settings_banner',
      'locked_feature_gate',
      'open_file_type',
      'deep_link',
      'onboarding_flow',
    };
    final promotion = paywalls.contains(name) ? name : 'premium_paywall';
    final creative = slots.contains(slot) ? slot : _paywallSlotFor(previousScreen);
    FirebaseAnalytics.instance.logViewPromotion(
      promotionName: promotion,
      creativeSlot: creative,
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
    int trialDays = 0,
  }) {
    _subOffer = switch (offer) {
      'free_trial' => 'free_trial',
      'intro_discount' => 'intro_discount',
      _ => 'standard_price',
    };
    _subTrialDays = trialDays > 0 ? trialDays : 0;
    final id = planIdOf(itemId.isEmpty ? plan : itemId);
    if (id != 'pro_monthly' && id != 'pro_yearly') return;
    _checkoutCurrency = currency.trim().toUpperCase();
    _checkoutOffer = offer == 'free_trial' ? 'free_trial' : 'standard_price';
    _touch('begin_checkout');
    if (!_on) return;
    final code = _checkoutCurrency;
    final price = value < 0 ? 0.0 : value;
    final priced = code.isNotEmpty && price > 0;
    FirebaseAnalytics.instance.logBeginCheckout(
      value: priced ? price : null,
      currency: priced ? code : null,
      items: [AnalyticsEventItem(itemId: id, price: priced ? price : null, currency: priced ? code : null)],
      parameters: {
        'item_id': id,
        'screen_name': sanitize(screen),
        'offer_type': _checkoutOffer,
        'plan_id': id,
      },
    ).catchError((Object error) {
      debugPrint('analytics begin_checkout: $error');
    });
  }

  /// Store purchase. [transactionId] is the StoreKit id. No purchase token.
  /// `in_app_purchase` stays automatic. This only sends the recommended `purchase` event.
  static void recommendedPurchase({
    required String itemId,
    required double value,
    required String currency,
    String transactionId = '',
  }) {
    if (!_on) return;
    const products = {'yourdocs_ios_premium_yearly', 'yourdocs_ios_premium_monthly'};
    if (!products.contains(itemId)) return;
    final tx = transactionId.trim();
    if (!RegExp(r'^\d{1,64}$').hasMatch(tx)) return;
    final code = currency.trim().toUpperCase();
    final priced = RegExp(r'^[A-Z]{3}$').hasMatch(code);
    final price = value < 0 ? 0.0 : value;
    FirebaseAnalytics.instance.logPurchase(
      currency: priced ? code : null,
      value: priced ? price : null,
      transactionId: tx,
      items: [
        AnalyticsEventItem(
          itemId: itemId,
          price: priced ? price : null,
          currency: priced ? code : null,
        ),
      ],
      parameters: {
        'transaction_id': tx,
        'item_id': itemId,
        if (priced) 'value': price,
        if (priced) 'currency': code,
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
    subscriptionEvent(
      status: status,
      plan: plan,
      screen: screen,
      offer: _subOffer,
      trialDays: _subTrialDays,
      error: status == 'checkout_cancelled' ? 'user_canceled' : reason,
    );
  }

  static void subscriptionEvent({
    required String status,
    required String plan,
    required String screen,
    String offer = 'standard_price',
    int trialDays = 0,
    String? error,
  }) {
    const states = {'trial_started', 'checkout_cancelled', 'payment_failed', 'restored', 'expired'};
    if (!states.contains(status)) return;
    final planId = planIdOf(plan);
    if (planId != 'pro_monthly' && planId != 'pro_yearly') return;
    final where = sanitize(screen.isEmpty ? currentScreen : screen);
    _event('subscription_event', {
      'sub_status': status,
      'plan_id': planId,
      'offer_type': _offerType(offer, trialDays),
      'screen_name': where.isEmpty ? currentScreen : where,
      'billing_error_code': _billingCode(error, status),
    });
  }

  /// Trial length comes from StoreKit. This app has no fixed 3-day trial and no weekly plan.
  static String _offerType(String offer, int trialDays) {
    if (offer == 'intro_discount') return 'intro_discount';
    if (offer == 'free_trial' && trialDays > 0) return 'free_trial_${trialDays}d';
    if (offer == 'free_trial') return 'free_trial';
    return 'standard_price';
  }

  static void restoreResult(String screen, {required bool restored, required String reason, String plan = 'yearly'}) {
    if (!restored) return;
    subscriptionEvent(status: 'restored', plan: plan, screen: screen, error: 'none');
  }

  /// Last control the user tapped. [select] records it, and a tool button can record it too.
  static void rememberAction(String action) {
    final name = sanitize(action);
    if (name.isEmpty || name == _button) return;
    _buttonBefore = _button;
    _button = name;
  }

  static Future<void> appError(String area, String reason, {bool fatal = true, String? trigger}) {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return Future<void>.value();
    final failing = sanitize((trigger == null || trigger.trim().isEmpty) ? _button : trigger);
    final prior = failing == _button ? _buttonBefore : _button;
    final message = _errorMessage(reason);
    final where = currentScreen.trim().isEmpty ? 'none' : currentScreen;
    final feature = _errorFeature(area);
    return _emitAppError(
      category: _errorCategory(area, reason),
      code: _errorCode(reason),
      message: message,
      screen: where,
      feature: feature,
      trigger: failing.isEmpty ? 'none' : failing,
      previousScreen: previousScreen.trim().isEmpty ? 'none' : previousScreen,
      previousAction: prior.trim().isEmpty ? 'none' : prior,
      fatal: fatal,
    );
  }

  static Future<void> _emitAppError({
    required String category,
    required String code,
    required String message,
    required String screen,
    required String feature,
    required String trigger,
    required String previousScreen,
    required String previousAction,
    required bool fatal,
  }) async {
    final network = await _readNetwork();
    await _event('app_error', {
      'error_category': category,
      'error_code': code,
      'error_message': message,
      'screen_name': screen,
      'feature_category': feature,
      'trigger_action': trigger,
      'previous_screen': previousScreen,
      'previous_action': previousAction,
      'network_status': network,
      'is_fatal': fatal ? 'true' : 'false',
    });
  }

  /// Document tools, a local save, the store, or the network. This app does not transfer phones.
  static String _errorCategory(String area, String reason) {
    final name = sanitize(area);
    final why = sanitize(reason);
    if (name == 'push' || why.contains('network') || why.contains('timeout') || why.contains('socket')) return 'network_error';
    if (name == 'billing' || name == 'premium' || why.contains('billing') || why.contains('purchase')) return 'billing_error';
    if (name == 'templates' || why.contains('save') || why.contains('download') || why.contains('space') || why.contains('disk')) {
      return 'storage_error';
    }
    return 'file_processing_error';
  }

  static String _errorFeature(String area) {
    final name = sanitize(area);
    return switch (name) {
      'push' => 'notifications',
      'templates' || 'tool_templates' || 'use_templates' => 'templates',
      'merge_pdf' || 'tool_merge_pdf' => 'merge_pdf',
      'split_pdf' || 'tool_split_pdf' => 'split_pdf',
      'word_to_pdf' || 'ppt_to_pdf' || 'pdf_to_word' || 'image_to_pdf' || 'scan_to_pdf' || 'create_pdf' => name,
      _ => featureCategory,
    };
  }

  static String _errorCode(String reason) {
    final value = sanitize(reason);
    const codes = {
      'download_failed': 'ERR_DOWNLOAD_FAILED',
      'save_failed': 'ERR_SAVE_FAILED',
      'split_failed': 'ERR_SPLIT_FAILED',
      'merge_failed': 'ERR_MERGE_FAILED',
      'convert_failed': 'ERR_CONVERT_FAILED',
      'pdf_locked': 'ERR_PDF_LOCKED',
      'delivery_failed': 'ERR_PUSH_FAILED',
      'timeout': 'ERR_TIMEOUT',
      'no_space': 'ERR_NO_SPACE',
      'disk_full': 'ERR_NO_SPACE',
      'network': 'ERR_WIFI_LOST',
    };
    final known = codes[value];
    if (known != null) return known;
    if (value.contains('timeout')) return 'ERR_TIMEOUT';
    if (value.contains('space') || value.contains('disk')) return 'ERR_NO_SPACE';
    if (value.contains('network') || value.contains('socket') || value.contains('offline')) return 'ERR_WIFI_LOST';
    if (value.contains('http_500')) return 'HTTP_500';
    if (value.isEmpty) return 'ERR_UNKNOWN';
    final code = 'ERR_${value.toUpperCase()}';
    return code.length <= 40 ? code : code.substring(0, 40);
  }

  /// Short technical reason. File paths, links, and email addresses are removed.
  static String _errorMessage(String reason) {
    var text = reason.replaceAll('\n', ' ').trim();
    text = text.replaceAll(RegExp(r'[A-Za-z]:\\[^\s]+'), '');
    text = text.replaceAll(RegExp(r'(?:file://)?/(?:[^\s/]+/)+[^\s]*'), '');
    text = text.replaceAll(RegExp(r'\b[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}\b'), '');
    text = text.replaceAll(RegExp(r'https?://\S+'), '');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return 'unknown';
    return _clip(text);
  }

  /// iOS interface names: en* is Wi-Fi, pdp_ip* is cellular, bridge* is a personal hotspot.
  static Future<String> _readNetwork() async {
    try {
      final interfaces = await NetworkInterface.list(includeLoopback: false);
      var wifi = false;
      var cellular = false;
      var hotspot = false;
      for (final interface in interfaces) {
        final usable = interface.addresses.any((address) => !address.isLoopback && address.rawAddress.isNotEmpty);
        if (!usable) continue;
        final name = interface.name.toLowerCase();
        if (name.contains('pdp_ip') || name.contains('cellular')) {
          cellular = true;
        } else if (name.contains('bridge')) {
          hotspot = true;
        } else if (name.startsWith('en')) {
          wifi = true;
        }
      }
      if (wifi) return 'wifi';
      if (hotspot) return 'hotspot';
      if (cellular) return 'mobile_data';
      return 'offline';
    } catch (_) {
      return 'offline';
    }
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

  /// Arrival methods this app actually has. Anything else (a file source, for example) is not one.
  static const _entries = {
    'cold_start',
    'bottom_nav',
    'back_button',
    'home_card',
    'tool_tile',
    'create_sheet',
    'deep_link',
    'file_open',
    'settings_row',
    'premium',
    'button',
    'viewer',
  };

  static String _entryOf(String requested, String screen) {
    final asked = sanitize(requested);
    if (_entries.contains(asked)) {
      _entryHint = '';
      return asked;
    }
    if (_entryHint.isNotEmpty) {
      final hint = _entryHint;
      _entryHint = '';
      return hint;
    }
    if (!_opened) return 'cold_start';
    if (screen.endsWith('_viewer')) return 'file_open';
    return 'none';
  }

  /// The tap that opens the next screen. Other taps stay out of `entry_method`.
  static void _rememberEntry(String id) {
    if (id.startsWith('file_type_') || id == 'continue_reading' || id == 'recently_added') {
      _entryHint = 'home_card';
    } else if (id == 'btn_back') {
      _entryHint = 'back_button';
    } else if (id == 'settings_faq' || id == 'settings_language' || id == 'settings_feedback_or_suggestion' || id == 'settings_terms_of_use') {
      _entryHint = 'settings_row';
    } else if (id == 'premium' || id == 'remove_ads') {
      _entryHint = 'premium';
    } else if (id == 'search') {
      _entryHint = 'button';
    }
  }

  /// Widget that owns the screen. File lists and viewers stay `general_navigation`.
  static String _classFor(String screen) {
    if (screen == 'splash') return 'SplashPage';
    if (screen == 'language') return 'LanguagePage';
    if (screen == 'onboarding') return 'OnboardingPage';
    if (screen == 'welcome_back') return 'WelcomeBackPage';
    if (screen == 'all_files') return 'HomeTab';
    if (screen == 'tools') return 'ToolsTab';
    if (screen == 'settings') return 'SettingsTab';
    if (screen == 'search') return 'SearchPage';
    if (screen == 'directories_list') return 'DirectoriesPage';
    if (screen == 'storage_browser') return 'StorageBrowserPage';
    if (screen.endsWith('_list')) return 'FileListPage';
    if (screen == 'image_viewer') return 'ImageViewer';
    if (screen.endsWith('_viewer')) return 'ReaderPage';
    if (screen == 'image_source') return 'ScanFlow';
    if (screen == 'word_to_pdf' || screen == 'ppt_to_pdf' || screen == 'pdf_to_word') return 'ConvertPreviewPage';
    if (screen == 'image_to_pdf' || screen == 'scan_to_pdf_pages') return 'ImagePdfPage';
    if (screen == 'scan_to_pdf' || screen == 'image_to_pdf_scan_edit') return 'ScanEditPage';
    if (screen == 'create_pdf') return 'BlankPagesPage';
    if (screen == 'merge_pdf') return 'MergePage';
    if (screen == 'split_pdf') return 'SplitPage';
    if (screen == 'templates') return 'TemplatesPage';
    if (screen.endsWith('_editor')) return 'TemplateEditorPage';
    if (screen.endsWith('_result')) return 'SuccessPage';
    if (screen == 'pdf_edit') return 'MarkupPage';
    if (screen == 'manage_pages') return 'ManagePagesPage';
    if (screen == 'signature_pad') return 'SignaturePad';
    if (screen == 'premium') return 'PremiumPage';
    if (screen == 'start_trial') return 'StartTrialPage';
    if (screen == 'feedback') return 'FeedbackPage';
    if (screen == 'faq') return 'FaqPage';
    if (screen == 'terms') return 'TermsPage';
    return screen;
  }

  static String _featureFor(String screen) {
    if (screen.contains('premium') || screen == 'start_trial' || screen == 'tool_unlock') return 'premium';
    if (screen.contains('image_to_pdf') || screen == 'image_source') return 'image_to_pdf';
    if (screen.contains('scan_to_pdf') || screen.contains('scan')) return 'scan_to_pdf';
    if (screen.contains('merge')) return 'merge_pdf';
    if (screen.contains('split')) return 'split_pdf';
    if (screen.contains('template') || screen.endsWith('_editor')) return 'templates';
    if (screen == 'pdf_edit' || screen == 'signature_pad' || screen == 'manage_pages') return 'pdf_edit';
    if (screen == 'word_to_pdf' || screen == 'pdf_to_word' || screen == 'ppt_to_pdf' || screen == 'create_pdf' || screen.endsWith('_result')) {
      return 'convert';
    }
    if (screen == 'tools') return 'tools';
    if (screen == 'settings' || screen == 'feedback' || screen == 'faq' || screen == 'terms') return 'settings';
    return 'general_navigation';
  }

  static String _billingCode(String? reason, String status) {
    if (status == 'checkout_cancelled') return 'user_canceled';
    if (status == 'trial_started' || status == 'restored' || status == 'expired') return 'none';
    final value = (reason ?? '').toLowerCase();
    if (value.contains('cancel')) return 'user_canceled';
    if (value.contains('unavailable') || value.contains('network') || value.contains('store')) return 'billing_unavailable';
    if (value.contains('already') || value.contains('owned') || value.contains('plan_not_changed')) return 'item_already_owned';
    if (value == 'unverified') return 'unverified';
    return 'payment_failed';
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

  static Future<void> _event(String name, Map<String, Object> params) async {
    if (!_on) return;
    final safeName = sanitize(name);
    if (safeName.isEmpty) return;
    final safe = _safe(params);
    try {
      await FirebaseAnalytics.instance.logEvent(name: safeName, parameters: safe.isEmpty ? null : safe);
    } catch (error) {
      debugPrint('analytics $safeName: $error');
    }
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
