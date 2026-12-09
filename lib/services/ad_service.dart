import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppLifecycleState;

import 'package:app_tracking_transparency/app_tracking_transparency.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show AppLifecycleListener, Brightness, Color, Colors, ThemeMode, WidgetsBinding;
import 'package:google_mobile_ads/google_mobile_ads.dart';

import '../core/settings/app_settings.dart';
import 'ad_remote_config.dart';
import 'in_app_messages.dart';
import 'ios_analytics.dart';
import 'ios_growth.dart';
import 'platform_bridge.dart';

class AdUnits {
  /// Documents Reader: Your DocsEra. These units are the iOS AdMob app only.
  static const appIdIos = 'ca-app-pub-9297250663056879~5342069314';
  static const _bannerIos = 'ca-app-pub-9297250663056879/8392313024';
  static const _banner2Ios = _bannerIos;
  static const _appOpenIos = 'ca-app-pub-9297250663056879/3331558032';
  static const _interstitialIos = 'ca-app-pub-9297250663056879/4851562800';
  static const _nativeIos = 'ca-app-pub-9297250663056879/8471756966';

  /// This app's rewarded unit. Requested only from the tool-unlock sheet.
  static const _rewardedIos = 'ca-app-pub-9297250663056879/9521561865';

  /// Google's iOS demo units. They fill on Xcode and TestFlight. An App Store
  /// install never requests them.
  static const _bannerTest = 'ca-app-pub-3940256099942544/2435281174';
  static const _appOpenTest = 'ca-app-pub-3940256099942544/5575463023';
  static const _interstitialTest = 'ca-app-pub-3940256099942544/4411468910';
  static const _nativeTest = 'ca-app-pub-3940256099942544/3986624511';
  static const _rewardedTest = 'ca-app-pub-3940256099942544/1712485313';

  static bool _store = false;
  static bool _known = false;

  /// App Store installs use the production units. Every other install uses the demo units,
  /// because the production units return no ad until the app is on the store.
  static Future<void> resolve() async {
    if (_known) return;
    _store = await PlatformBridge.installedFromAppStore();
    _known = true;
  }

  static bool get _test => !_store;

  /// One banner unit is configured, so home and the other screens request that same unit.
  static String bannerFor(int unit) => _test ? _bannerTest : (unit == 2 ? _banner2Ios : _bannerIos);

  static String get banner => bannerFor(1);

  static String get appOpen => _test ? _appOpenTest : _appOpenIos;

  /// One interstitial. A second interstitial is not requested.
  static String get interstitial => _test ? _interstitialTest : _interstitialIos;

  static String get native => _test ? _nativeTest : _nativeIos;

  static String get rewarded => _test ? _rewardedTest : _rewardedIos;
}

class AdService {
  AdService(this.settings) {
    AdRemoteConfig.changes.addListener(_onRemoteConfig);
    settings.addListener(_onPremiumChanged);
  }

  final AppSettings settings;
  bool ready = false;
  DateTime? _lastInterstitial;

  /// Shared with the file-type interstitial. Tools wait for this even when the ad is forced.
  /// The timer starts when the interstitial is dismissed, so the next ad waits the full
  /// Remote Config `file_type_ad_cooldown_sec` (default 30 seconds, clamped 0 … 86400).
  DateTime? _fileTypeShownAt;
  Duration get _fileTypeCooldown => Duration(seconds: AdRemoteConfig.fileTypeCooldownSec);

  bool get _fileTypeCooldownElapsed {
    final at = _fileTypeShownAt;
    if (at == null) return true;
    return DateTime.now().difference(at) >= _fileTypeCooldown;
  }
  AppOpenAd? _appOpen;
  DateTime? _appOpenAt;
  bool _appOpenLoading = false;
  int _appOpenEpoch = 0;
  int _appOpenFailures = 0;
  Timer? _appOpenRetry;
  bool _started = false;
  bool _startingAds = false;
  bool _consentBusy = false;

