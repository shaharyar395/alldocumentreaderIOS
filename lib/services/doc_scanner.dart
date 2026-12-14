import 'dart:io';

import 'package:cunning_document_scanner/cunning_document_scanner.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import 'ios_analytics.dart';
import 'platform_bridge.dart';

/// Pictures from "Take a photo".
class ScanShots {
  const ScanShots(this.paths, {required this.fromScanner});

  final List<String> paths;

  /// true = they came from the document scanner (already found, cropped and straightened, so
  /// "Choose cropping method" is skipped); false = plain camera photos.
  final bool fromScanner;
}

/// "Take a photo": Google's ML Kit document scanner on Android / VisionKit on iOS — live page
/// edge detection, several pages in a row, automatic crop and straightening. When the scanner
/// can't start (no Google Play services, old device…) the plain camera opens instead.
/// Returns null when the person backs out.
/// [preferInAppCamera] skips the document scanner and opens the plain camera. Android uses that
/// because the system scanner's close control was not leaving the screen. On iOS, Scan to PDF and
/// Image to PDF → Take a photo leave this false so Apple's VisionKit document scanner opens.
/// The plain camera is only the fallback when that scanner cannot start. Callers must wait until
/// any sheet has finished closing first.
Future<ScanShots?> takeDocumentPhotos({int maxPages = 50, bool preferInAppCamera = false}) async {
  final ask = await _willAsk(camera: true);
  if (ask) _shown('camera');
  try {
    if (!preferInAppCamera) {
      final first = await _documentScanner(maxPages);
      if (first.opened) return first.shots;
      // The option sheet can still own the screen for one frame. Try Apple's scanner once more
      // before giving up on it.
      if (Platform.isIOS) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final second = await _documentScanner(maxPages);
        if (second.opened) return second.shots;
      }
    }
    return await _plainCamera();
  } finally {
    if (ask) await _answered('camera');
  }
}

/// [opened] false means the scanner never appeared, so the plain camera may be tried.
/// [opened] true with null [shots] means the person backed out or denied the camera.
Future<({bool opened, ScanShots? shots})> _documentScanner(int maxPages) async {
  try {
    final pictures = await CunningDocumentScanner.getPictures(
      noOfPages: maxPages,
      scannerSource: ScannerSource.camera,
    );
    if (pictures == null || pictures.isEmpty) return (opened: true, shots: null);
    return (opened: true, shots: ScanShots(await _keep(pictures), fromScanner: true));
  } on CunningDocumentScannerException catch (error) {
    if (error.code == 'permission_denied') return (opened: true, shots: null);
    debugPrint('document scanner unavailable: $error');
    return (opened: false, shots: null);
  } catch (error) {
    debugPrint('document scanner unavailable: $error');
    return (opened: false, shots: null);
  }
}

Future<ScanShots?> _plainCamera() async {
  try {
    final shot = await ImagePicker().pickImage(source: ImageSource.camera, imageQuality: 95);
    if (shot == null) return null;
    return ScanShots([shot.path], fromScanner: false);
  } catch (_) {
    return null;
  }
}

/// "Choose from gallery": several pictures; empty when the person backs out.
Future<List<String>> pickGalleryImages() async {
  final ask = await _willAsk(camera: false);
  if (ask) _shown('photos');
  try {
    final files = await ImagePicker().pickMultiImage(imageQuality: 95);
    if (ask) await _answered('photos');
    return [for (final file in files) file.path];
  } catch (_) {
    if (ask) await _answered('photos');
    return const [];
  }
}

/// True only when the system dialog will actually appear. iOS reads the real
/// camera / photo status. Android uses the permission plugin.
Future<bool> _willAsk({required bool camera}) async {
  try {
    if (Platform.isIOS) {
      final state = await PlatformBridge.iosAccessState();
      return state[camera ? 'camera' : 'photo'] == 'notDetermined';
    }
    if (camera) return (await Permission.camera.status).isDenied;
    final photos = await Permission.photos.status;
    if (photos.isGranted || photos.isLimited || photos.isRestricted || photos.isPermanentlyDenied) return false;
    if (photos.isDenied) return true;
    return (await Permission.storage.status).isDenied;
  } catch (_) {
    return false;
  }
}

void _shown(String type) {
  IosAnalytics.permission(
    type: type,
    status: 'prompt_shown',
    trigger: 'feature_click',
    popup: 'system_dialog',
    attempt: IosAnalytics.beginAsk(type),
  );
}

Future<void> _answered(String type) async {
  String status;
  try {
    if (Platform.isIOS) {
      final state = await PlatformBridge.iosAccessState();
      final value = state[type == 'camera' ? 'camera' : 'photo'] ?? '';
      status = switch (value) {
        'authorized' || 'limited' => 'granted',
        'restricted' => 'permanently_denied',
        'notDetermined' => '',
        _ => 'denied',
      };
    } else {
      final current = type == 'camera' ? await Permission.camera.status : await Permission.photos.status;
      status = current.isGranted || current.isLimited
          ? 'granted'
          : (current.isPermanentlyDenied || current.isRestricted ? 'permanently_denied' : (current.isDenied ? 'denied' : ''));
    }
  } catch (_) {
    return;
  }
  if (status.isEmpty) return;
  IosAnalytics.permission(
    type: type,
    status: status,
    trigger: 'feature_click',
    popup: 'system_dialog',
    attempt: IosAnalytics.currentAsk(type),
  );
}

/// The scanner keeps its pictures in its own folder, which it may clean; copy them to ours.
Future<List<String>> _keep(List<String> paths) async {
  final dir = Directory(p.join((await getTemporaryDirectory()).path, 'scan'));
  await dir.create(recursive: true);
  final out = <String>[];
  for (var i = 0; i < paths.length; i++) {
    final source = File(paths[i]);
    if (!await source.exists()) continue;
    final ext = p.extension(paths[i]).isEmpty ? '.jpg' : p.extension(paths[i]);
    final target = p.join(dir.path, 'scan_${DateTime.now().microsecondsSinceEpoch}_$i$ext');
    try {
      await source.copy(target);
      out.add(target);
    } catch (_) {
      out.add(paths[i]);
    }
  }
  return out;
}
