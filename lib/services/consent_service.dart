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
    final presentable = await _waitUntilPresentable();
    final updated = presentable && await _updateConsent();
    if (updated) {
      await _showFormIfRequired();
    } else {
      debugPrint('consent: form skipped after the update did not finish; continuing to ATT and Mobile Ads');
    }
    await _requestTracking();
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

  Future<void> _logConsent(String when) async {
    try {
      final status = await ConsentInformation.instance.getConsentStatus();
      final form = await ConsentInformation.instance.isConsentFormAvailable();
      debugPrint('consent $when consentStatus=$status isConsentFormAvailable=$form');
    } catch (error) {
      debugPrint('consent $when status read failed: $error');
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
          debugPrint('consent update errorCode=${error.errorCode} message=${error.message}');
          if (!done.isCompleted) done.complete(false);
        },
      );
      final ok = await done.future.timeout(_updateTimeout, onTimeout: () {
        debugPrint('consent update timed out after 15s');
        return false;
      });
      await _logConsent('after update');
      return ok;
    } catch (error) {
      debugPrint('consent update failed: $error');
      return false;
    }
  }

  Future<void> _showFormIfRequired() async {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      debugPrint('consent: form not presented because the app is not resumed');
      return;
    }
    try {
      final form = await ConsentInformation.instance.isConsentFormAvailable();
      debugPrint('consent before form isConsentFormAvailable=$form');
      await ConsentForm.loadAndShowConsentFormIfRequired((error) {
        if (error == null) return;
        debugPrint('consent form errorCode=${error.errorCode} message=${error.message}');
      });
    } catch (error) {
      debugPrint('consent form failed: $error');
    }
  }

  /// ATT only after the consent form has closed, and only while the app is in front.
  Future<void> _requestTracking() async {
    if (!Platform.isIOS) return;
    try {
      final status = await AppTrackingTransparency.trackingAuthorizationStatus;
      if (status != TrackingStatus.notDetermined) return;
      if (!await _whenActive(const Duration(seconds: 8))) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!await _whenActive(const Duration(seconds: 2))) return;
      final decision = await AppTrackingTransparency.requestTrackingAuthorization();
      IosAnalytics.permission(
        type: 'app_tracking',
        status: decision == TrackingStatus.authorized
            ? 'granted'
            : (decision == TrackingStatus.restricted ? 'permanently_denied' : 'denied'),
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
