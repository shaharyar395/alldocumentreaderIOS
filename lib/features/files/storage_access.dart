import 'dart:io';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../app_scope.dart';
import '../../data/file_library.dart';
import '../../l10n/s.dart';
import '../../native/native_colors.dart';
import '../../native/native_shapes.dart';
import '../../services/ios_analytics.dart';
import '../../services/platform_bridge.dart';
import '../../widgets/chrome.dart';
import '../../widgets/home_art.dart';

/// Set when All files access settings was opened, so the next resume can log the result once.
int? _storageSettingsAttempt;

/// Whether the app may read the documents on the phone, like the Android app's
/// StorageAccess.has: Android 11+ "All files access", Android 10 and older the storage
/// permission. iOS lets no app read the whole phone: there, access means the user has picked
/// at least one folder in Files (On My iPhone, Downloads, iCloud Drive…).
Future<bool> hasStorageAccess() async {
  if (Platform.environment.containsKey('FLUTTER_TEST')) return true;
  if (Platform.isIOS) return (await PlatformBridge.iosFolders()).isNotEmpty;
  if (!Platform.isAndroid) return true;
  return PlatformBridge.storageAccess();
}

/// Whether tools, lists and pickers must wait for file access first: only on Android without
/// "All files access" / the storage permission (like the Android app's needsAccess). iOS is fully
/// usable without a picked folder: the app's own files (Documents) are always there, and picked
/// folders only add more files to the lists.
Future<bool> needsAccessGate() async => Platform.isAndroid && !await hasStorageAccess();

/// Opens the system page for "All files access" (Android 11+) or asks with the system
/// permission dialog (Android 10 and older). No dialog of our own. With a [context] the
/// "Welcome back" screen is not shown when the user comes back from the settings page.
/// iOS: the Files folder picker; a picked folder is scanned straight away.
Future<void> requestStorageAccess({BuildContext? context, String trigger = 'feature_click'}) async {
  if (!Platform.isAndroid && !Platform.isIOS) return;
  FileLibrary? library;
  if (context != null && context.mounted) {
    final scope = AppScope.of(context);
    scope.guard.arm(scope.settings);
    library = scope.library;
  }
  if (Platform.isIOS) {
    // The home dialog already logged prompt_shown. A picker opened on its own
    // (Add folder) is the prompt, so log that here.
    final fromDialog = trigger == 'rationale_popup';
    final attempt = fromDialog ? IosAnalytics.currentAsk('storage_rationale') : IosAnalytics.beginAsk('storage_media');
    if (!fromDialog) {
      IosAnalytics.permission(
        type: 'storage_media',
        status: 'prompt_shown',
        popup: 'system_dialog',
        trigger: trigger,
        attempt: attempt,
        feature: 'general_navigation',
        screen: 'all_files',
      );
    }
    final picked = await PlatformBridge.pickIosFolder();
    IosAnalytics.permission(
      type: 'storage_media',
      status: picked != null && picked.isNotEmpty ? 'granted' : 'denied',
      popup: fromDialog ? 'custom_rationale' : 'system_dialog',
      trigger: trigger,
      attempt: attempt,
      feature: 'general_navigation',
      screen: 'all_files',
    );
    if (picked != null) await library?.rescan();
    return;
  }
  final dialogAttempt = await _androidStoragePrompt(trigger);
  await PlatformBridge.requestStorageAccess();
  if (dialogAttempt == null) return;
  final on = await hasStorageAccess();
  IosAnalytics.permission(
    type: 'storage_media',
    status: on ? 'granted' : 'denied',
    popup: 'system_dialog',
    trigger: trigger,
    attempt: dialogAttempt,
    feature: 'general_navigation',
  );
}

/// Logs the Android storage prompt that is about to open. Returns the attempt when a
/// system dialog will answer on this call. Settings (All files access) is logged here
/// and the result is logged from [noteStorageSettingsResult] on the next resume.
Future<int?> _androidStoragePrompt(String trigger) async {
  if (await hasStorageAccess()) return null;
  PermissionStatus manage = PermissionStatus.denied;
  try {
    manage = await Permission.manageExternalStorage.status;
  } catch (_) {}
  if (manage.isGranted) return null;
  if (manage.isRestricted) {
    final storage = await Permission.storage.status;
    if (storage.isGranted) return null;
    final attempt = IosAnalytics.beginAsk('storage_media');
    if (storage.isPermanentlyDenied) {
      _storageSettingsAttempt = attempt;
      IosAnalytics.permission(
        type: 'storage_media',
        status: 'settings_redirect',
        popup: 'settings_redirect_popup',
        trigger: trigger,
        attempt: attempt,
        feature: 'general_navigation',
      );
      return null;
    }
    IosAnalytics.permission(
      type: 'storage_media',
      status: 'prompt_shown',
      popup: 'system_dialog',
      trigger: trigger,
      attempt: attempt,
      feature: 'general_navigation',
    );
    return attempt;
  }
  final attempt = IosAnalytics.beginAsk('storage_media');
  _storageSettingsAttempt = attempt;
  IosAnalytics.permission(
    type: 'storage_media',
    status: 'settings_redirect',
    popup: 'settings_redirect_popup',
    trigger: trigger,
    attempt: attempt,
    feature: 'general_navigation',
  );
  return null;
}

