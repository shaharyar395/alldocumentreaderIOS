import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/ios_analytics.dart';
import '../../services/platform_bridge.dart';

import '../../app_scope.dart';
import '../../data/doc_entry.dart';
import '../../l10n/s.dart';
import '../../native/native_colors.dart';
import '../../native/native_drawables.dart';
import '../../services/pdf_tools.dart';
import '../../widgets/banner_slot.dart';
import '../../widgets/chrome.dart';
import '../../widgets/file_row.dart' show MiddleEllipsisText;
import '../create/success_page.dart';
import '../create/tool_widgets.dart' hide NativeIconButton;
import '../files/file_actions.dart';
import '../settings/native_bars.dart';
import 'file_zoom.dart';

/// Pictures (JPG, PNG …): pinch / double-tap zoom, tap to hide the bars, Convert to PDF,
/// bookmark, share and the ⋮ menu — like the Android ImageViewerActivity.
class ImageViewerPage extends StatefulWidget {
  const ImageViewerPage({super.key, required this.entry});

  final DocEntry entry;

  @override
  State<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<ImageViewerPage> {
  late DocEntry _entry = widget.entry;
  final _zoom = TransformationController();
  Offset _tapAt = Offset.zero;
  bool _chrome = true;
  bool _barsHidden = false;
  bool _converting = false;
  Uint8List? _bytes;
  bool _loadingImage = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _loadImage();
  }

