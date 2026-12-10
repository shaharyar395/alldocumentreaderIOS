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

  static const _updateTimeout = Duration(seconds: 6);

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
    await _updateConsent();
    await _showFormIfRequired();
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

  /// The network lookup. A slow or offline device continues instead of holding launch.
  Future<void> _updateConsent() async {
    final done = Completer<void>();
    try {
      ConsentInformation.instance.requestConsentInfoUpdate(
        _parameters(),
        () {
          if (!done.isCompleted) done.complete();
        },
        (error) {
          debugPrint('consent update: ${error.message}');
          if (!done.isCompleted) done.complete();
        },
      );
      await done.future.timeout(_updateTimeout);
    } catch (error) {
      debugPrint('consent update: $error');
    }
  }

  Future<void> _showFormIfRequired() async {
    try {
      await ConsentForm.loadAndShowConsentFormIfRequired((_) {});
    } catch (error) {
      debugPrint('consent form: $error');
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