/// After the person comes back from the All files access page.
Future<void> noteStorageSettingsResult() async {
  final attempt = _storageSettingsAttempt;
  if (attempt == null) return;
  _storageSettingsAttempt = null;
  final on = await hasStorageAccess();
  IosAnalytics.permission(
    type: 'storage_media',
    status: on ? 'granted' : 'denied',
    popup: 'settings_redirect_popup',
    trigger: 'feature_click',
    attempt: attempt,
    feature: 'general_navigation',
  );
}

/// Tools, the + sheet and file pickers (like the Android app's CreateFilesSheet.ensureAccess):
/// true when access is on; otherwise a "Allow file access…" toast, the settings page / system
/// dialog opens, and false is returned. Always true on iOS ([needsAccessGate]).
Future<bool> ensureAccess(BuildContext context) async {
  if (!await needsAccessGate()) return true;
  if (!context.mounted) return false;
  showToast(context, S.of(context).t('permissionNeededHint'));
  await requestStorageAccess(context: context);
  return false;
}

/// "Scan device storage" / "Add folder": Android asks for storage access (the device scan then
/// finds every document); iOS opens the Files folder picker (another folder can be added any time).
Future<void> pickScanRoot(BuildContext context) async {
  final scope = AppScope.of(context);
  if (Platform.isAndroid && await hasStorageAccess()) {
    await scope.library.rescan();
    return;
  }
  if (!context.mounted) return;
  await requestStorageAccess(context: context);
  if (Platform.isAndroid && await hasStorageAccess()) await scope.library.rescan();
}

/// The "Allow access to files" dialog of the Android app (res/layout/dialog_permission.xml):
/// the All files icon, bold title, grey message, a full-width "Allow" pill and "Not now" below
/// it; as wide as the screen minus 56 dp. Returns true for Allow. [onContext] gets the dialog's
/// context so the caller can close it (e.g. when access was given meanwhile).
Future<bool> showStorageAccessDialog(
  BuildContext context, {
  void Function(BuildContext? dialogContext)? onContext,
  String trigger = 'auto_on_launch',
  String screen = 'all_files',
}) async {
  final attempt = IosAnalytics.beginAsk('storage_rationale');
  IosAnalytics.permission(
    type: 'storage_media',
    status: 'prompt_shown',
    popup: 'custom_rationale',
    trigger: trigger,
    attempt: attempt,
    feature: 'general_navigation',
    screen: screen,
  );
  final allow = await showDialog<bool>(
    context: context,
    barrierColor: const Color(0x52000000),
    builder: (dialogContext) {
      onContext?.call(dialogContext);
      final s = S.of(dialogContext);
      final c = NC.of(dialogContext);
      return Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        child: Container(
          width: double.infinity,
          decoration: NS.bgWhiteRound(dialogContext),
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const AllFilesGlyph(size: 64),
              const SizedBox(height: 14),
              Text(
                s.t('permissionTitle'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w500, color: c.textPrimary),
              ),
              const SizedBox(height: 8),
              Text(
                s.t(Platform.isIOS ? 'permissionMessageIos' : 'permissionMessage'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, height: 1.32, color: c.textSecondary),
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                height: 46,
                child: FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  style: FilledButton.styleFrom(
                    backgroundColor: c.primary,
                    foregroundColor: c.onPrimary,
                    elevation: 0,
                    padding: EdgeInsets.zero,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                  ),
                  child: Text(s.t('allow'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
                ),
              ),
              const SizedBox(height: 4),
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: () => Navigator.pop(dialogContext, false),
                  child: SizedBox(
                    width: double.infinity,
                    height: 44,
                    child: Center(
                      child: Text(s.t('notNow'), style: TextStyle(fontSize: 15, color: c.textSecondary)),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
  onContext?.call(null);
  if (allow != true) {
    IosAnalytics.permission(
      type: 'storage_media',
      status: 'denied',
      popup: 'custom_rationale',
      trigger: trigger,
      attempt: attempt,
      feature: 'general_navigation',
      screen: screen,
    );
  }
  return allow == true;
}

/// The dialog, then (on Allow) the settings page / system dialog. Returns whether access is on
/// right after (Android 11+ only knows when the user comes back from the settings page).
Future<bool> askStorageAccess(BuildContext context) async {
  if (await hasStorageAccess()) return true;
  if (!context.mounted) return false;
  final allow = await showStorageAccessDialog(context);
  if (!allow || !context.mounted) return false;
  await requestStorageAccess(context: context);
  return hasStorageAccess();
}
