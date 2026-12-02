import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_scope.dart';
import '../../core/format.dart';
import '../../data/doc_entry.dart';
import '../../data/file_library.dart';
import '../../l10n/s.dart';
import '../../native/native_colors.dart';
import '../../native/native_drawables.dart';
import '../../native/native_icon.dart';
import '../../native/native_shapes.dart';
import '../../services/ios_analytics.dart';
import '../../services/platform_bridge.dart';
import '../../widgets/bookmark_pill.dart';
import '../../widgets/chrome.dart';
import '../../widgets/file_row.dart';
import '../reader/reader_page.dart';
import 'device_files.dart';
import 'files_ui.dart';

/// Opens a document like the Android app's FileActions.open: PDF, TXT, pictures, xlsx / ods /
/// csv, docx and pptx open in the app; the other Word / Excel / PowerPoint types (doc, rtf, odt,
/// xls, ppt, odp …) go to another app on the phone; anything else, or a type no app can open,
/// gets the "File type not supported" sheet. iOS: types the app doesn't open itself are shown
/// in QuickLook first (old Office, RTF, OpenDocument, iWork …), then the "Open in" menu.
Future<void> openEntry(BuildContext context, DocEntry entry, {String source = 'home'}) async {
  final scope = AppScope.of(context);
  final library = scope.library;
  // iOS iCloud Drive: a file that is only in iCloud is downloaded first.
  // A photo-library id is written to a real file only here, not while the list is on screen.
  if (!await ensureLocalFiles(context, [entry])) return;
  if (!context.mounted) return;
  final path = PlatformBridge.readableFile(entry.fullPath);
  if (!File(path).existsSync()) {
    showToast(context, S.of(context).t('fileGone'));
    return;
  }
    IosAnalytics.log('${entry.kind.name}_file_opened', {'file_type': entry.kind.name, 'source': source, 'result': opensInApp(entry.name) ? 'in_app' : 'external'});
    IosAnalytics.log('${entry.kind.name}_file_selected', {'item': entry.kind.name, 'file_type': entry.kind.name, 'source': source});
  if (opensInApp(entry.name)) {
    await library.markOpened(entry);
    if (!context.mounted) return;
    final fresh = library.entries.cast<DocEntry?>().firstWhere((e) => e?.id == entry.id, orElse: () => entry)!;
    final opened = path == fresh.fullPath ? fresh : fresh.copyWith(relativePath: path);
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ReaderPage(entry: opened, source: source)));
    return;
  }
  if (Platform.isIOS && await PlatformBridge.quickLook(path)) {
    if (entry.kind != DocKind.other) await library.markOpened(entry);
    return;
  }
  if (!context.mounted) return;
  if (entry.kind == DocKind.other) {
    await showUnsupported(context);
    return;
  }
  await library.markOpened(entry);
  // the system app chooser is not "leaving the app": no Welcome back after it
  scope.guard.arm(scope.settings);
  final opened = await PlatformBridge.openExternal(path);
  if (!opened && context.mounted) await showUnsupported(context);
}

/// iOS iCloud Drive: downloads files that are only in iCloud (their placeholders are listed under
/// the real names). False, with "File no longer exists", when one is gone or can't be downloaded.
/// Always true on Android.
Future<bool> ensureLocalFiles(BuildContext context, List<DocEntry> entries) async {
  if (!Platform.isIOS) return true;
  for (final entry in entries) {
    if (!await PlatformBridge.ensureLocal(entry.fullPath)) {
      if (context.mounted) showToast(context, S.of(context).t('fileGone'));
      return false;
    }
  }
  return true;
}

/// Opens a file found on the device (storage browser / All documents).
Future<void> openDevicePath(BuildContext context, DeviceItem item) async {
  final library = AppScope.of(context).library;
  final entry = await libraryEntryFor(library, item.path);
  if (!context.mounted) return;
  await openEntry(context, entry ?? deviceEntry(item));
}

/// The ⋮ menu for a file found on the device (long-press in Directories).
Future<void> showDeviceFileMenu(BuildContext context, DeviceItem item) async {
  final library = AppScope.of(context).library;
  final entry = await libraryEntryFor(library, item.path);
  if (!context.mounted) return;
  await showFileMenu(context, entry ?? deviceEntry(item));
}

