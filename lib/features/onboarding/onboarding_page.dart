import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_scope.dart';
import '../../l10n/s.dart';
import '../../services/ios_analytics.dart';
import '../../native/native_colors.dart';
import 'onboarding_art.dart';

/// First-launch onboarding like the Android app (OnboardingActivity): three dark pages with a
/// mock phone and a big title, page dots bottom-left, "Next" / "Start" bottom-right, no Skip.
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({super.key, required this.onDone});

  final VoidCallback onDone;

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> with SingleTickerProviderStateMixin {
  static const _pageCount = 3;

  final _controller = PageController();
  int _index = 0;
  bool _finishing = false;
  bool _fromButton = false;

  static const _panels = ['feature_intro_1', 'feature_intro_2', 'feature_intro_3'];

  /// Small entrance animation of the page that becomes visible (phone 450 ms, title 400 ms
  /// after 120 ms). The first page starts finished, like the Android app.
  late final AnimationController _enter = AnimationController(vsync: this, duration: const Duration(milliseconds: 520), value: 1);

  @override
  void initState() {
    super.initState();
    IosAnalytics.activate('onboarding', {'entry_method': 'cold_start'});
    IosAnalytics.tutorialBegin(type: 'first_launch_intro');
  }

  @override
  void dispose() {
    IosAnalytics.left('onboarding');
    _enter.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _leave(int index, String action) {
    IosAnalytics.onboardingStep(step: index + 2, name: _panels[index], action: action);
  }

  Future<void> _next() async {
    _leave(_index, 'next_clicked');
    if (_index >= _pageCount - 1) IosAnalytics.tutorialComplete();
    if (_index < _pageCount - 1) {
      _fromButton = true;
      await _controller.nextPage(duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
      return;
    }
    if (_finishing) return;
    _finishing = true;
    await AppScope.of(context).settings.completeOnboarding();
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final titles = [s.t('onbTitle1'), s.t('onbTitle2'), s.t('onbTitle3')];
    final c = NC.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Scaffold(
        backgroundColor: c.bgScreen,
        body: Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: Stack(
            children: [
              const Positioned.fill(child: OnboardingBackground()),
              PageView.builder(
                controller: _controller,
                itemCount: _pageCount,
                onPageChanged: (value) {
                  if (_fromButton) {
                    _fromButton = false;
                  } else {
                    _leave(_index, 'swiped');
                  }
                  setState(() => _index = value);
                  _enter.forward(from: 0);
                },
                itemBuilder: (context, index) => OnboardingPageArt(
                  index: index,
                  title: titles[index],
                  enter: index == _index ? _enter : kAlwaysCompleteAnimation,
                ),
              ),
              // dots: the current one 18 dp wide, the others 6 dp
              PositionedDirectional(
                start: 28,
                bottom: 52,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < _pageCount; i++)
                      Container(
                        width: i == _index ? 18 : 6,
                        height: 6,
                        margin: const EdgeInsetsDirectional.only(end: 8),
                        decoration: BoxDecoration(
                          color: i == _index ? c.primary : c.dotOff,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                  ],
                ),
              ),
              PositionedDirectional(
                end: 24,
                bottom: 32,
                // AccentPillButton: 52 dp, at least 112 dp wide, accent with on_accent text
                child: SizedBox(
                  height: 52,
                  child: FilledButton(
                    onPressed: _next,
                    style: FilledButton.styleFrom(
                      backgroundColor: c.accent,
                      foregroundColor: c.onAccent,
                      minimumSize: const Size(112, 52),
                      padding: const EdgeInsets.symmetric(horizontal: 28),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(26)),
                      textStyle: const TextStyle(fontFamily: 'Poppins', fontSize: 15, fontWeight: FontWeight.w500),
                    ),
                    child: Text(_index == _pageCount - 1 ? s.t('start') : s.t('next')),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
