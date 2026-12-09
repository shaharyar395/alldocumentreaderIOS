import 'dart:io';

import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

import '../app_scope.dart';
import '../l10n/s.dart';
import '../native/native_colors.dart';
import '../services/ad_remote_config.dart';
import '../services/ad_service.dart';
import '../services/ios_analytics.dart';
import '../services/ios_growth.dart';

class BannerSlot extends StatefulWidget {
  const BannerSlot({super.key, this.reserveSpace = false, this.unit = 1, this.placement = 'screen_banner'});

  /// Keeps the banner's place with "Loading ad…" until the ad arrives (Language screen); the
  /// space goes away only if no ad comes. Never shown for Premium.
  final bool reserveSpace;

  /// 1 is the home banner. 2 is the banner on reader, lists, and tool screens.
  /// Both request the one banner unit for this install (demo off the store, production on it).
  final int unit;

  /// The screen slot that asked for this banner.
  final String placement;

  @override
  State<BannerSlot> createState() => _BannerSlotState();
}

class _BannerSlotState extends State<BannerSlot> {
  BannerAd? _ad;
  bool _ready = false;
  bool _failed = false;

  /// A failed banner stays down until this widget is created again.
  bool _gaveUp = false;
  int? _width;
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    AdRemoteConfig.changes.addListener(_onRemoteConfig);
  }

  /// Remote Config `enable_ads` / `banner_ads` changed. Off hides the banner now.
  /// Turning banners back on loads again. A no-fill does not reload by itself.
  void _onRemoteConfig() {
    if (!mounted) return;
    final ads = AppScope.of(context).ads;
    final allowed = ads.canShow && AdRemoteConfig.bannerAds && !ads.settings.premium;
    if (!allowed) {
      setState(() {
        _drop();
        _failed = false;
        _gaveUp = false;
      });
      return;
    }
    if (_gaveUp || _ad != null) return;
    final width = _width ?? MediaQuery.sizeOf(context).width.truncate();
    _load(width);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final premium = AppScope.of(context).settings.premium;
    final bannersOff = premium || !AdRemoteConfig.adsEnabled || !AdRemoteConfig.bannerAds;
    if (bannersOff || Platform.environment.containsKey('FLUTTER_TEST')) {
      _drop();
      _failed = true;
      _gaveUp = false;
      return;
    }
    final width = MediaQuery.sizeOf(context).width.truncate();
    if (_gaveUp || _ad != null) return;
    _width = width;
    _load(width);
  }

  Future<void> _load(int width) async {
    final ticket = ++_ticket;
    _drop();
    final ads = AppScope.of(context).ads;
    var waited = false;
    if (!ads.ready && !ads.settings.premium) {
      // first start: the ads SDK is still starting (consent first) — load as soon as it is up,
      // instead of staying empty until something else changes
      await ads.started;
      waited = true;
      if (!mounted || ticket != _ticket || _ad != null) return;
    }
    if (!ads.canShow || !AdRemoteConfig.bannerAds) {
      // (no setState while still inside didChangeDependencies: the coming build sees it)
      _failed = true;
      if (waited && mounted && ticket == _ticket) setState(() {});
      return;
    }
    await AdUnits.resolve();
    if (!mounted || ticket != _ticket) return;
    // A full-width adaptive creative on iOS stretches the line of text to the left
    // edge and the button to the right edge. A 320pt banner stays whole and is
    // centred in the bar. Android keeps the anchored adaptive size.
    final AdSize? size = Platform.isIOS && width >= AdSize.banner.width
        ? AdSize.banner
        : await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(width);
    if (!mounted || ticket != _ticket) return;
    if (size == null) {
      setState(() {
        _failed = true;
        _gaveUp = true;
      });
      return;
    }
    final ad = BannerAd(
      adUnitId: AdUnits.bannerFor(widget.unit),
      size: size,
      request: const AdRequest(),
      listener: BannerAdListener(
        onAdImpression: (_) {
          IosGrowth.adImpression(format: 'banner');
          IosAnalytics.adShown('banner', placement: widget.placement);
        },
        onPaidEvent: (ad, micros, precision, currency) {
          IosGrowth.adRevenue(micros / 1000000.0, currency);
        },
        onAdLoaded: (ad) {
          if (!mounted || ticket != _ticket) return;
          final ads = AppScope.of(context).ads;
          if (!ads.canShow || !AdRemoteConfig.bannerAds) {
            _drop();
            setState(() => _failed = true);
            return;
          }
          setState(() {
            _ready = true;
            _failed = false;
          });
        },
        onAdFailedToLoad: (failed, error) {
          debugPrint('banner: ${error.message}');
          IosAnalytics.adShown('banner', status: 'not_ready', placement: widget.placement, error: error.code == 3 ? 'no_fill' : '${error.code}');
          final current = identical(_ad, failed);
          if (current) _ad = null;
          AppScope.of(context).ads.noteLoadError(error);
          if (current) failed.dispose();
          if (!mounted || !current || ticket != _ticket) return;
          setState(() {
            _ready = false;
            _failed = true;
            _gaveUp = true;
          });
        },
      ),
    );
    _ad = ad;
    await ad.load();
  }

  void _drop() {
    _ad?.dispose();
    _ad = null;
    _ready = false;
  }

  @override
  void dispose() {
    AdRemoteConfig.changes.removeListener(_onRemoteConfig);
    _ad?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ad = _ad;
    final premium = AppScope.of(context).settings.premium;
    if (!_ready || ad == null || premium) {
      if (widget.reserveSpace && !premium && !_failed && !Platform.environment.containsKey('FLUTTER_TEST')) {
        // AdBar.reserveSpace: the banner's height on the surface colour with "Loading ad…"
        // (12 sp text_secondary) in the middle
        final c = NC.of(context);
        return SizedBox(
          height: 56,
          width: double.infinity,
          child: ColoredBox(
            color: c.surface,
            child: Center(
              child: Text(S.of(context).t('adLoading'), style: TextStyle(color: c.textSecondary, fontSize: 12)),
            ),
          ),
        );
      }
      return const SizedBox.shrink();
    }
    // AdBar: full width, @color/surface, the anchored adaptive banner centred
    return ColoredBox(
      color: NC.of(context).surface,
      child: SizedBox(
        width: double.infinity,
        height: ad.size.height.toDouble(),
        child: Center(
          child: SizedBox(
            width: ad.size.width.toDouble(),
            height: ad.size.height.toDouble(),
            child: AdWidget(ad: ad),
          ),
        ),
      ),
    );
  }
}