/// "File type not supported" with OK and FAQ (sheet_unsupported.xml; FAQ: a short dialog listing
/// what opens where).
Future<void> showUnsupported(BuildContext context) async {
  final s = S.of(context);
  final faq = await showAppSheet<bool>(
    context,
    builder: (sheetContext) {
      final c = NC.of(sheetContext);
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const NativeIcon(ND.icUnsupported, width: 140, height: 120),
              const SizedBox(height: 10),
              Text(s.t('unsupportedTitle'), textAlign: TextAlign.center, style: sheetTitleStyle(sheetContext)),
              const SizedBox(height: 8),
              Text(
                s.t('unsupportedMessage'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, height: 1.45, color: c.textPrimary),
              ),
              const SizedBox(height: 18),
              NativePillButton(label: s.t('ok'), onPressed: () => Navigator.pop(sheetContext, false)),
              const SizedBox(height: 4),
              SizedBox(
                height: 40,
                child: InkWell(
                  onTap: () => Navigator.pop(sheetContext, true),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        NativeIcon(ND.icHelp, size: 16, tint: c.primary),
                        const SizedBox(width: 4),
                        Text(s.t('faq'), style: TextStyle(fontSize: 14, color: c.primary)),
                      ],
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
  if (faq != true || !context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(s.t('faq')),
      content: Text(s.t('unsupportedFaqMessage')),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text(s.t('ok')))],
    ),
  );
}

/// Bookmark / remove the bookmark, with the dark "Bookmarked" pill of the Android app.
Future<void> toggleBookmarkWithPill(BuildContext context, DocEntry entry) async {
  final library = AppScope.of(context).library;
  final current = library.entries.cast<DocEntry?>().firstWhere((e) => e?.id == entry.id, orElse: () => entry)!;
  final added = !current.bookmarked;
  await library.toggleBookmark(current);
  if (!context.mounted) return;
  showBookmarkPill(context, added: added);
}

/// [origin]: where the iPad share popover points (the tapped button); default: [context]'s
/// widget when it is small, else the middle of the screen.
Future<void> shareEntry(BuildContext context, DocEntry entry, {Rect? origin}) async {
  await shareEntries(context, [entry], origin: origin);
}

/// Shares one or several files in one share sheet.
Future<void> shareEntries(BuildContext context, List<DocEntry> entries, {Rect? origin}) async {
  if (entries.isEmpty) return;
  final scope = AppScope.of(context);
  final anchor = origin ?? shareOrigin(context);
  if (!await ensureLocalFiles(context, entries)) return;
  if (!context.mounted) return;
  final files = [
    for (final entry in entries)
      if (File(PlatformBridge.readableFile(entry.fullPath)).existsSync())
        XFile(PlatformBridge.readableFile(entry.fullPath)),
  ];
  if (files.isEmpty) {
    showToast(context, S.of(context).t('fileGone'));
    return;
  }
  scope.guard.arm(scope.settings);
  await Share.shareXFiles(files, sharePositionOrigin: anchor);
  final type = entries.length == 1 ? entries.first.kind.name : 'files';
  IosAnalytics.shared(contentType: type, count: files.length);
}

/// The path shown in the file sheets. iOS: files in the app's Documents folder the way the Files
/// app shows them ("On My iPhone › <app name> › library › convert › x.pdf"); the real path
/// elsewhere (picked folders) and on Android. Needs [PlatformBridge.iosAppInfo] to have run once
/// (see [loadDisplayPaths]); until then the real path.
String displayPath(String path, S s) {
  final info = PlatformBridge.iosAppInfoCached;
  if (!Platform.isIOS || info == null || info.documents.isEmpty) return path;
  final docs = p.normalize(info.documents);
  final file = p.normalize(path);
  // /var/… and /private/var/… are the same folder on iOS
  String strip(String value) => value.startsWith('/private/') ? value.substring('/private'.length) : value;
  if (!p.isWithin(strip(docs), strip(file))) return path;
  final parts = p.split(p.relative(strip(file), from: strip(docs)));
  return [s.t('onMyDevice', {'device': info.device}), info.name, ...parts].join(' › ');
}

/// Loads what [displayPath] needs (iOS).
Future<void> loadDisplayPaths() async {
  await PlatformBridge.iosAppInfo();
}

/// Grey circle behind the menu icons (Android bg_circle_action: @color/surface_variant).
Color actionCircleColor(BuildContext context) => NC.of(context).surfaceVariant;

/// One icon + label tile of the ⋮ sheets (Android item_file_action): a 48dp surface_variant
/// circle with a 22dp primary icon, the 13sp label 8dp below, borderless ripple. Give the native
/// [drawable] (ic_share, ic_rename …); [icon] is the Material fallback when there is none.
class FileActionTile extends StatelessWidget {
  const FileActionTile({super.key, this.icon, this.drawable, required this.label, required this.onTap, this.danger = false});

