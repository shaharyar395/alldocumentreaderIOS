import 'dart:async';
import 'dart:io';

import 'package:app_tracking_transparency/app_tracking_transparency.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

import 'ios_analytics.dart';

/// Google UMP, then Apple ATT, then one Mobile Ads start.
///
/// Set [enableEeaDebugTest] to true in a debug build and replace
/// [eeaTestDeviceId] with the hashed device id from the Xcode console
/// to preview the European form outside the EEA.
class ConsentService {
  ConsentService._();

  static final ConsentService instance = ConsentService._();

  /// Off unless a debug build is being used to preview the EEA form.
  static const enableEeaDebugTest = false;

  /// Paste the Xcode console test device hash here when [enableEeaDebugTest] is true.
  static const eeaTestDeviceId = 'TEST_DEVICE_HASHED_ID';

  static const _updateTimeout = Duration(seconds: 15);

  bool _sdkStarted = false;
  bool _askedTracking = false;
  bool mayRequestAds = false;
  Future<void>? _flight;

  /// Runs the consent sequence once. Later calls wait for the same run.
  Future<void> ensureReady() {
    final existing = _flight;
    if (existing != null) return existing;
    final run = _run();
    _flight = run;
    return run;
  }

  Future<bool> canRequestAds() async {
    try {
      return await ConsentInformation.instance.canRequestAds();
    } catch (error) {
      debugPrint('consent canRequestAds: $error');
      return false;
    }
  }

  Future<bool> isPrivacyOptionsRequired() async {
    try {
      final status = await ConsentInformation.instance.getPrivacyOptionsRequirementStatus();
      return status == PrivacyOptionsRequirementStatus.required;
    } catch (error) {
      debugPrint('consent privacy options: $error');
      return false;
    }
  }

  Future<void> showPrivacyOptionsForm() async {
    try {
      await ConsentForm.showPrivacyOptionsForm((_) {});
    } catch (error) {
      debugPrint('consent privacy form: $error');
    }
  }

  Future<void> _run() async {
    debugPrint('[UMP] start ${_stamp()}');
    await _waitUntilPresentable();
    final updated = await _updateConsent();
    final formResult = updated ? await _showFormIfRequired() : 'update failed or timed out, form not shown';
    debugPrint('[UMP] form finished/error=$formResult ${_stamp()}');
    debugPrint('[ATT] starting after UMP ${_stamp()}');
    await _requestTracking();
    debugPrint('[ADS] starting after ATT ${_stamp()}');
    await _startMobileAds();
    try {
      mayRequestAds = await ConsentInformation.instance.canRequestAds();
    } catch (error) {
      debugPrint('consent canRequestAds: $error');
      mayRequestAds = false;
    }
  }

  ConsentRequestParameters _parameters() {
    if (!kDebugMode || !enableEeaDebugTest) return ConsentRequestParameters();
    return ConsentRequestParameters(
      consentDebugSettings: ConsentDebugSettings(
        debugGeography: DebugGeography.debugGeographyEea,
        testIdentifiers: [eeaTestDeviceId],
      ),
    );
  }

