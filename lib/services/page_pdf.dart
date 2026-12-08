import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../features/reader/doc_pages.dart';
import '../features/reader/sheet_parser.dart';
import 'office_layout.dart';

/// Word, TXT or PowerPoint → PDF using the same pages the viewer draws, so line breaks and
/// pictures match the file on screen. Runs on the UI isolate (text measurement needs it).
Future<Uint8List> viewOfficeToPdf(
  String path, {
  required bool slides,
  void Function(double progress)? onProgress,
  bool invert = false,
}) async {
  final bytes = slides ? await officeFileBytes(path) : await File(path).readAsBytes();
  onProgress?.call(0.04);
  final pages = await _pagesOf(path, bytes, slides: slides, onProgress: onProgress);
  if (pages.isEmpty) throw const FormatException('empty');
  return docPagesToPdf(pages, onProgress: (value) => onProgress?.call(0.45 + value * 0.54), invert: invert);
}

Future<List<DocPage>> _pagesOf(
  String path,
  Uint8List bytes, {
  required bool slides,
  void Function(double progress)? onProgress,
}) async {
  final lower = path.toLowerCase();
  if (slides) {
    final layout = await _layoutOffUi(bytes, slides: true);
    if (layout == null || layout.slides.isEmpty) throw const FormatException('binary office');
    onProgress?.call(0.2);
    return slidePages(layout);
  }
  if (lower.endsWith('.txt') || lower.endsWith('.text') || lower.endsWith('.log') || lower.endsWith('.md')) {
    final paginator = DocPaginator(blocks: textBlocks(decodeTextBytes(bytes)));
    while (paginator.layoutSome(8)) {
      onProgress?.call(0.08 + (paginator.readyPages / math.max(1, paginator.pages.length)) * 0.32);
      await Future<void>.delayed(Duration.zero);
    }
    onProgress?.call(0.4);
    return paginator.pages;
  }
  final layout = await _layoutOffUi(bytes, slides: false);
  if (layout == null) throw const FormatException('binary office');
  final paginator = DocPaginator.word(layout);
  while (paginator.layoutSome(8)) {
    onProgress?.call(0.08 + (paginator.readyPages / math.max(1, paginator.pages.length)) * 0.32);
    await Future<void>.delayed(Duration.zero);
  }
  return paginator.pages;
}

/// XML parsing of a large document stays off the screen isolate.
Future<OfficeLayout?> _layoutOffUi(Uint8List bytes, {required bool slides}) async {
  try {
    return await Isolate.run(() => readOfficeLayout(bytes, slides: slides));
  } catch (_) {
    return readOfficeLayout(bytes, slides: slides);
  }
}

/// One PDF page per laid-out page, the picture of that page filling it.
/// Pages are JPEG (not full-size PNG) and the file is written off the UI isolate:
/// a long Word document used to sit at 99% and then run out of memory inside [pw.Document.save].
Future<Uint8List> docPagesToPdf(List<DocPage> pages, {void Function(double progress)? onProgress, bool invert = false}) async {
  ReceivePort? incoming;
  SendPort? send;
  try {
    incoming = ReceivePort();
    await Isolate.spawn(_jpegWorker, incoming.sendPort);
    send = await incoming.first as SendPort;
  } catch (_) {
    incoming?.close();
    incoming = null;
  }
  final shots = <(Uint8List, double, double)>[];
  try {
    for (var i = 0; i < pages.length; i++) {
      final page = pages[i];
      onProgress?.call(i / pages.length);
      final raw = await _rasterize(page);
      final Uint8List jpeg;
      if (send != null) {
        final reply = ReceivePort();
        send.send([reply.sendPort, raw.bytes, raw.width, raw.height, invert]);
        jpeg = await reply.first as Uint8List;
        reply.close();
      } else {
        jpeg = _encodeJpeg(raw.bytes, raw.width, raw.height, invert);
        await Future<void>.delayed(Duration.zero);
      }
      shots.add((jpeg, page.width, page.height));
      onProgress?.call((i + 1) / pages.length);
      await Future<void>.delayed(Duration.zero);
    }
  } finally {
    send?.send(null);
    incoming?.close();
  }
  return Isolate.run(() => _pdfFromShots(shots));
}

void _jpegWorker(SendPort send) {
  final incoming = ReceivePort();
  send.send(incoming.sendPort);
  incoming.listen((message) {
    if (message == null) {
      incoming.close();
      return;
    }
    final job = message as List<Object?>;
    final reply = job[0] as SendPort;
    reply.send(_encodeJpeg(job[1] as Uint8List, job[2] as int, job[3] as int, job[4] as bool));
  });
}

Uint8List _encodeJpeg(Uint8List rgba, int width, int height, bool invert) {
  final decoded = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: rgba.buffer,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  if (invert) {
    for (final pixel in decoded) {
      pixel.r = 255 - pixel.r;
      pixel.g = 255 - pixel.g;
      pixel.b = 255 - pixel.b;
    }
  }
  return img.encodeJpg(decoded, quality: 85);
}

Future<Uint8List> _pdfFromShots(List<(Uint8List, double, double)> shots) {
  final doc = pw.Document(compress: true);
  for (final (bytes, width, height) in shots) {
    final image = pw.MemoryImage(bytes);
    doc.addPage(
      pw.Page(
        pageFormat: PdfPageFormat(width, height),
        margin: pw.EdgeInsets.zero,
        build: (_) => pw.Image(image, width: width, height: height, fit: pw.BoxFit.fill),
      ),
    );
  }
  return doc.save();
}

Future<({Uint8List bytes, int width, int height})> _rasterize(DocPage page) async {
  // 1.5× stays sharp enough to read and is much smaller to copy than 2×.
  // JPEG, not PNG, so the file is not expanded back into full bitmaps when it is saved.
  final scale = math.min(1.5, 1280 / math.max(page.width, page.height));
  final width = math.max(1, (page.width * scale).round());
  final height = math.max(1, (page.height * scale).round());
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(scale);
  canvas.drawRect(Rect.fromLTWH(0, 0, page.width, page.height), Paint()..color = Color(page.background));
  for (final item in page.items) {
    switch (item) {
      case BoxItem box:
        final fill = box.fill;
        if (fill != null) {
          canvas.drawRect(box.rect, Paint()..color = Color(0xFF000000 | fill));
        }
        if (box.border) {
          canvas.drawRect(
            box.rect,
            Paint()
              ..color = const Color(0xFF6B7280)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 0.6,
          );
        }
      case ImageItem image:
        final codec = await ui.instantiateImageCodec(image.bytes);
        final frame = await codec.getNextFrame();
        final bitmap = frame.image;
        canvas.drawImageRect(
          bitmap,
          Rect.fromLTWH(0, 0, bitmap.width.toDouble(), bitmap.height.toDouble()),
          image.rect,
          Paint()..filterQuality = FilterQuality.medium,
        );
        bitmap.dispose();
        codec.dispose();
      case TextItem text:
        final shading = text.shading;
        if (shading != null) {
          canvas.drawRect(text.rect, Paint()..color = Color(0xFF000000 | shading));
        }
        final painter = layoutText(text.runs, text.align, text.rtl, text.lineSpacing, text.rect.width);
        painter.paint(canvas, text.rect.topLeft);
        painter.dispose();
    }
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  if (data == null) throw const FormatException('page');
  final raw = Uint8List.fromList(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  return (bytes: raw, width: width, height: height);
}