  final IconData? icon;
  final NDrawable? drawable;
  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = NC.of(context);
    final tint = danger ? c.danger : c.dsFilesGlyph;
    final art = drawable;
    return InkResponse(
      onTap: onTap,
      radius: 44,
      child: Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 10, left: 2, right: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(color: c.accentContainer, shape: BoxShape.circle),
              alignment: Alignment.center,
              child: art != null ? NativeIcon(art, size: 22, tint: tint) : Icon(icon ?? Icons.circle_outlined, size: 22, color: tint),
            ),
            const SizedBox(height: 8),
            Text(
              label,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: c.textPrimary),
            ),
          ],
        ),
      ),
    );
  }
}

/// Header of the ⋮ sheet (sheet_file_menu.xml, "Plum deck"): a soft surface_variant card (16 dp
/// corners, 16 dp from the sides) with the 44 dp type circle, the name (15 sp medium), the full
/// path (12 sp, 2 lines) and a chevron; tapping it opens the info sheet.
class FileMenuHeader extends StatelessWidget {
  const FileMenuHeader({super.key, required this.entry, required this.onTap});

  final DocEntry entry;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = NC.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Material(
        color: c.surfaceVariant,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          splashColor: c.rowPressed,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 12, 10, 12),
            child: Row(
              children: [
                FileKindIcon(kind: entry.kind, size: 44),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.name,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: c.textPrimary),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        displayPath(entry.fullPath, S.of(context)),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: c.textSecondary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                NativeMirrorIcon(ND.dsFilesIcChevron, size: 20, tint: c.navbarOff),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// item_file_action.xml: a 52 dp row (20 dp padding) with a 32 dp accent_container circle and the
/// 18 dp glyph in ds_files_glyph, then the 15 sp label; Delete is drawn in the danger colour.
class FileActionRow extends StatelessWidget {
  const FileActionRow({super.key, required this.drawable, required this.label, required this.onTap, this.danger = false});

  final NDrawable drawable;
  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = NC.of(context);
    final tint = danger ? c.danger : c.dsFilesGlyph;
    return InkWell(
      onTap: onTap,
      splashColor: c.rowPressed,
      child: SizedBox(
        height: 52,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: c.accentContainer, shape: BoxShape.circle),
                child: NativeIcon(drawable, size: 18, tint: tint),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, color: danger ? c.danger : c.textPrimary)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A direction icon (chevron) that points the reading direction in RTL languages.
class NativeMirrorIcon extends StatelessWidget {
  const NativeMirrorIcon(this.drawable, {super.key, this.size, this.tint});

  final NDrawable drawable;
  final double? size;
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    final icon = NativeIcon(drawable, size: size, tint: tint);
    return Directionality.of(context) == TextDirection.rtl ? Transform.flip(flipX: true, child: icon) : icon;
  }
}

/// The ⋮ sheet of a file row, like the Android sheet_file_menu ("Plum deck"): handle, the file card
/// (→ info), then Share, Rename, To home screen (Android) / app icon menu (iOS), Save to Drive, a
/// hairline and Delete. Completes once the chosen action is done, so lists can reload afterwards.
Future<void> showFileMenu(BuildContext context, DocEntry entry) async {
  final s = S.of(context);
  final actions = <(NDrawable, String, Future<void> Function())>[
    (ND.dsFilesIcShare, s.t('share'), () => shareEntry(context, entry)),
    (ND.dsFilesIcRename, s.t('rename'), () => renameEntry(context, entry)),
    (ND.dsFilesIcHomeAdd, homeScreenLabel(s), () => addToHomeScreen(context, entry)),
    (ND.dsFilesIcDrive, s.t('saveToDrive'), () => saveToDrive(context, entry)),
    (ND.dsFilesIcDelete, s.t('delete'), () => confirmDelete(context, entry)),
  ];
  await loadDisplayPaths();
  if (!context.mounted) return;
  final chosen = await showAppSheet<int>(
    context,
    builder: (sheet) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetHandle(),
            FileMenuHeader(entry: entry, onTap: () => Navigator.pop(sheet, -1)),
            for (var i = 0; i < actions.length; i++) ...[
              if (i == actions.length - 1)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(68, 4, 20, 4),
                  child: Container(height: 1, color: NC.of(sheet).divider),
                ),
              FileActionRow(
                drawable: actions[i].$1,
                label: actions[i].$2,
                danger: i == actions.length - 1,
                onTap: () => Navigator.pop(sheet, i),
              ),
            ],
          ],
        ),
      ),
    ),
  );
  if (chosen == null || !context.mounted) return;
  if (chosen == -1) {
    await showDetails(context, entry);
    return;
  }
  if (chosen >= 0 && chosen < actions.length) await actions[chosen].$3();
}