  /// One frame after launch, then the app must be resumed, then one more frame so the
  /// iOS root view controller can present the form.
  Future<bool> _waitUntilPresentable() async {
    await _nextFrame();
    final resumed = await _whenActive(const Duration(seconds: 15));
    if (!resumed) {
      debugPrint('consent: app was not resumed, so the form was not presented');
      return false;
    }
    await _nextFrame();
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      debugPrint('consent: app left the foreground before the form');
      return false;
    }
    return true;
  }

  Future<void> _nextFrame() {
    final frame = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!frame.isCompleted) frame.complete();
    });
    return frame.future;
  }

  String _stamp() => DateTime.now().toIso8601String();

  Future<void> _logConsent(String when) async {
    try {
      final status = await ConsentInformation.instance.getConsentStatus();
      final form = await ConsentInformation.instance.isConsentFormAvailable();
      debugPrint('[UMP] $when status=$status available=$form ${_stamp()}');
    } catch (error) {
      debugPrint('[UMP] $when status read failed: $error ${_stamp()}');
    }
  }

  /// The network lookup. A slow VPN continues after 15 seconds instead of holding launch.
  /// Consent is never reset here.
  Future<bool> _updateConsent() async {
    await _logConsent('before update');
    final done = Completer<bool>();
    try {
      ConsentInformation.instance.requestConsentInfoUpdate(
        _parameters(),
        () {
          if (!done.isCompleted) done.complete(true);
        },
        (error) {
          debugPrint('[UMP] update errorCode=${error.errorCode} message=${error.message} ${_stamp()}');
          if (!done.isCompleted) done.complete(false);
        },
      );
      final ok = await done.future.timeout(_updateTimeout, onTimeout: () {
        debugPrint('[UMP] update timed out after 15s ${_stamp()}');
        return false;
      });
      await _logConsent('after update');
      return ok;
    } catch (error) {
      debugPrint('[UMP] update failed: $error ${_stamp()}');
      return false;
    }
  }

  /// Returns only after the form is dismissed, or after UMP reports that no form is shown.
  Future<String> _showFormIfRequired() async {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return 'not resumed, form not presented';
    }
    try {
      final form = await ConsentInformation.instance.isConsentFormAvailable();
      debugPrint('[UMP] before form available=$form ${_stamp()}');
      FormError? formError;
      await ConsentForm.loadAndShowConsentFormIfRequired((error) {
        formError = error;
      });
      if (formError != null) {
        return 'errorCode=${formError!.errorCode} message=${formError!.message}';
      }
      return form ? 'dismissed' : 'no form shown';
    } catch (error) {
      return 'failed: $error';
    }
  }

  /// ATT only after the consent form has closed, once, on the splash screen.
  /// Returns only after the person taps Allow or Ask App Not to Track.
  Future<void> _requestTracking() async {
    if (!Platform.isIOS || _askedTracking) return;
    _askedTracking = true;
    try {
      var status = await AppTrackingTransparency.trackingAuthorizationStatus;
      if (status != TrackingStatus.notDetermined) return;
      if (!await _whenActive(const Duration(seconds: 30))) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!await _whenActive(const Duration(seconds: 30))) return;
      final attempt = IosAnalytics.beginAsk('app_tracking');
      IosAnalytics.permission(
        type: 'app_tracking',
        status: 'prompt_shown',
        trigger: 'auto_on_launch',
        popup: 'system_dialog',
        attempt: attempt,
        feature: 'general_navigation',
        screen: 'splash',
      );
      status = await AppTrackingTransparency.requestTrackingAuthorization();
      while (status == TrackingStatus.notDetermined) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        status = await AppTrackingTransparency.trackingAuthorizationStatus;
      }
      IosAnalytics.permission(
        type: 'app_tracking',
        status: status == TrackingStatus.authorized
            ? 'granted'
            : (status == TrackingStatus.restricted ? 'permanently_denied' : 'denied'),
        trigger: 'auto_on_launch',
        popup: 'system_dialog',
        attempt: attempt,
        feature: 'general_navigation',
        screen: 'splash',
      );
    } catch (error) {
      debugPrint('tracking: $error');
    }
  }

  Future<bool> _whenActive(Duration limit) async {
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) return true;
    final active = Completer<bool>();
    final listener = AppLifecycleListener(
      onStateChange: (state) {
        if (state == AppLifecycleState.resumed && !active.isCompleted) active.complete(true);
      },
    );
    try {
      return await active.future.timeout(limit, onTimeout: () => false);
    } finally {
      listener.dispose();
    }
  }

  Future<void> _startMobileAds() async {
    if (_sdkStarted) return;
    try {
      await MobileAds.instance.initialize();
      _sdkStarted = true;
    } catch (error) {
      debugPrint('ads init: $error');
    }
  }
}
