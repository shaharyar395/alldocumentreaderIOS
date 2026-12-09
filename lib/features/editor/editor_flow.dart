import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../app_scope.dart';
import '../../data/doc_entry.dart';
import '../../l10n/s.dart';
import '../../services/pdf_tools.dart';
import '../../services/platform_bridge.dart';
import '../../widgets/chrome.dart';
import '../create/pdf_picker_page.dart';
import '../create/tool_widgets.dart';
import '../reader/doc_pages.dart';
import '../reader/reader_page.dart';
import 'manage_pages_page.dart';
import 'markup_page.dart';

/// Tools of the PDF editor. [text] = Add text, [editText] = Edit text (retype a line of the PDF),
/// [image] = Add image, [sign] = Sign, [none] = no panel (the reader's pen, the widget's Edit PDF),
/// the others are Annotate tools.
enum MarkTool { pen, highlight, underline, strike, eraser, text, image, sign, editText, none }

String _pickEvent(MarkTool tool) => switch (tool) {
  MarkTool.editText => 'edit_text_pick_file_tapped',
  MarkTool.text => 'add_text_pick_file_tapped',
  MarkTool.sign => 'sign_pick_file_tapped',
  MarkTool.none => 'pdf_edit_pick_file_tapped',
  _ => 'annotate_pick_file_tapped',
};

/// The PDF editor with [tool], showing [page] (0-based) first. With an [entry] (the reader's
/// pen, a result page) it opens on top of the current screen; from Tools / the widget it first
/// asks "Select a file" (PDFs and pictures — a picture becomes a PDF first) and then opens the
/// reader with the editor on top, so back from the editor lands in the reader, like the Android
/// app. Returns true when the PDF was saved (the caller reloads it, like ViewerActivity does on
/// RESULT_OK).
Future<bool> openMarkup(
  BuildContext context, {
  DocEntry? entry,
  MarkTool tool = MarkTool.pen,
  int page = 0,
  List<DocPage>? officePages,
}) async {
  if (entry != null) {
    final office = officePages != null && officePages.isNotEmpty;
    if (entry.kind != DocKind.pdf && !office) {
      showToast(context, S.of(context).t('noTextLayer'));
      return false;
    }
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => MarkupPage(entry: entry, tool: tool, page: page, officePages: office ? officePages : null)),
    );
    return saved ?? false;
  }
  final target = await pickPdfOrImage(context, pickEvent: _pickEvent(tool), addFromFiles: tool == MarkTool.editText);
  if (!context.mounted || target == null) return false;
  final navigator = Navigator.of(context);
  await AppScope.of(context).library.markOpened(target);
  // the reader under the editor (not awaited: it stays open below)
  final reader = MaterialPageRoute<void>(builder: (_) => ReaderPage(entry: target));
  navigator.push(reader);
  final saved = await navigator.push<bool>(MaterialPageRoute<bool>(builder: (_) => MarkupPage(entry: target, tool: tool))) ?? false;
  // the reader below shows the saved PDF
  if (saved && reader.isActive) {
    navigator.replace(oldRoute: reader, newRoute: MaterialPageRoute<void>(builder: (_) => ReaderPage(entry: target)));
  }
  return saved;
}

/// Manage pages: [entry], or "Select a file" with PDFs and pictures.
Future<void> openManagePages(BuildContext context, {DocEntry? entry}) async {
  final target = entry ?? await pickPdfOrImage(context, pickEvent: 'manage_pages_pick_file_tapped');
  if (!context.mounted || target == null) return;
  if (target.kind != DocKind.pdf) {
    showToast(context, S.of(context).t('noTextLayer'));
    return;
  }
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ManagePagesPage(entry: target)));
}

/// "Select a file" for the edit / pages / print tools: the PDFs and pictures on the phone
/// (Browse for others). A picture is turned into a PDF first ("Converting… (x%)"), like the
/// Android PickFileActivity.
Future<DocEntry?> pickPdfOrImage(BuildContext context, {String? pickEvent, bool addFromFiles = false}) async {
  final scope = AppScope.of(context);
  final pick = await pickOnePdf(
    context,
    kinds: const {DocKind.pdf, DocKind.image},
    extensions: const ['pdf', 'jpg', 'jpeg', 'png', 'webp', 'bmp', 'gif', 'heic', 'heif'],
    pickEvent: pickEvent,
    addFromFiles: addFromFiles,
  );
  if (pick == null || !context.mounted) return null;
  final kind = kindForName(pick.name);
  if (kind == DocKind.image) return imageToPdfEntry(context, pick.path, pick.name);
  if (kind != DocKind.pdf) {
    showToast(context, S.of(context).t('unsupportedTitle'));
    return null;
  }
  final entry = pick.entry;
  if (entry != null) return entry;
  // a file browsed from another app is copied in first, like an import
  return scope.library.importPath(pick.path, name: pick.name);
}

/// JPEG bytes the PDF writer can embed. iPhone pictures are often HEIC, or only a photo-library
/// id (`/ph/...`), and reading those raw bytes never gets past "Converting… (0%)".
Future<Uint8List?> _pictureBytes(String path) async {
  if (Platform.isIOS) {
    final preview = await PlatformBridge.imagePreview(path);
    if (preview != null && preview.isNotEmpty) return preview;
    if (await PlatformBridge.ensureLocal(path)) {
      final readable = PlatformBridge.readableFile(path);
      final again = await PlatformBridge.imagePreview(readable);
      if (again != null && again.isNotEmpty) return again;
      path = readable;
    }
  }
  final file = File(path);
  if (!await file.exists()) return null;
  return file.readAsBytes();
}

/// Converts the picture at [path] to a PDF saved with the converted files ("photo.pdf").
Future<DocEntry?> imageToPdfEntry(BuildContext context, String path, String name) async {
  final s = S.of(context);
  final library = AppScope.of(context).library;
  final pill = ProgressPill(context)..show(s.t('convertingProgress', {'percent': '0'}));
  DocEntry? saved;
  try {
    pill.show(s.t('convertingProgress', {'percent': '8'}));
    final bytes = await _pictureBytes(path);
    if (bytes == null || bytes.isEmpty) throw StateError('image');
    pill.show(s.t('convertingProgress', {'percent': '30'}));
    final pdf = await imagesToPdf(
      [bytes],
      onProgress: (value) => pill.show(s.t('convertingProgress', {'percent': '${(30 + value * 69).clamp(30, 99).round()}'})),
    );
    final stem = p.basenameWithoutExtension(name);
    saved = await library.importBytes(pdf, name: '${stem.isEmpty ? 'Image' : stem}.pdf', folder: 'convert');
  } catch (_) {
    saved = null;
  }
  pill.dismiss();
  if (saved == null && context.mounted) showToast(context, s.t('convertFailed'));
  return saved;
}