  /// Photo-library items are not files (`/ph/...`), and iPhone photos are often HEIC, which
  /// Flutter's decoder rejects. iOS draws them through UIImage and hands back a JPEG.
  Future<void> _loadImage() async {
    final source = _entry.fullPath;
    final readable = PlatformBridge.readableFile(source);
    Uint8List? bytes;
    if (Platform.isIOS) {
      bytes = await PlatformBridge.imagePreview(source);
      if ((bytes == null || bytes.isEmpty) && readable != source) {
        bytes = await PlatformBridge.imagePreview(readable);
      }
    }
    if (bytes == null || bytes.isEmpty) {
      try {
        final file = File(readable);
        if (await file.exists()) bytes = await file.readAsBytes();
      } catch (_) {
        bytes = null;
      }
    }
    if (!mounted) return;
    setState(() {
      _bytes = (bytes == null || bytes.isEmpty) ? null : bytes;
      _failed = bytes == null || bytes.isEmpty;
      _loadingImage = false;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final library = AppScope.of(context).library;
    for (final entry in library.entries) {
      if (entry.id == _entry.id) {
        _entry = _opened(entry);
        break;
      }
    }
  }

  @override
  void dispose() {
    _zoom.dispose();
    if (_barsHidden) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    }
    super.dispose();
  }

  void _toggleChrome() {
    setState(() => _chrome = !_chrome);
    _barsHidden = !_chrome;
    if (_chrome) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: const [SystemUiOverlay.bottom]);
    }
  }

  void _toggleZoom() {
    if (_zoom.value.getMaxScaleOnAxis() > 1.2) {
      _zoom.value = Matrix4.identity();
      return;
    }
    const scale = 2.5;
    _zoom.value = Matrix4.diagonal3Values(scale, scale, 1)
      ..setTranslationRaw(-_tapAt.dx * (scale - 1), -_tapAt.dy * (scale - 1), 0);
  }

  /// Convert to PDF → "Converting… (x%)" → Converted successfully (like the other converters).
  Future<void> _convert() async {
    if (_converting) return;
    IosAnalytics.featureStart('image_to_pdf', source: 'image_viewer');
    final s = S.of(context);
    final scope = AppScope.of(context);
    final name = _entry.name;
    setState(() => _converting = true);
    final pill = ProgressPill(context)..show(s.t('convertingProgress', {'percent': '0'}));
    DocEntry? saved;
    try {
      final bytes = _bytes ?? await File(PlatformBridge.readableFile(_entry.fullPath)).readAsBytes();
      final pdf = await imagesToPdf(
        [bytes],
        onProgress: (value) => pill.show(s.t('convertingProgress', {'percent': '${(value * 100).clamp(0, 99).round()}'})),
      );
      final dot = name.lastIndexOf('.');
      final stem = dot > 0 ? name.substring(0, dot) : name;
      saved = await scope.library.importBytes(pdf, name: '$stem.pdf', folder: 'convert');
    } catch (_) {
      saved = null;
    }
    pill.dismiss();
    if (!mounted) return;
    setState(() => _converting = false);
    final result = saved;
    if (result == null) {
      showToast(context, s.t('convertFailed'));
      return;
    }
    await scope.ads.showInterstitial(force: true, wait: true);
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SuccessPage(entry: result, kind: ResultKind.converted, feature: s.t('imageToPdf'), featureKey: 'image_to_pdf'),
      ),
    );
  }

  /// ⋮: the file menu (Share, Rename, To home screen, Save to Drive, Delete), like the Android
  /// ImageViewerActivity; the viewer closes when the picture was deleted.
  Future<void> _menu() async {
    final library = AppScope.of(context).library;
    await showFileMenu(context, _entry);
    if (!mounted) return;
    final current = library.entries.cast<DocEntry?>().firstWhere((e) => e?.id == _entry.id, orElse: () => null);
    if (current == null || current.inBin || !_stillThere(current)) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _entry = _opened(current));
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final nc = NC.of(context);
    // activity_image_viewer.xml: @color/surface_variant behind the picture, a 56dp
    // @color/surface bar (elevation 2dp): back, name, bookmark, share, convert, ⋮
    return Scaffold(
      backgroundColor: nc.surfaceVariant,
      body: SafeArea(
        top: !_chrome,
        child: Column(
          children: [
            if (_chrome)
              Material(
                color: nc.surface,
                elevation: 2,
                child: SafeArea(
                  bottom: false,
                  left: false,
                  right: false,
                  child: SizedBox(
                    height: 56,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Row(
                        children: [
                          const NativeBackButton(),
                          Expanded(
                            child: MiddleEllipsisText(
                              _entry.name,
                              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w500, color: nc.textPrimary),
                            ),
                          ),
                          NativeIconButton(
                            icon: _entry.bookmarked ? ND.icBookmark : ND.icBookmarkBorder,
                            tint: nc.textPrimary,
                            tooltip: _entry.bookmarked ? s.t('removeBookmark') : s.t('bookmark'),
                            onTap: () => toggleBookmarkWithPill(context, _entry),
                          ),
                          NativeIconButton(
                            icon: ND.icShare,
                            tint: nc.textPrimary,
                            tooltip: s.t('share'),
                            onTap: () => shareEntry(context, _entry),
                          ),
                          if (_converting)
                            SizedBox(
                              width: 44,
                              height: 44,
                              child: Center(
                                child: SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: nc.primary),
                                ),
                              ),
                            )
                          else
                            NativeIconButton(
                              icon: ND.icConvertPdf,
                              tint: nc.textPrimary,
                              tooltip: s.t('convertToPdf'),
                              onTap: _convert,
                            ),
                          NativeIconButton(icon: ND.icMoreVert, tint: nc.textPrimary, onTap: _menu),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            Expanded(
              child: FileZoom(
                controller: _zoom,
                maxScale: 6,
                freePan: true,
                onTap: _toggleChrome,
                onDoubleTap: (position) {
                  _tapAt = position;
                  _toggleZoom();
                },
                child: SizedBox.expand(
                  child: _picture(s, nc),
                ),
              ),
            ),
            const BannerSlot(unit: 2, placement: 'reader_banner'),
          ],
        ),
      ),
    );
  }

  DocEntry _opened(DocEntry entry) {
    final readable = PlatformBridge.readableFile(entry.fullPath);
    return readable == entry.fullPath ? entry : entry.copyWith(relativePath: readable);
  }

  /// Photo-library ids stay valid after the library entry is refreshed. A real file must still exist.
  bool _stillThere(DocEntry entry) {
    if (entry.fullPath.startsWith('/ph/')) return true;
    return File(PlatformBridge.readableFile(entry.fullPath)).existsSync();
  }

  Widget _picture(S s, NC nc) {
    final bytes = _bytes;
    if (_loadingImage) {
      return Center(child: CircularProgressIndicator(color: nc.primary));
    }
    if (_failed || bytes == null) {
      return Center(child: Text(s.t('unsupportedFile'), style: TextStyle(color: nc.textPrimary, fontSize: 15)));
    }
    return Image.memory(
      bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => Center(
        child: Text(s.t('unsupportedFile'), style: TextStyle(color: nc.textPrimary, fontSize: 15)),
      ),
    );
  }
}