  InterstitialAd? _interstitial;
  DateTime? _interstitialAt;
  bool _interstitialLoading = false;
  int _interstitialEpoch = 0;
  int _interstitialFailures = 0;
  Timer? _interstitialRetry;

  RewardedAd? _rewarded;
  bool _rewardedLoading = false;
  int _rewardedEpoch = 0;
  Completer<void>? _rewardedDone;

  /// "Get Premium" after the category ad was already offered in this app run.
  bool premiumOfferedThisRun = false;

  /// Where the next native impression was opened from (`explore_more_apps` or `back_to_home`).
  String _nativePlacement = 'explore_more_apps';

  String get nativePlacement => _nativePlacement;

  void expectNative(String placement) {
    if (placement.isNotEmpty) _nativePlacement = placement;
  }

  /// Completes when the ads SDK has started (or could not start), so the launch ad can wait for it.
  final Completer<void> _startup = Completer<void>();

  /// Completes once the ads SDK has started (or could not start).
  Future<void> get started => _startup.future;

  /// Ads may be shown: SDK started, not Premium, and Remote Config `enable_ads` is on.
  bool get canShow => ready && !settings.premium && !kIsWeb && AdRemoteConfig.adsEnabled;

  /// A full-screen ad (App Open / interstitial) is on screen, or was closed a moment ago. The app
  /// counts as "in the background" while an ad shows, so "Welcome back" must not react to it
  /// (that would show Welcome back + another ad after every ad).
  bool _fullScreen = false;
  DateTime? _fullScreenClosed;

  bool get fullScreenActive {
    if (_fullScreen) return true;
    final closed = _fullScreenClosed;
    return closed != null && DateTime.now().difference(closed) < const Duration(seconds: 2);
  }

  void _opened() {
    _fullScreen = true;
    unawaited(InAppMessages.hold());
  }

  void _closed() {
    _fullScreen = false;
    _fullScreenClosed = DateTime.now();
    unawaited(InAppMessages.release());
  }

  Future<void> bootstrap() async {
    if (_started || Platform.environment.containsKey('FLUTTER_TEST')) return;
    _started = true;
    try {
      // Consent already given on an earlier run: start loading now so the launch ad has time.
      if (await ConsentInformation.instance.canRequestAds()) {
        unawaited(_startAds());
      }
    } catch (error) {
      debugPrint('consent: $error');
    }
    try {
      _consentBusy = true;
      ConsentInformation.instance.requestConsentInfoUpdate(
        ConsentRequestParameters(),
        () async {
          try {
            await ConsentForm.loadAndShowConsentFormIfRequired((_) {});
          } catch (error) {
            debugPrint('consent form: $error');
          }
          _consentBusy = false;
          await _requestTracking();
          await _startAds();
        },
        (error) async {
          debugPrint('consent update: $error');
          _consentBusy = false;
          await _requestTracking();
          await _startAds();
        },
      );
    } catch (error) {
      _consentBusy = false;
      debugPrint('ads bootstrap: $error');
      if (!_startup.isCompleted) _startup.complete();
    }
  }