/// Info sheet (Android sheet_file_info): icon, name, size, "Storage path" with the full path,
/// "Last modified" as HH:mm  MM/dd/yyyy, and a close button. iOS: the path as the Files app
/// shows it for files in the app's folder ([displayPath]).
Future<void> showDetails(BuildContext context, DocEntry entry) async {
  await loadDisplayPaths();
  if (!context.mounted) return;
  final s = S.of(context);
  String two(int v) => v.toString().padLeft(2, '0');
  final m = entry.modified;
  final when = '${two(m.hour)}:${two(m.minute)}  ${two(m.month)}/${two(m.day)}/${m.year}';
  return showAppSheet<void>(
    context,
    builder: (sheet) {
      final c = NC.of(sheet);
      final label = TextStyle(fontSize: 13, color: c.textSecondary);
      final value = TextStyle(fontSize: 14, color: c.textPrimary);
      return SafeArea(
        top: false,
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(child: FileKindIcon(kind: entry.kind, size: 52)),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: Text(entry.name, textAlign: TextAlign.center, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: c.textPrimary)),
                  ),
                  const SizedBox(height: 2),
                  SizedBox(
                    width: double.infinity,
                    child: Text(formatBytes(entry.bytes), textAlign: TextAlign.center, style: label),
                  ),
                  const SizedBox(height: 24),
                  Text(s.t('fileInfoStoragePath'), style: label),
                  const SizedBox(height: 4),
                  SelectableText(displayPath(entry.fullPath, s), style: value),
                  const SizedBox(height: 18),
                  Text(s.t('fileInfoLastModified'), style: label),
                  const SizedBox(height: 4),
                  Text(when, style: value),
                ],
              ),
            ),
            SheetCloseButton(tooltip: s.t('cancel'), onTap: () => Navigator.pop(sheet)),
          ],
        ),
      );
    },
  );
}

