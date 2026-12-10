import 'dart:async';
import 'dart:io';

import 'package:firebase_app_installations/firebase_app_installations.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/ios_analytics.dart';
import '../../services/platform_bridge.dart';
import '../../widgets/chrome.dart';

/// TODO: REMOVE BEFORE APP STORE SUBMISSION.
/// QA_FID_FCM - Remove this file, the home overlay, and the crashlyticsTestCrash
/// case in ios/Runner/AppDelegate.swift before the App Store release.
/// On for Xcode runs and shared test builds, including a release QA .ipa.
/// Hide before the App Store build with --dart-define=ENABLE_QA_TOOLS=false.
const qaFidFcmButtons = bool.fromEnvironment('ENABLE_QA_TOOLS', defaultValue: true);

/// Android fragment_home.xml: a labeled FID button and a transparent FCM tap target,
/// both sitting above the bottom bar on the All files screen.
class QaFidFcmButtons extends StatefulWidget {
  const QaFidFcmButtons({super.key});

  @override
  State<QaFidFcmButtons> createState() => _QaFidFcmButtonsState();
}

class _QaFidFcmButtonsState extends State<QaFidFcmButtons> {
  @override
  void initState() {
    super.initState();
    if (!Platform.isIOS) return;
    unawaited(_logFid());
    unawaited(_logFcm());
  }

  Future<void> _logFid() async {
    final id = await _installationId();
    debugPrint(id == null ? 'FID not ready' : 'FID: $id');
  }

  Future<void> _logFcm() async {
    final token = await _fcmToken();
    debugPrint(token == null ? 'FCM token not ready' : 'FCM token: $token');
  }

  /// TODO: REMOVE BEFORE APP STORE SUBMISSION.
  /// Official test crash. Flutter catches the plugin exception, so the native
  /// path flushes and then aborts if the process is still alive.
  Future<void> _testCrash() async {
    if (!qaFidFcmButtons) return;
    IosAnalytics.rememberAction('btn_test_crash');
    await IosAnalytics.appError('reader', 'test_crash', fatal: true, trigger: 'btn_test_crash');
    await FirebaseCrashlytics.instance.setCrashlyticsCollectionEnabled(true);
    await FirebaseCrashlytics.instance.log('Test Crash (QA)');
    await FirebaseCrashlytics.instance.recordError(
      Exception('QA Fatal Unlock Test'),
      StackTrace.current,
      reason: 'Unlocking Crashlytics dashboard',
      fatal: true,
    );
    await FirebaseCrashlytics.instance.sendUnsentReports();
    FirebaseCrashlytics.instance.crash();
    await PlatformBridge.crashlyticsTestCrash();
  }

  @override
  Widget build(BuildContext context) {
    if (!qaFidFcmButtons || !Platform.isIOS) return const SizedBox.shrink();
    return Stack(
      children: [
        PositionedDirectional(
          start: 12,
          bottom: 60,
          child: Material(
            color: const Color(0xCCB3261E),
            borderRadius: BorderRadius.circular(8),
            elevation: 8,
            child: InkWell(
              onTap: _testCrash,
              child: const SizedBox(
                height: 40,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Center(
                    child: Text('Test Crash (QA)', style: TextStyle(color: Colors.white, fontSize: 13)),
                  ),
                ),
              ),
            ),
          ),
        ),
        PositionedDirectional(
          start: 12,
          bottom: 12,
          child: Material(
            color: const Color(0xCC1A73E8),
            borderRadius: BorderRadius.circular(8),
            elevation: 8,
            child: InkWell(
              onTap: () => _copyFid(context),
              child: const SizedBox(
                height: 40,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Center(
                    child: Text('FID', style: TextStyle(color: Colors.white, fontSize: 13)),
                  ),
                ),
              ),
            ),
          ),
        ),
        PositionedDirectional(
          end: 12,
          bottom: 12,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _copyFcm(context),
            child: const SizedBox(width: 72, height: 72),
          ),
        ),
      ],
    );
  }

  Future<void> _copyFid(BuildContext context) async {
    final id = await _installationId();
    if (!context.mounted) return;
    if (id == null) {
      showToast(context, 'Firebase Installation ID not ready');
      return;
    }
    await Clipboard.setData(ClipboardData(text: id));
    debugPrint('FID: $id');
    if (!context.mounted) return;
    showToast(context, 'In-App Messaging ID copied. Use this, not the FCM token.');
  }

  Future<void> _copyFcm(BuildContext context) async {
    final token = await _fcmToken();
    if (!context.mounted) return;
    if (token == null) {
      showToast(context, 'FCM token not ready. In Xcode, copy the FCM_APNS_ERROR line.');
      return;
    }
    await Clipboard.setData(ClipboardData(text: token));
    // Xcode console: copy the line that starts with FCM_TOKEN:
    print('FCM_TOKEN: $token');
    if (!context.mounted) return;
    showToast(context, 'FCM token copied');
  }
}

Future<void> _firebaseReady() async {
  if (Firebase.apps.isEmpty) await Firebase.initializeApp();
}

Future<String?> _installationId() async {
  try {
    await _firebaseReady();
    final id = await FirebaseInstallations.instance.getId();
    return id.isEmpty ? null : id;
  } catch (error) {
    debugPrint('FID: $error');
    return null;
  }
}

Future<String?> _fcmToken() async {
  try {
    await _firebaseReady();
    final messaging = FirebaseMessaging.instance;
    await messaging.requestPermission(alert: true, badge: true, sound: true);
    final apns = await PlatformBridge.registerApns();
    if (!apns.ok) {
      print('FCM_APNS_ERROR: ${apns.error ?? 'Apple did not return a push token'}');
      return null;
    }
    Object? lastError;
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        final token = await messaging.getToken();
        if (token != null && token.isNotEmpty) {
          print('FCM_TOKEN: $token');
          return token;
        }
      } catch (error) {
        lastError = error;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    print('FCM_TOKEN_ERROR: ${lastError ?? 'no token yet'}');
    return null;
  } catch (error) {
    print('FCM_TOKEN_ERROR: $error');
    return null;
  }
}