  /// iOS App Tracking Transparency, asked once, 400 ms after the app is in the foreground (iOS
  /// ignores the request while the app is not active). Not asked when the app does not become
  /// active within 30 s (asked again on the next launch).
  Future<void> _requestTracking() async {
    if (!Platform.isIOS) return;
    try {
      final status = await AppTrackingTransparency.trackingAuthorizationStatus;
      if (status != TrackingStatus.notDetermined) return;
      if (!await _whenActive(const Duration(seconds: 30))) return;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!await _whenActive(const Duration(seconds: 30))) return;
      final decision = await AppTrackingTransparency.requestTrackingAuthorization();
      IosAnalytics.permission(
        type: 'app_tracking',
        status: decision == TrackingStatus.authorized ? 'granted' : (decision == TrackingStatus.restricted ? 'permanently_denied' : 'denied'),
      );
    } catch (error) {
      debugPrint('tracking: $error');
    }
  }

  /// Waits (at most [limit]) until the app is in the foreground; false when it did not get there.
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

  Future<void> _startAds() async {
    if (_startingAds) {
      if (!_startup.isCompleted) await _startup.future;
      return;
    }
    _startingAds = true;
    try {
      await AdUnits.resolve();
      await MobileAds.instance.initialize();
      ready = true;
      if (canShow) {
        _loadAppOpen();
        _loadInterstitial();
        loadNativeAds();
      }
    } catch (error) {
      debugPrint('ads init: $error');
    }
    if (!_startup.isCompleted) _startup.complete();
  }

  /// Premium ended: load app open and the interstitial again. Premium on: drop every loaded ad.
  void _onPremiumChanged() {
    if (settings.premium || !AdRemoteConfig.adsEnabled) {
      _dropLoadedAds();
      return;
    }
    if (!ready) return;
    _loadAppOpen();
    _loadInterstitial();
  }

  /// The app went to the background. A full-screen ad does not count as leaving.
  void onBackground() {
    if (!ready || settings.premium || !AdRemoteConfig.adsEnabled || fullScreenActive) return;
    _loadAppOpen();
  }

  /// After the loading screen (up to 12 s) and "Welcome back" (up to 8 s): the App Open ad.
  /// When that wait ends with no app-open ad, a ready interstitial is shown instead. That
  /// fallback ignores the 45-second gap. A stuck consent check cannot hold the screen past
  /// the wait plus 8 seconds.
  Future<void> showAppOpen({Duration wait = const Duration(seconds: 12), String placement = 'app_launch'}) async {
    if (settings.premium || !AdRemoteConfig.adsEnabled || kIsWeb || Platform.environment.containsKey('FLUTTER_TEST')) return;
    if (_fullScreen && !_hasAppOpen && !_hasInterstitial) _fullScreen = false;
    if (_fullScreen) return;
    final begun = DateTime.now();
    final hardStop = begun.add(wait + const Duration(seconds: 8));
    try {
      while (DateTime.now().isBefore(hardStop)) {
        if (settings.premium || !AdRemoteConfig.adsEnabled) return;
        if (_fullScreen) return;
        if (_consentBusy && !ready) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        final timeUp = !DateTime.now().isBefore(begun.add(wait));
        final ad = _takeAppOpen();
        if (ad != null) {
          await _presentAppOpen(ad, placement);
          return;
        }
        if (!timeUp) {
          _loadAppOpen();
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        if (AdRemoteConfig.interstitialAds && _hasInterstitial) {
          await showInterstitial(force: true, untilClosed: true, placement: placement);
        } else {
          IosAnalytics.adShown('app_open', status: 'not_ready', placement: placement, error: 'no_fill');
        }
        _loadAppOpen();
        return;
      }
    } catch (error) {
      debugPrint('app open: $error');
      if (_fullScreen) _closed();
    }
    _loadAppOpen();
  }

  Future<void> _presentAppOpen(AppOpenAd ad, String placement) async {
    final done = Completer<void>();
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdShowedFullScreenContent: (_) => IosAnalytics.adShown('app_open', placement: placement),
      onAdImpression: (_) => IosGrowth.adImpression(format: 'app_open'),
      onAdDismissedFullScreenContent: (ad) {
        IosAnalytics.adClosed('app_open');
        _lastInterstitial = DateTime.now();
        _closed();
        ad.dispose();
        _loadAppOpen();
        if (!done.isCompleted) done.complete();
      },
      onAdFailedToShowFullScreenContent: (ad, error) {
        debugPrint('app open show: $error');
        IosAnalytics.adShown('app_open', status: 'not_ready', placement: placement, error: 'show_failed');
        _closed();
        ad.dispose();
        _loadAppOpen();
        if (!done.isCompleted) done.complete();
      },
    );
    _opened();
    await ad.show();
    await done.future.timeout(const Duration(minutes: 2), onTimeout: () {});
  }

  /// Shows the ready interstitial. At most once every 45 seconds unless [force].
  /// [honorCooldown] still applies when the call is forced. The file-type timer starts when
  /// the ad is dismissed. [wait] gives a convert or save up to 8 seconds for an ad to load.
  /// [unit] is unused; one production interstitial is requested.
  Future<bool> showInterstitial({
    bool force = false,
    bool untilClosed = false,
    int unit = 1,
    bool honorCooldown = false,
    bool wait = false,
    String placement = 'file_save_or_export',
  }) async {
    if (!canShow || !AdRemoteConfig.interstitialAds || _fullScreen) return false;
    final last = _lastInterstitial;
    if (!force && last != null && DateTime.now().difference(last) < const Duration(seconds: 45)) {
      _loadInterstitial();
      return false;
    }
    if (honorCooldown && !_fileTypeCooldownElapsed) {
      _loadInterstitial();
      return false;
    }
    if (wait) {
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (!_hasInterstitial && DateTime.now().isBefore(deadline)) {
        if (!canShow || !AdRemoteConfig.interstitialAds || _fullScreen) return false;
        if (honorCooldown && !_fileTypeCooldownElapsed) return false;
        _loadInterstitial();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    final ad = _takeInterstitial();
    if (ad == null) {
      debugPrint('interstitial: none, continue');
      IosAnalytics.adShown('interstitial', status: 'not_ready', placement: placement, error: 'no_fill');
      _loadInterstitial();
      return false;
    }
    final closed = Completer<bool>();
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdShowedFullScreenContent: (_) => IosAnalytics.adShown('interstitial', placement: placement),
      onAdImpression: (_) => IosGrowth.adImpression(format: 'interstitial'),
      onAdDismissedFullScreenContent: (ad) {
        final closedAt = DateTime.now();
        _lastInterstitial = closedAt;
        if (honorCooldown) _fileTypeShownAt = closedAt;
        IosAnalytics.adClosed('interstitial');
        _closed();
        ad.dispose();
        _loadInterstitial();
        if (!closed.isCompleted) closed.complete(true);
      },
      onAdFailedToShowFullScreenContent: (ad, error) {
        debugPrint('interstitial show: $error');
        IosAnalytics.adShown('interstitial', status: 'not_ready', placement: placement, error: 'show_failed');
        _closed();
        ad.dispose();
        _loadInterstitial();
        if (!closed.isCompleted) closed.complete(false);
      },
    );
    ad.onPaidEvent = (ad, micros, precision, currency) {
      IosGrowth.adRevenue(micros / 1000000.0, currency);
    };
    _opened();
    try {
      await ad.show();
    } catch (error) {
      debugPrint('interstitial: $error');
      IosAnalytics.adShown('interstitial', status: 'not_ready', placement: placement, error: 'show_failed');
      if (_fullScreen) _closed();
      ad.dispose();
      _loadInterstitial();
      if (!closed.isCompleted) closed.complete(false);
      return false;
    }
    return closed.future.timeout(const Duration(minutes: 2), onTimeout: () => untilClosed);
  }

  /// A Remote Config value changed (Ads.applyRemoteConfig): drop what is now switched off or
  /// was loaded with the other kind of unit (real / demo), then load what is switched on.
  void _onRemoteConfig() {
    if (!AdRemoteConfig.adsEnabled) _dropLoadedAds();
    if (!AdRemoteConfig.interstitialAds) _dropInterstitial();
    if (!AdRemoteConfig.nativeAds) _dropNatives();
    if (!canShow) return;
    _loadAppOpen();
    if (AdRemoteConfig.interstitialAds) _loadInterstitial();
    loadNativeAds();
  }

  /// A failed load stays on the units chosen for this install. App Store builds do not
  /// switch to the demo units.
  bool noteLoadError(LoadAdError error) {
    debugPrint('ad load: ${error.message}');
    return false;
  }

  void _dropLoadedAds() {
    _appOpenEpoch++;
    _appOpenRetry?.cancel();
    _appOpenRetry = null;
    _appOpenLoading = false;
    _appOpen?.dispose();
    _appOpen = null;
    _appOpenAt = null;
    _dropInterstitial();
    _dropRewarded();
    _dropNatives();
  }

  void _dropInterstitial() {
    _interstitialEpoch++;
    _interstitialRetry?.cancel();
    _interstitialRetry = null;
    _interstitialLoading = false;
    _interstitial?.dispose();
    _interstitial = null;
    _interstitialAt = null;
  }

  void _dropRewarded() {
    _rewardedEpoch++;
    _rewardedLoading = false;
    _rewarded?.dispose();
    _rewarded = null;
    final pending = _rewardedDone;
    _rewardedDone = null;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  void _dropNatives() {
    _nativeEpoch++;
    final pending = _nativeDone;
    _nativeLoading = false;
    _nativeDone = null;
    if (pending != null && !pending.isCompleted) pending.complete();
    for (final ad in _natives) {
      ad.dispose();
    }
    _natives.clear();
    _nativeAt = null;
  }

  // ------------------------------------------------------------------ native ads
  // Rows of the "Thank you for your support!" / Explore more apps sheet. Never for Premium.

  static const _nativeCount = 5;
  final List<NativeAd> _natives = [];
  bool _nativeLoading = false;
  int _nativeEpoch = 0;
  DateTime? _nativeAt;
  Completer<void>? _nativeDone;

  /// Loaded native ads (may be empty).
  List<NativeAd> get nativeAds => List.unmodifiable(_natives);

  bool get hasNativeAds => canShow && AdRemoteConfig.nativeAds && _natives.isNotEmpty;

  /// Loads up to [_nativeCount] native ads in the background (styled for the current theme).
  void loadNativeAds() {
    if (!canShow || !AdRemoteConfig.nativeAds || _nativeLoading) return;
    final at = _nativeAt;
    if (_natives.isNotEmpty && at != null && DateTime.now().difference(at) < const Duration(minutes: 50)) return;
    for (final old in _natives) {
      old.dispose();
    }
    _natives.clear();
    _nativeAt = null;
    _nativeLoading = true;
    final done = Completer<void>();
    _nativeDone = done;
    final dark = switch (settings.themeMode) {
      ThemeMode.dark => true,
      ThemeMode.light => false,
      ThemeMode.system => WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark,
    };
    final fresh = <NativeAd>[];
    final settled = <Ad>{};
    var pending = _nativeCount;
    final epoch = _nativeEpoch;
    void finishOne(Ad ad) {
      if (epoch != _nativeEpoch) return;
      if (!settled.add(ad)) return;
      pending--;
      if (pending > 0) return;
      if (!canShow || !AdRemoteConfig.nativeAds) {
        for (final loaded in fresh) {
          loaded.dispose();
        }
        fresh.clear();
      }
      for (final old in _natives) {
        old.dispose();
      }
      _natives
        ..clear()
        ..addAll(fresh);
      _nativeAt = fresh.isEmpty ? null : DateTime.now();
      _nativeLoading = false;
      if (!done.isCompleted) done.complete();
    }

    for (var i = 0; i < _nativeCount; i++) {
      final ad = NativeAd(
        adUnitId: AdUnits.native,
        request: const AdRequest(),
        nativeTemplateStyle: _nativeStyle(dark),
        listener: NativeAdListener(
          onAdImpression: (_) {
            IosGrowth.adImpression(format: 'native');
            IosAnalytics.adShown('native', placement: _nativePlacement);
          },
          onPaidEvent: (ad, micros, precision, currency) {
            IosGrowth.adRevenue(micros / 1000000.0, currency);
          },
          onAdLoaded: (loaded) {
            if (epoch != _nativeEpoch || !canShow || !AdRemoteConfig.nativeAds) {
              loaded.dispose();
              finishOne(loaded);
              return;
            }
            if (loaded is NativeAd) fresh.add(loaded);
            finishOne(loaded);
          },
          onAdFailedToLoad: (failed, error) {
            debugPrint('native: ${error.message}');
            failed.dispose();
            noteLoadError(error);
            finishOne(failed);
          },
        ),
      );
      ad.load().catchError((Object error) {
        debugPrint('native load: $error');
        finishOne(ad);
      });
    }
  }

  /// Waits (at most [wait]) for the native ads that are loading, then returns what is there.
  Future<List<NativeAd>> waitNativeAds({Duration wait = const Duration(seconds: 8)}) async {
    if (!canShow || !AdRemoteConfig.nativeAds) return const [];
    if (_natives.isEmpty) loadNativeAds();
    final pending = _nativeDone;
    if (_nativeLoading && pending != null) {
      await pending.future.timeout(wait, onTimeout: () {});
    }
    return nativeAds;
  }

  /// One native ad for a conversion result. The caller destroys it when that screen closes.
  Future<NativeAd?> loadResultNative() async {
    if (!canShow || !AdRemoteConfig.nativeAds) return null;
    final done = Completer<NativeAd?>();
    late final NativeAd ad;
    final dark = switch (settings.themeMode) {
      ThemeMode.dark => true,
      ThemeMode.light => false,
      ThemeMode.system => WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark,
    };
    ad = NativeAd(
      adUnitId: AdUnits.native,
      factoryId: 'resultNative',
      request: const AdRequest(),
      customOptions: {'dark': dark},
      nativeAdOptions: NativeAdOptions(adChoicesPlacement: AdChoicesPlacement.topRightCorner),
      listener: NativeAdListener(
        onAdLoaded: (loaded) {
          if (!canShow || !AdRemoteConfig.nativeAds) {
            loaded.dispose();
            if (!done.isCompleted) done.complete(null);
            return;
          }
          if (!done.isCompleted) done.complete(loaded as NativeAd);
        },
        onAdFailedToLoad: (failed, error) {
          debugPrint('result native: ${error.message}');
          failed.dispose();
          noteLoadError(error);
          if (!done.isCompleted) done.complete(null);
        },
        onAdImpression: (_) {
          IosGrowth.adImpression(format: 'native');
          IosAnalytics.adShown('native', placement: 'result_preview');
        },
        onPaidEvent: (ad, micros, precision, currency) => IosGrowth.adRevenue(micros / 1000000.0, currency),
      ),
    );
    ad.load();
    return done.future;
  }

  /// After the sheet that showed them closed: native ads are used once, then fresh ones load.
  void releaseNativeAds() {
    for (final ad in _natives) {
      ad.dispose();
    }
    _natives.clear();
    _nativeAt = null;
    if (!_nativeLoading) loadNativeAds();
  }

  static NativeTemplateStyle _nativeStyle(bool dark) {
    final ink = dark ? const Color(0xFFE2E8F0) : const Color(0xFF1F2933);
    final muted = dark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    return NativeTemplateStyle(
      templateType: TemplateType.small,
      mainBackgroundColor: dark ? const Color(0xFF162020) : Colors.white,
      cornerRadius: 12,
      callToActionTextStyle: NativeTemplateTextStyle(
        textColor: dark ? const Color(0xFF042F2E) : Colors.white,
        backgroundColor: dark ? const Color(0xFF45C4B4) : const Color(0xFF0F766E),
        style: NativeTemplateFontStyle.bold,
        size: 14,
      ),
      primaryTextStyle: NativeTemplateTextStyle(textColor: ink, style: NativeTemplateFontStyle.bold, size: 14),
      secondaryTextStyle: NativeTemplateTextStyle(textColor: muted, style: NativeTemplateFontStyle.normal, size: 12),
      tertiaryTextStyle: NativeTemplateTextStyle(textColor: muted, style: NativeTemplateFontStyle.normal, size: 12),
    );
  }

  bool get _hasAppOpen {
    final at = _appOpenAt;
    if (_appOpen != null && at != null && DateTime.now().difference(at) >= const Duration(hours: 4)) {
      _appOpen?.dispose();
      _appOpen = null;
      _appOpenAt = null;
    }
    return _appOpen != null;
  }

  AppOpenAd? _takeAppOpen() {
    if (!_hasAppOpen) return null;
    final ad = _appOpen;
    _appOpen = null;
    _appOpenAt = null;
    return ad;
  }

  /// Loads one production app-open ad. A failure retries after 5s, then 15s, 45s, at most 2 minutes.
  void _loadAppOpen() {
    if (!ready || !AdRemoteConfig.adsEnabled || settings.premium || _appOpenLoading || _hasAppOpen || _appOpenRetry != null) return;
    _appOpenLoading = true;
    final epoch = _appOpenEpoch;
    AppOpenAd.load(
      adUnitId: AdUnits.appOpen,
      request: const AdRequest(),
      adLoadCallback: AppOpenAdLoadCallback(
        onAdLoaded: (ad) {
          if (epoch != _appOpenEpoch || !AdRemoteConfig.adsEnabled || settings.premium) {
            _appOpenLoading = false;
            ad.dispose();
            return;
          }
          _notePaid(ad);
          _appOpen?.dispose();
          _appOpen = ad;
          _appOpenAt = DateTime.now();
          _appOpenLoading = false;
          _appOpenFailures = 0;
        },
        onAdFailedToLoad: (error) {
          debugPrint('app open load: ${error.message}');
          noteLoadError(error);
          if (epoch != _appOpenEpoch) return;
          _appOpenLoading = false;
          _appOpen = null;
          _appOpenAt = null;
          final waitMs = math.min(120000, 5000 * math.pow(3, _appOpenFailures).round());
          _appOpenFailures++;
          _appOpenRetry?.cancel();
          _appOpenRetry = Timer(Duration(milliseconds: waitMs), () {
            _appOpenRetry = null;
            _loadAppOpen();
          });
        },
      ),
    );
  }

  bool get _hasInterstitial {
    final at = _interstitialAt;
    if (_interstitial != null && at != null && DateTime.now().difference(at) > const Duration(minutes: 50)) {
      _interstitial?.dispose();
      _interstitial = null;
      _interstitialAt = null;
    }
    return _interstitial != null;
  }

  InterstitialAd? _takeInterstitial() {
    if (!_hasInterstitial) return null;
    final ad = _interstitial;
    _interstitial = null;
    _interstitialAt = null;
    return ad;
  }

  /// One production interstitial. A failure retries after 3s, then 6s, 12s, at most 60s.
  void _loadInterstitial() {
    if (!ready || !canShow || !AdRemoteConfig.interstitialAds || _interstitialLoading || _hasInterstitial || _interstitialRetry != null) return;
    _interstitialLoading = true;
    final epoch = _interstitialEpoch;
    InterstitialAd.load(
      adUnitId: AdUnits.interstitial,
      request: const AdRequest(),
      adLoadCallback: InterstitialAdLoadCallback(
        onAdLoaded: (ad) {
          if (epoch != _interstitialEpoch || !canShow || !AdRemoteConfig.interstitialAds) {
            _interstitialLoading = false;
            ad.dispose();
            return;
          }
          ad.onPaidEvent = (ad, micros, precision, currency) {
            IosGrowth.adRevenue(micros / 1000000.0, currency);
          };
          _interstitial?.dispose();
          _interstitial = ad;
          _interstitialAt = DateTime.now();
          _interstitialLoading = false;
          _interstitialFailures = 0;
        },
        onAdFailedToLoad: (error) {
          debugPrint('interstitial load: ${error.message}');
          noteLoadError(error);
          if (epoch != _interstitialEpoch) return;
          _interstitialLoading = false;
          _interstitial = null;
          _interstitialAt = null;
          final waitMs = math.min(60000, 3000 * math.pow(2, _interstitialFailures).round());
          _interstitialFailures++;
          _interstitialRetry?.cancel();
          _interstitialRetry = Timer(Duration(milliseconds: waitMs), () {
            _interstitialRetry = null;
            _loadInterstitial();
          });
        },
      ),
    );
  }

  /// The unlock sheet is open. This is the only place a rewarded ad is requested.
  void preloadRewarded() {
    if (!canShow || _rewarded != null || _rewardedLoading) return;
    _loadRewarded();
  }

  void _loadRewarded() {
    if (!canShow || _rewarded != null || _rewardedLoading) return;
    _rewardedLoading = true;
    final epoch = _rewardedEpoch;
    final done = Completer<void>();
    _rewardedDone = done;
    RewardedAd.load(
      adUnitId: AdUnits.rewarded,
      request: const AdRequest(),
      rewardedAdLoadCallback: RewardedAdLoadCallback(
        onAdLoaded: (ad) {
          _rewardedLoading = false;
          if (epoch != _rewardedEpoch || !canShow) {
            ad.dispose();
          } else {
            _notePaid(ad);
            _rewarded = ad;
          }
          if (!done.isCompleted) done.complete();
        },
        onAdFailedToLoad: (error) {
          debugPrint('rewarded: ${error.message}');
          noteLoadError(error);
          if (epoch != _rewardedEpoch) return;
          _rewardedLoading = false;
          _rewarded = null;
          if (!done.isCompleted) done.complete();
        },
      ),
    );
  }

  /// True only after the reward is earned and the ad has closed. A failed load does not unlock.
  Future<bool> showRewarded({String placement = 'tool_unlock', String? feature}) async {
    if (!canShow) return false;
    if (_rewarded == null) {
      preloadRewarded();
      final pending = _rewardedDone;
      if (pending != null) await pending.future;
    }
    final ad = _rewarded;
    _rewarded = null;
    if (ad == null || !canShow) {
      IosAnalytics.adShown('rewarded', status: 'not_ready', placement: placement, error: 'no_fill', screen: 'tool_unlock', feature: feature);
      return false;
    }
    final closed = Completer<bool>();
    var earned = false;
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdImpression: (_) => IosGrowth.adImpression(format: 'rewarded'),
      onAdShowedFullScreenContent: (_) => IosAnalytics.adShown('rewarded', placement: placement, screen: 'tool_unlock', feature: feature),
      onAdDismissedFullScreenContent: (ad) {
        _closed();
        ad.dispose();
        if (!closed.isCompleted) closed.complete(earned);
      },
      onAdFailedToShowFullScreenContent: (ad, error) {
        debugPrint('rewarded show: $error');
        IosAnalytics.adShown('rewarded', status: 'not_ready', placement: placement, error: 'show_failed', screen: 'tool_unlock', feature: feature);
        _closed();
        ad.dispose();
        if (!closed.isCompleted) closed.complete(false);
      },
    );
    _opened();
    try {
      await ad.show(onUserEarnedReward: (_, _) {
        earned = true;
      });
    } catch (error) {
      debugPrint('rewarded: $error');
      IosAnalytics.adShown('rewarded', status: 'not_ready', placement: placement, error: 'show_failed', screen: 'tool_unlock', feature: feature);
      if (_fullScreen) _closed();
      if (!closed.isCompleted) closed.complete(false);
    }
    return closed.future.timeout(const Duration(minutes: 2), onTimeout: () => false);
  }

  void _notePaid(AdWithoutView ad) {
    ad.onPaidEvent = (ad, micros, precision, currency) {
      IosGrowth.adRevenue(micros / 1000000.0, currency);
    };
  }
}