/// Rename sheet (Android sheet_rename): the name without its extension, all selected, a clear
/// button, an error line ("Name cannot be empty" …), Cancel / OK; "Renamed" when it worked.
/// Returns the renamed entry, or null when nothing changed.
Future<DocEntry?> renameEntry(BuildContext context, DocEntry entry) async {
  if (!await ensureLocalFiles(context, [entry])) return null;
  if (!context.mounted) return null;
  final s = S.of(context);
  final library = AppScope.of(context).library;
  final dot = entry.name.lastIndexOf('.');
  final base = dot > 0 ? entry.name.substring(0, dot) : entry.name;
  final controller = TextEditingController(text: base);
  controller.selection = TextSelection(baseOffset: 0, extentOffset: base.length);
  String? error;
  var busy = false;
  final renamed = await showAppSheet<bool>(
    context,
    builder: (sheet) => StatefulBuilder(
      builder: (sheetContext, setSheet) {
        final c = NC.of(sheetContext);
        Future<void> submit() async {
          if (busy) return;
          final text = controller.text.trim();
          if (text == base) {
            Navigator.pop(sheet, false);
            return;
          }
          String? local;
          if (text.isEmpty) {
            local = 'renameEmpty';
          } else if (RegExp(r'[\\/:*?"<>|]').hasMatch(text)) {
            local = 'renameInvalid';
          }
          if (local != null) {
            final message = s.t(local);
            setSheet(() => error = message);
            return;
          }
          setSheet(() => busy = true);
          RenameResult result;
          try {
            result = await library.renameChecked(entry, text);
          } catch (_) {
            result = RenameResult.failed;
          }
          if (!sheetContext.mounted) return;
          setSheet(() => busy = false);
          final key = switch (result) {
            RenameResult.ok => null,
            RenameResult.empty => 'renameEmpty',
            RenameResult.invalid => 'renameInvalid',
            RenameResult.exists => 'renameExists',
            RenameResult.failed => 'renameFailed',
          };
          if (key == null) {
            Navigator.pop(sheet, true);
          } else {
            setSheet(() => error = s.t(key));
          }
        }

        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(child: Text(s.t('rename'), style: sheetTitleStyle(sheetContext))),
                const SizedBox(height: 16),
                // bg_rename_field: surface, 1.5dp primary outline, 10dp corners
                Container(
                  height: 50,
                  padding: const EdgeInsetsDirectional.only(start: 12, end: 4),
                  decoration: NS.bgRenameField(sheetContext),
                  child: Row(
                    children: [
                      Expanded(
                        child: NativeTextField(
                          controller: controller,
                          hint: '',
                          autofocus: true,
                          textInputAction: TextInputAction.done,
                          onChanged: (_) => setSheet(() => error = null),
                          onSubmitted: (_) => submit(),
                        ),
                      ),
                      // INVISIBLE (keeps its place) when the field is empty
                      Visibility(
                        visible: controller.text.isNotEmpty,
                        maintainSize: true,
                        maintainAnimation: true,
                        maintainState: true,
                        child: RowIconButton(
                          drawable: ND.icClose,
                          size: 36,
                          padding: 10,
                          tint: c.textSecondary,
                          onTap: () => setSheet(() {
                            controller.clear();
                            error = null;
                          }),
                        ),
                      ),
                    ],
                  ),
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(error!, style: TextStyle(fontSize: 12, color: c.danger)),
                  ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      child: NativePillButton(label: s.t('cancel'), gray: true, onPressed: () => Navigator.pop(sheet, false)),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: NativePillButton(label: s.t('ok'), onPressed: busy ? null : submit),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
  final newName = '${controller.text.trim()}${dot > 0 ? entry.name.substring(dot) : ''}';
  controller.dispose();
  if (renamed != true || !context.mounted) return null;
  showToast(context, s.t('renamed'));
  for (final e in library.entries) {
    if (e.id == entry.id) return e;
  }
  for (final e in library.entries) {
    if (!e.inBin && e.name == newName) return e;
  }
  return null;
}

/// "To home screen" (Android) / "Add to app icon menu" (iOS).
String homeScreenLabel(S s) => s.t(Platform.isIOS ? 'addToAppIconMenu' : 'toHomeScreen');

/// "To home screen": on Xiaomi / Redmi / POCO the "Home screen shortcuts" permission sheet comes
/// first (once); then the launcher is asked to pin a shortcut with the file type's icon.
/// iOS: the file becomes one of the app icon's Home Screen quick actions (long-press the icon;
/// the 4 newest).
Future<void> addToHomeScreen(BuildContext context, DocEntry entry) async {
  final s = S.of(context);
  if (Platform.isIOS) {
    final added = await PlatformBridge.pinShortcut(entry.fullPath, entry.name, kind: entry.kind.name);
    if (!context.mounted) return;
    showToast(context, s.t(added ? 'appIconMenuAdded' : 'fileGone'));
    return;
  }
  if (!Platform.isAndroid) return;
  final prefs = await SharedPreferences.getInstance();
  final xiaomi = await PlatformBridge.isXiaomi();
  if (!context.mounted) return;
  if (xiaomi && !(prefs.getBool('shortcut_permission_asked') ?? false)) {
    final allow = await _shortcutPermissionSheet(context);
    if (allow != true) return;
    await prefs.setBool('shortcut_permission_asked', true);
    if (!context.mounted) return;
    final scope = AppScope.of(context);
    scope.guard.arm(scope.settings);
    await PlatformBridge.openAppDetails();
    return;
  }
  final ok = await PlatformBridge.pinShortcut(entry.fullPath, entry.name, kind: entry.kind.name);
  if (!context.mounted) return;
  showToast(context, ok ? s.t('shortcutAdded') : s.t('shortcutNotSupported'));
}

Future<bool?> _shortcutPermissionSheet(BuildContext context) {
  final s = S.of(context);
  return showAppSheet<bool>(
    context,
    builder: (sheet) {
      final c = NC.of(sheet);
      return SafeArea(
        top: false,
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const NativeIcon(ND.icShortcutPermission, width: 140, height: 110),
                  const SizedBox(height: 12),
                  Text(s.t('shortcutPermissionTitle'), textAlign: TextAlign.center, style: sheetTitleStyle(sheet)),
                  const SizedBox(height: 8),
                  Text.rich(
                    _quotedInPrimary(s.t('shortcutPermissionMessage'), c.primary),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: c.textPrimary),
                  ),
                  const SizedBox(height: 20),
                  NativePillButton(label: s.t('allow'), onPressed: () => Navigator.pop(sheet, true)),
                ],
              ),
            ),
            SheetCloseButton(tooltip: s.t('cancel'), onTap: () => Navigator.pop(sheet, false)),
          ],
        ),
      );
    },
  );
}

/// The quoted part ("Home screen shortcuts") in primary, like the native `<font color>` message.
TextSpan _quotedInPrimary(String text, Color primary) {
  final match = RegExp('["\u201C\u201E\u00AB\u300C\u300E\u2018](.+?)["\u201D\u201C\u00BB\u300D\u300F\u2019]').firstMatch(text);
  if (match == null) return TextSpan(text: text);
  return TextSpan(children: [
    TextSpan(text: text.substring(0, match.start)),
    TextSpan(text: match.group(0), style: TextStyle(color: primary)),
    TextSpan(text: text.substring(match.end)),
  ]);
}

/// "Save to Drive": the file goes straight to the Google Drive app's upload screen; without the
/// Drive app, "Couldn't save to Google Drive" with Install (Google Play). iOS: the Files export
/// picker (Google Drive is one of its locations); a failure shows "Couldn't save to Google Drive".
Future<void> saveToDrive(BuildContext context, DocEntry entry) async {
  final s = S.of(context);
  if (!await ensureLocalFiles(context, [entry])) return;
  if (!context.mounted) return;
  final path = PlatformBridge.readableFile(entry.fullPath);
  if (!File(path).existsSync()) {
    showToast(context, s.t('fileGone'));
    return;
  }
  final scope = AppScope.of(context);
  scope.guard.arm(scope.settings);
  final result = await PlatformBridge.saveToDrive(path);
  if (result == 'ok' || result == 'cancelled' || !context.mounted) return;
  if (Platform.isIOS) {
    showToast(context, s.t('driveSaveFailedTitle'));
    return;
  }
  final install = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(s.t('driveSaveFailedTitle')),
      content: Text(s.t('driveAppMissing')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(s.t('cancel'))),
        TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(s.t('driveInstall'))),
      ],
    ),
  );
  if (install != true || !context.mounted) return;
  scope.guard.arm(scope.settings);
  const id = 'com.google.android.apps.docs';
  try {
    final market = await launchUrl(Uri.parse('market://details?id=$id'), mode: LaunchMode.externalApplication);
    if (market) return;
  } catch (_) {
    // no Play Store app: the web page
  }
  try {
    await launchUrl(Uri.parse('https://play.google.com/store/apps/details?id=$id'), mode: LaunchMode.externalApplication);
  } catch (error) {
    debugPrint('install drive: $error');
  }
}

Future<void> confirmDelete(BuildContext context, DocEntry entry) async {
  await confirmDeleteMany(context, [entry]);
}

/// "Move to recycle bin or delete?" for one or several files. Returns true when files were
/// moved / deleted.
Future<bool> confirmDeleteMany(BuildContext context, List<DocEntry> entries) async {
  if (entries.isEmpty) return false;
  final s = S.of(context);
  final choice = await showAppSheet<String>(
    context,
    builder: (sheetContext) {
      final c = NC.of(sheetContext);
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(s.t('recycleTitle'), textAlign: TextAlign.center, style: sheetTitleStyle(sheetContext)),
              const SizedBox(height: 10),
              Text(s.t('recycleMessage'), textAlign: TextAlign.center, style: TextStyle(fontSize: 14, color: c.textPrimary)),
              const SizedBox(height: 20),
              NativePillButton(label: s.t('moveToBin'), onPressed: () => Navigator.pop(sheetContext, 'bin')),
              const SizedBox(height: 12),
              NativePillButton(
                label: s.t('deleteDirectly'),
                gray: true,
                textColor: c.danger,
                onPressed: () => Navigator.pop(sheetContext, 'forever'),
              ),
            ],
          ),
        ),
      );
    },
  );
  if (!context.mounted || choice == null) return false;
  if (!await ensureLocalFiles(context, entries)) return false;
  if (!context.mounted) return false;
  final library = AppScope.of(context).library;
  final toBin = choice == 'bin';
  final done = toBin ? await library.moveManyToBin(entries) : await library.deleteManyForever(entries);
  if (!context.mounted) return done > 0;
  if (done > 0) showToast(context, s.t(toBin ? 'movedToBinCount' : 'deletedCount', {'count': '$done'}));
  if (done < entries.length) showToast(context, s.t('deleteSomeFailed'));
  return done > 0;
}

/// [FileLibrary] entry with this id as it is now (after a rename / bookmark), or [entry].
DocEntry currentEntry(FileLibrary library, DocEntry entry) {
  for (final e in library.entries) {
    if (e.id == entry.id) return e;
  }
  return entry;
}
