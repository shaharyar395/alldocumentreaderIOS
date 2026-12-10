import Flutter
import GoogleMobileAds
import google_mobile_ads
import FirebaseCore
import FirebaseCrashlytics
import FirebaseInAppMessaging
import FirebaseMessaging
import MessageUI
import PDFKit
import Photos
import PhotosUI
import QuickLook
import StoreKit
import UIKit
import UserNotifications
import UniformTypeIdentifiers
import WidgetKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Drop a remembered on/off flag so Info.plist is what Crashlytics reads.
    // FirebaseCrashlyticsCollectionEnabled is true, so collection is on at process start.
    CrashlyticsReport.clearCollectionStickyFlag()
    // TODO: QA_DEBUG_VIEW - Remove before App Store production release.
    // Persists for a home-screen launch. The scheme's -FIRDebugEnabled argument
    // is only present when Xcode itself starts the app.
    UserDefaults.standard.set(true, forKey: "/google/firebase/debug_mode")
    UserDefaults.standard.set(true, forKey: "/google/measurement/debug_mode")
    FirebaseConfiguration.shared.setLoggerLevel(.debug)
    // StoreKit 2: listen for transactions from launch (renewals, Ask to Buy, refunds).
    Task { @MainActor in IAPStore.shared.start() }
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    // After the scene exists. Dart starts Firebase after the engine is up, so Crashlytics
    // installs its crash handler last and this gate can keep the in-app message renderer.
    FiamGate.shared.install()
    UIApplication.shared.registerForRemoteNotifications()
    return launched
  }

  /// Apple's push token. Runner.entitlements is aps-environment development for Debug and Release,
  /// so this token is a sandbox token. Set that before super: the Release messaging plugin then
  /// writes the same bytes as production, Firebase ignores that write, and no production
  /// registration is started.
  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    ApnsWait.shared.didRegister(deviceToken)
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    ApnsWait.shared.didFail(error)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    FLTGoogleMobileAdsPlugin.registerNativeAdFactory(
      engineBridge.pluginRegistry,
      factoryId: "resultNative",
      nativeAdFactory: ResultNativeFactory()
    )
    let messenger = engineBridge.applicationRegistrar.messenger()
    let channel = FlutterMethodChannel(
      name: "com.theoccess.alldocreader/platform",
      binaryMessenger: messenger
    )
    PlatformBridge.channel = channel
    PushPresent.installAfterPlugins()
    channel.setMethodCallHandler { call, result in
      if PlatformBridge.handleIap(call, result) { return }
      switch call.method {
      case "takePendingUri", "takePendingIncoming":
        // "Open in" / Files: a local path; a Home Screen quick action: {"uri": path, "shortcut": true}
        result(PlatformBridge.pending)
        PlatformBridge.pending = nil
      case "takePendingAction":
        result(PlatformBridge.pendingAction)
        PlatformBridge.pendingAction = nil
      case "appVersion":
        result(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
      case "registerApns":
        ApnsWait.shared.register(result)
      case "installedFromAppStore":
        // App Store receipts are named "receipt". TestFlight uses "sandboxReceipt".
        // Xcode and sideload builds ship an embedded.mobileprovision.
        let receipt = Bundle.main.appStoreReceiptURL?.lastPathComponent
        let sideloaded = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil
        result(!sideloaded && receipt == "receipt")
      case "fiamBlocked":
        let blocked = (call.arguments as? [String: Any])?["blocked"] as? Bool ?? true
        FiamGate.shared.setBlocked(blocked)
        result(nil)
      case "refreshNotificationDisplay":
        PushPresent.installAfterPlugins()
        FiamGate.shared.claim()
        result(nil)
      case "useSandboxApns":
        let hex = (call.arguments as? [String: Any])?["token"] as? String ?? ""
        if let data = PlatformBridge.dataFromHex(hex) {
          ApnsWait.shared.remember(data)
        }
        result(nil)
      case "crashlyticsTestCrash":
        // TODO: REMOVE BEFORE APP STORE SUBMISSION.
        // Temporary first-crash dashboard unlock. The QA button calls
        // FirebaseCrashlytics.instance.crash() first. Flutter catches that
        // method-channel exception, so this flushes and then abort()s.
        // Ship with --dart-define=ENABLE_QA_TOOLS=false, then delete this case
        // and CrashlyticsReport.recordTestCrash().
        // fatalError is not inside a catch. The saved report uploads on the next launch.
        result(nil)
        DispatchQueue.global(qos: .userInitiated).async {
          CrashlyticsReport.recordTestCrash()
          Thread.sleep(forTimeInterval: 1)
          fatalError("Crashlytics QA test crash")
        }
      case "crashlyticsSendReports":
        result(nil)
        CrashlyticsReport.activate()
      case "deviceInfo":
        // for the Feedback e-mail: "iOS 17.5 · iPhone15,2" (like Android's version + model line)
        var info = utsname()
        uname(&info)
        let model = withUnsafePointer(to: &info.machine) {
          $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        result("iOS \(UIDevice.current.systemVersion) · \(model)")
      case "pinWidget":
        // not possible on iOS (the Dart side explains how to add the widget)
        result(false)
      case "pinShortcut", "addQuickAction":
        // iOS "To home screen": the file becomes a Home Screen quick action (long-press the app icon)
        let args = call.arguments as? [String: Any]
        let path = args?["path"] as? String ?? ""
        let name = args?["name"] as? String ?? ""
        let kind = args?["kind"] as? String ?? "other"
        result(PlatformBridge.addQuickAction(path: path, name: name, kind: kind))
      case "activeSubscriptions":
        // StoreKit 2: the product ids of the subscriptions that are active right now
        Task { @MainActor in
          var ids: [String] = []
          for await entry in Transaction.currentEntitlements {
            if case .verified(let transaction) = entry, transaction.revocationDate == nil,
               (transaction.expirationDate ?? .distantFuture) > Date() {
              ids.append(transaction.productID)
            }
          }
          result(ids)
        }
      case "introEligible":
        // StoreKit 2: whether this Apple ID can still get the product's introductory offer (free trial)
        let id = (call.arguments as? [String: Any])?["id"] as? String ?? ""
        Task { @MainActor in
          var eligible = false
          if let products = try? await Product.products(for: [id]),
             let subscription = products.first?.subscription,
             subscription.introductoryOffer != nil {
            eligible = await subscription.isEligibleForIntroOffer
          }
          result(eligible)
        }
      case "manageSubscriptions":
        // the App Store's own "Manage subscriptions" sheet
        Task { @MainActor in
          guard let scene = PlatformBridge.activeScene() else {
            result(false)
            return
          }
          do {
            try await AppStore.showManageSubscriptions(in: scene)
            result(true)
          } catch {
            result(false)
          }
        }
      case "requestReview":
        // Apple's rating prompt (the system decides whether it is shown)
        if let scene = PlatformBridge.activeScene() {
          if #available(iOS 16.0, *) {
            AppStore.requestReview(in: scene)
          } else {
            SKStoreReviewController.requestReview(in: scene)
          }
        }
        result(nil)
      case "ensureLocal":
        // iCloud Drive: downloads a file that is only in iCloud (waits up to 2 minutes)
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        PlatformBridge.ensureLocal(path: path) { ok in result(ok) }
      case "quickLook":
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        result(PlatformBridge.quickLook(path: path))
      case "composeMail":
        let args = call.arguments as? [String: Any]
        PlatformBridge.composeMail(
          to: args?["to"] as? [String] ?? [],
          subject: args?["subject"] as? String ?? "",
          body: args?["body"] as? String ?? "",
          attachments: args?["attachments"] as? [String] ?? []
        ) { outcome in result(outcome) }
      case "iosAppInfo":
        // for the file info sheet: "On My iPhone › <name> › …"
        let info = Bundle.main.infoDictionary
        let name = info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String ?? ""
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        result([
          "name": name,
          "device": UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone",
          "documents": docs.path,
        ])
      case "copyUri":
        guard let args = call.arguments as? [String: Any],
              let uri = args["uri"] as? String,
              let dest = args["dest"] as? String else {
          result(FlutterError(code: "bad_args", message: "uri and dest required", details: nil))
          return
        }
        do {
          try PlatformBridge.copy(uri: uri, dest: dest)
          result(dest)
        } catch {
          result(FlutterError(code: "copy_failed", message: error.localizedDescription, details: nil))
        }
      case "displayName":
        let uri = (call.arguments as? [String: Any])?["uri"] as? String
        let name = uri.flatMap { URL(string: $0)?.lastPathComponent }
        result(name?.isEmpty == false ? name : "document")
      case "storageStats":
        result(PlatformBridge.storage())
      case "storageAccess", "requestStorageAccess":
        // iOS has no "all files" access: documents come in through Files / "Open in"
        result(true)
      case "publicDocumentsDir", "scanPaths", "startWatching":
        result(nil)
      case "scanDevice":
        result([])
      case "resolveIncoming":
        let uri = (call.arguments as? [String: Any])?["uri"] as? String ?? ""
        result(PlatformBridge.resolve(uri: uri))
      case "openExternal":
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        result(PlatformBridge.openExternal(path: path))
      case "saveToDrive":
        // "Save to Drive": the Files export picker (Google Drive is a location there once its
        // app is installed): "ok", "cancelled" or "failed"
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        PlatformBridge.exportFile(path: path) { outcome in result(outcome) }
      case "openFileManager":
        // the Files app at this app's folder, or at `path` (a folder) when given
        let path = (call.arguments as? [String: Any])?["path"] as? String
        PlatformBridge.openFilesApp(path: path) { opened in result(opened) }
      case "isXiaomi":
        result(false)
      case "openAppDetails":
        if let url = URL(string: UIApplication.openSettingsURLString) {
          UIApplication.shared.open(url)
        }
        result(nil)
      case "pickIosFolder":
        // iOS "Allow access": the user picks a folder in Files (On My iPhone, Downloads, iCloud…)
        PlatformBridge.pickFolder { path in result(path) }
      case "pickIosFiles":
        // The + button on a type page: the user picks files of that type, not a folder.
        let names = (call.arguments as? [String: Any])?["extensions"] as? [String] ?? []
        PlatformBridge.pickFiles(extensions: names) { paths in result(paths) }
      case "iosFolders":
        result(PlatformBridge.folders())
      case "scanIosFolders":
        // Dart cannot list a security-scoped folder. FileManager can, while the grant is open.
        // Photos are not files in that folder; they are added from the photo library.
        let names = (call.arguments as? [String: Any])?["extensions"] as? [String] ?? []
        PlatformBridge.scanForLibrary(extensions: Set(names.map { $0.lowercased() })) { files in
          result(files)
        }
      case "iosAccessState":
        result(PlatformBridge.accessState())
      case "photoThumb":
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        PhotoHub.shared.thumbnail(path: path) { data in result(data) }
      case "materializePhoto":
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        PhotoHub.shared.materialize(path: path) { file in result(file) }
      case "imagePreview":
        // Any photo the library or a folder can read, as JPEG Flutter can draw (HEIC included).
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        PhotoHub.shared.previewJpeg(path: path) { data in result(data) }
      case "presentLimitedPhotoLibrary":
        guard let top = PlatformBridge.topController() else {
          result(false)
          return
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top)
        result(true)
      case "requestPhotoAccess":
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .notDetermined:
          PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
            DispatchQueue.main.async { result(true) }
          }
        case .limited:
          if let top = PlatformBridge.topController() {
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top)
          }
          result(true)
        case .denied, .restricted:
          if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
          }
          result(false)
        case .authorized:
          result(true)
        @unknown default:
          result(false)
        }
      case "removeIosFolder":
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        PlatformBridge.removeFolder(path)
        result(nil)
      case "updateWidget":
        let line = (call.arguments as? [String: Any])?["line"] as? String ?? "0"
        UserDefaults(suiteName: PlatformBridge.appGroup)?.set(line, forKey: "widget_line")
        WidgetCenter.shared.reloadAllTimelines()
        result(nil)
      case "widgetLabels":
        // the widgets' texts in the app's language (the widget extension has no translations)
        let labels = (call.arguments as? [String: Any])?["labels"] as? [String: String] ?? [:]
        let defaults = UserDefaults(suiteName: PlatformBridge.appGroup)
        if defaults?.dictionary(forKey: "widget_labels") as? [String: String] != labels {
          defaults?.set(labels, forKey: "widget_labels")
          WidgetCenter.shared.reloadAllTimelines()
        }
        result(nil)
      case "pdfPageCount":
        let path = (call.arguments as? [String: Any])?["path"] as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
          let count = PlatformBridge.pdfPageCount(path)
          DispatchQueue.main.async {
            if count < 0 {
              result(FlutterError(code: "pdf_locked", message: "PDF is locked", details: nil))
            } else {
              result(count)
            }
          }
        }
      case "renderPdfPage":
        let args = call.arguments as? [String: Any]
        let path = args?["path"] as? String ?? ""
        let index = (args?["index"] as? NSNumber)?.intValue ?? 0
        let invert = args?["invert"] as? Bool ?? false
        DispatchQueue.global(qos: .userInitiated).async {
          let rendered = PlatformBridge.renderPdfPage(path: path, index: index, invert: invert)
          DispatchQueue.main.async {
            if let rendered {
              result(rendered)
            } else if PlatformBridge.pdfPageCount(path) < 0 {
              result(FlutterError(code: "pdf_locked", message: "PDF is locked", details: nil))
            } else {
              result(FlutterError(code: "pdf_failed", message: "could not draw the page", details: nil))
            }
          }
        }
      case "assemblePdf":
        // Merge / Split / Extract / Manage pages: copies the real PDF pages (text stays text)
        guard let args = call.arguments as? [String: Any],
              let output = args["output"] as? String,
              let pages = args["pages"] as? [[String: Any]] else {
          result(FlutterError(code: "bad_args", message: "output and pages required", details: nil))
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          let ok = PlatformBridge.assemblePdf(output: output, pages: pages)
          DispatchQueue.main.async {
            if ok {
              result(output)
            } else {
              result(FlutterError(code: "pdf_failed", message: "could not build the PDF", details: nil))
            }
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

enum PlatformBridge {
  static var channel: FlutterMethodChannel?

  /// App Group shared with the ReaderWidget extension (Runner and ReaderWidget entitlements).
  static let appGroup = "group.com.ol.documents.reader.docera.offline"

  /// Page count, or -1 when the PDF is locked. 0 when it cannot be opened.
  static func pdfPageCount(_ path: String) -> Int {
    guard let document = PDFDocument(url: URL(fileURLWithPath: path)) else { return 0 }
    if document.isLocked { return -1 }
    return document.pageCount
  }

  /// Kept so the next page of the same file does not open the PDF again.
  private static var drawnPdfPath = ""
  private static var drawnPdf: PDFDocument?

  /// One PDF page as a JPEG, the same way Android's PdfRenderer draws it for PDF → Word:
  /// the page the user sees, scaled up to 1.25 and at most 1200 px on the long side.
  /// [invert] keeps the reader's colour inversion in the saved file.
  /// APNs token hex from Flutter, so Firebase can be given the sandbox token.
  static func dataFromHex(_ hex: String) -> Data? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
    var data = Data(capacity: clean.count / 2)
    var index = clean.startIndex
    while index < clean.endIndex {
      let next = clean.index(index, offsetBy: 2)
      guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
      data.append(byte)
      index = next
    }
    return data
  }

  static func renderPdfPage(path: String, index: Int, invert: Bool = false) -> [String: Any]? {
    let document: PDFDocument
    if drawnPdfPath == path, let cached = drawnPdf {
      document = cached
    } else if let opened = PDFDocument(url: URL(fileURLWithPath: path)) {
      drawnPdf = opened
      drawnPdfPath = path
      document = opened
    } else {
      return nil
    }
    guard !document.isLocked, index >= 0, index < document.pageCount, let page = document.page(at: index) else { return nil }
    let box: PDFDisplayBox = page.bounds(for: .cropBox).isEmpty ? .mediaBox : .cropBox
    let bounds = page.bounds(for: box)
    let turned = page.rotation == 90 || page.rotation == 270
    let pageW = Double(turned ? bounds.height : bounds.width)
    let pageH = Double(turned ? bounds.width : bounds.height)
    guard pageW > 1, pageH > 1 else { return nil }
    let scale = min(1.25, 1200 / max(pageW, pageH))
    let pixels = CGSize(width: max(1, pageW * scale), height: max(1, pageH * scale))
    let drawn = page.thumbnail(of: pixels, for: box)
    let image = invert ? invertedPage(drawn) : drawn
    guard let jpeg = image.jpegData(compressionQuality: 0.72) else { return nil }
    return [
      "jpeg": FlutterStandardTypedData(bytes: jpeg),
      "width": pageW,
      "height": pageH,
    ]
  }

  /// Difference-blend with white flips the page colours and leaves the picture opaque.
  private static func invertedPage(_ image: UIImage) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.opaque = true
    format.scale = image.scale
    let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
    return renderer.image { ctx in
      image.draw(in: CGRect(origin: .zero, size: image.size))
      ctx.cgContext.setBlendMode(.difference)
      ctx.cgContext.setFillColor(UIColor.white.cgColor)
      ctx.cgContext.fill(CGRect(origin: .zero, size: image.size))
    }
  }

  /// Builds a new PDF at `output` from `pages` ({"src": path, "index": 0-based, "rotate": degrees}).
  /// Pages are copied with PDFKit, so text, fonts and pictures stay as they are.
  static func assemblePdf(output: String, pages: [[String: Any]]) -> Bool {
    var sources: [String: PDFDocument] = [:]
    let target = PDFDocument()
    for entry in pages {
      guard let src = entry["src"] as? String else { continue }
      var document = sources[src]
      if document == nil {
        document = PDFDocument(url: URL(fileURLWithPath: src))
        sources[src] = document
      }
      guard let source = document, !source.isLocked else { return false }
      let index = (entry["index"] as? NSNumber)?.intValue ?? 0
      guard index >= 0, index < source.pageCount,
            let page = source.page(at: index)?.copy() as? PDFPage else { continue }
      let rotate = (entry["rotate"] as? NSNumber)?.intValue ?? 0
      if rotate % 360 != 0 {
        page.rotation = ((page.rotation + rotate) % 360 + 360) % 360
      }
      target.insert(page, at: target.pageCount)
    }
    if target.pageCount == 0 { return false }
    let temp = URL(fileURLWithPath: output + ".part")
    try? FileManager.default.removeItem(at: temp)
    guard target.write(to: temp) else { return false }
    sources.removeAll()
    let destination = URL(fileURLWithPath: output)
    try? FileManager.default.removeItem(at: destination)
    do {
      try FileManager.default.moveItem(at: temp, to: destination)
    } catch {
      return false
    }
    return true
  }
  /// The file that started the app, until Dart asks for it: a path ("Open in") or
  /// {"uri": path, "shortcut": true} (Home Screen quick action).
  static var pending: Any?

  /// Widget link (alldocreader://widget/<action>) that started the app, until Dart asks for it.
  static var pendingAction: String?

  /// alldocreader://widget/search, …/recent, …/bookmarks, …/edit, …/home (home-screen widget).
  static func acceptLink(url: URL, deliverNow: Bool) {
    let action = url.pathComponents.last(where: { $0 != "/" }) ?? url.host ?? "home"
    if deliverNow, let channel {
      channel.invokeMethod("onWidgetAction", arguments: action)
    } else {
      pendingAction = action
    }
  }

  /// A file from "Open in" / Files. A file the app can keep open is bookmarked and edited in
  /// place. Mail and other temporary URLs are still copied into Documents/library/import.
  static func accept(url: URL, deliverNow: Bool) {
    let accessing = url.startAccessingSecurityScopedResource()
    let fm = FileManager.default
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let docsPath = docs.resolvingSymlinksInPath().path
    let sourcePath = url.resolvingSymlinksInPath().path
    var delivered: String?
    if url.isFileURL, sourcePath.hasPrefix(docsPath + "/"), !sourcePath.contains("/Inbox/") {
      delivered = url.path
      if accessing { url.stopAccessingSecurityScopedResource() }
    } else if accessing, let data = bookmarkData(for: url) {
      var saved = (UserDefaults.standard.array(forKey: filesKey) as? [Data]) ?? []
      let path = url.standardizedFileURL.path
      saved.removeAll { resolve($0)?.url.standardizedFileURL.path == path }
      saved.append(data)
      UserDefaults.standard.set(saved, forKey: filesKey)
      openFiles[path] = url
      delivered = path
    } else {
      if accessing { url.stopAccessingSecurityScopedResource() }
      let dir = docs.appendingPathComponent("library/import", isDirectory: true)
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
      var name = url.lastPathComponent.isEmpty ? "document" : url.lastPathComponent
      if (name as NSString).pathExtension.isEmpty,
         let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
         let ext = type.preferredFilenameExtension {
        name += ".\(ext)"
      }
      let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
      let existing = dir.appendingPathComponent(name)
      let existingSize = (try? existing.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -2
      if fm.fileExists(atPath: existing.path), size > 0, existingSize == size {
        delivered = existing.path
      } else {
        let dest = uniqueURL(in: dir, name: name)
        do {
          try fm.copyItem(at: url, to: dest)
          delivered = dest.path
        } catch {
          NSLog("Open-in copy failed: \(error.localizedDescription)")
        }
      }
      // a copy the system left in Documents/Inbox is not needed any more
      if sourcePath.contains("/Inbox/"), delivered != nil {
        try? fm.removeItem(at: url)
      }
    }
    guard let path = delivered else { return }
    if deliverNow, let channel {
      channel.invokeMethod("onIncomingUri", arguments: path)
    } else {
      pending = path
    }
  }

  /// "name.ext", or "name (1).ext", "name (2).ext"… when taken.
  static func uniqueURL(in dir: URL, name: String) -> URL {
    let fm = FileManager.default
    var candidate = dir.appendingPathComponent(name)
    if !fm.fileExists(atPath: candidate.path) { return candidate }
    let stem = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    var index = 1
    repeat {
      let next = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
      candidate = dir.appendingPathComponent(next)
      index += 1
    } while fm.fileExists(atPath: candidate.path)
    return candidate
  }

  /// Name, type and size of a local file (incoming files are always local paths on iOS).
  static func resolve(uri: String) -> [String: Any] {
    let url = uri.hasPrefix("/") ? URL(fileURLWithPath: uri) : (URL(string: uri) ?? URL(fileURLWithPath: uri))
    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
    let readable = url.isFileURL && FileManager.default.isReadableFile(atPath: url.path)
    return [
      "path": readable ? url.path : "",
      "name": url.lastPathComponent,
      "mime": values?.contentType?.preferredMIMEType ?? "",
      "size": values?.fileSize ?? -1,
    ]
  }

  /// The screen on top, to present system sheets from.
  static func topController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let windows = scenes.flatMap { $0.windows }
    var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  /// Kept alive while its "Open in" menu is on screen.
  static var interaction: UIDocumentInteractionController?

  /// "Open in…" another app; false when no app can open the file.
  static func openExternal(path: String) -> Bool {
    guard FileManager.default.fileExists(atPath: path), let top = topController() else { return false }
    let controller = UIDocumentInteractionController(url: URL(fileURLWithPath: path))
    interaction = controller
    let bounds = top.view.bounds
    let anchor = CGRect(x: bounds.midX, y: bounds.maxY - 80, width: 1, height: 1)
    return controller.presentOpenInMenu(from: anchor, in: top.view, animated: true)
  }

  /// The system share sheet for one file.
  static func share(path: String) -> Bool {
    guard FileManager.default.fileExists(atPath: path), let top = topController() else { return false }
    let sheet = UIActivityViewController(activityItems: [URL(fileURLWithPath: path)], applicationActivities: nil)
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = top.view
      popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
    }
    top.present(sheet, animated: true)
    return true
  }

  /// The Files app at this app's folder, or at `path` (a folder; a file's own folder).
  static func openFilesApp(path: String?, done: @escaping (Bool) -> Void) {
    let fm = FileManager.default
    var target = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].path
    if let path, !path.isEmpty {
      var isDir: ObjCBool = false
      if fm.fileExists(atPath: path, isDirectory: &isDir) {
        target = isDir.boolValue ? path : (path as NSString).deletingLastPathComponent
      }
    }
    let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
    guard let url = URL(string: "shareddocuments://" + encoded) else {
      done(false)
      return
    }
    UIApplication.shared.open(url, options: [:]) { opened in done(opened) }
  }

  /// The scene on screen, for StoreKit's sheets and the rating prompt.
  static func activeScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
  }

  // ------------------------------------------------------------------ iCloud Drive

  /// True once the file is on the phone: files that are not in iCloud right away; an iCloud
  /// file that is not downloaded (or out of date) is downloaded first. False when it is gone
  /// or the download did not finish within [timeout] seconds.
  static func ensureLocal(path: String, timeout: TimeInterval = 120, done: @escaping (Bool) -> Void) {
    if path.hasPrefix("/ph/") {
      PhotoHub.shared.materialize(path: path) { file in done(file != nil) }
      return
    }
    let url = URL(fileURLWithPath: path)
    let fm = FileManager.default
    func status() -> (ubiquitous: Bool, current: Bool) {
      var fresh = url
      fresh.removeAllCachedResourceValues()
      let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
      let ubiquitous = values?.isUbiquitousItem ?? false
      return (ubiquitous, values?.ubiquitousItemDownloadingStatus == .current)
    }
    let first = status()
    let placeholder = url.deletingLastPathComponent()
      .appendingPathComponent("." + url.lastPathComponent + ".icloud").path
    if !first.ubiquitous, !fm.fileExists(atPath: placeholder) {
      // a plain local file
      done(fm.fileExists(atPath: path))
      return
    }
    if first.current, fm.fileExists(atPath: path) {
      done(true)
      return
    }
    do {
      try fm.startDownloadingUbiquitousItem(at: url)
    } catch {
      NSLog("iCloud download failed: \(error.localizedDescription)")
      done(false)
      return
    }
    let deadline = Date().addingTimeInterval(timeout)
    func poll() {
      let now = status()
      if now.current, fm.fileExists(atPath: path) {
        done(true)
      } else if Date() > deadline {
        done(false)
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { poll() }
      }
    }
    poll()
  }

  // ------------------------------------------------------------------ QuickLook

  /// Kept alive while its preview is on screen.
  static var preview: PreviewSource?

  /// Shows the file in QuickLook (old Word / Excel / PowerPoint, RTF, OpenDocument, iWork …);
  /// false when QuickLook cannot show it.
  static func quickLook(path: String) -> Bool {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: path),
          QLPreviewController.canPreview(url as NSURL),
          let top = topController() else { return false }
    let source = PreviewSource(url: url)
    preview = source
    let controller = QLPreviewController()
    controller.dataSource = source
    controller.delegate = source
    top.present(controller, animated: true)
    return true
  }

  // ------------------------------------------------------------------ Save to Drive (Files export)

  private static var exportDelegate: ExportPickerDelegate?

  /// The Files "Export" picker for a copy of the file: "ok", "cancelled" or "failed".
  static func exportFile(path: String, done: @escaping (String) -> Void) {
    guard FileManager.default.fileExists(atPath: path), let top = topController() else {
      done("failed")
      return
    }
    let picker = UIDocumentPickerViewController(forExporting: [URL(fileURLWithPath: path)], asCopy: true)
    let delegate = ExportPickerDelegate { outcome in
      PlatformBridge.exportDelegate = nil
      done(outcome)
    }
    exportDelegate = delegate
    picker.delegate = delegate
    top.present(picker, animated: true)
  }

  // ------------------------------------------------------------------ Feedback e-mail

  private static var mailDelegate: MailDelegate?

  /// Mail's compose sheet with the recipients, subject, body and attached files: "sent", "saved",
  /// "cancelled", "failed", or "unavailable" when no mail account is set up.
  static func composeMail(to: [String], subject: String, body: String, attachments: [String], done: @escaping (String) -> Void) {
    guard MFMailComposeViewController.canSendMail(), let top = topController() else {
      done("unavailable")
      return
    }
    let mail = MFMailComposeViewController()
    mail.setToRecipients(to)
    mail.setSubject(subject)
    mail.setMessageBody(body, isHTML: false)
    for path in attachments {
      let url = URL(fileURLWithPath: path)
      guard let data = try? Data(contentsOf: url) else { continue }
      let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
      mail.addAttachmentData(data, mimeType: mime, fileName: url.lastPathComponent)
    }
    let delegate = MailDelegate { outcome in
      PlatformBridge.mailDelegate = nil
      done(outcome)
    }
    mailDelegate = delegate
    mail.mailComposeDelegate = delegate
    top.present(mail, animated: true)
  }

  // ------------------------------------------------------------------ Home Screen quick actions

  private static let quickActionType = "open_file"

  /// Adds the file as the first Home Screen quick action (at most 4, newest first; the same file
  /// again moves to the top). Files in Documents are kept relative to it (the container path
  /// changes on updates); files in picked folders keep their absolute path.
  static func addQuickAction(path: String, name: String, kind: String) -> Bool {
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
    let stored = shortcutPath(for: path)
    let title = name.isEmpty ? (path as NSString).lastPathComponent : name
    let symbol: String
    switch kind {
    case "pdf": symbol = "doc.richtext"
    case "word", "txt": symbol = "doc.text"
    case "excel": symbol = "tablecells"
    case "ppt": symbol = "rectangle.on.rectangle"
    case "image": symbol = "photo"
    default: symbol = "doc"
    }
    let item = UIApplicationShortcutItem(
      type: quickActionType,
      localizedTitle: title,
      localizedSubtitle: nil,
      icon: UIApplicationShortcutIcon(systemImageName: symbol),
      userInfo: ["path": stored as NSString]
    )
    var items = (UIApplication.shared.shortcutItems ?? []).filter {
      !($0.type == quickActionType && ($0.userInfo?["path"] as? String) == stored)
    }
    items.insert(item, at: 0)
    UIApplication.shared.shortcutItems = Array(items.prefix(4))
    return true
  }

  private static func shortcutPath(for path: String) -> String {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let docsPath = docs.standardizedFileURL.resolvingSymlinksInPath().path
    let filePath = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    if filePath.hasPrefix(docsPath + "/") {
      return String(filePath.dropFirst(docsPath.count + 1))
    }
    return path
  }

  /// A quick action was chosen: the file is delivered like a shortcut (reader at once, no
  /// splash / ad). A file that is gone loses its quick action (Dart shows "not found").
  @discardableResult
  static func acceptShortcut(_ item: UIApplicationShortcutItem, deliverNow: Bool) -> Bool {
    guard item.type == quickActionType, let stored = item.userInfo?["path"] as? String, !stored.isEmpty else {
      return false
    }
    let path: String
    if stored.hasPrefix("/") {
      // a file in a picked folder: open access to the picked folders first
      _ = folders()
      path = stored
    } else {
      let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      path = docs.appendingPathComponent(stored).path
    }
    if !FileManager.default.fileExists(atPath: path) {
      UIApplication.shared.shortcutItems = (UIApplication.shared.shortcutItems ?? []).filter {
        !($0.type == quickActionType && ($0.userInfo?["path"] as? String) == stored)
      }
    }
    let payload: [String: Any] = ["uri": path, "shortcut": true]
    if deliverNow, let channel {
      channel.invokeMethod("onIncomingUri", arguments: payload)
    } else {
      pending = payload
    }
    return true
  }

  static func copy(uri: String, dest: String) throws {
    let source: URL
    if uri.hasPrefix("/") {
      source = URL(fileURLWithPath: uri)
    } else if let parsed = URL(string: uri), parsed.isFileURL {
      source = parsed
    } else {
      source = URL(fileURLWithPath: uri)
    }
    let destUrl = URL(fileURLWithPath: dest)
    try FileManager.default.createDirectory(
      at: destUrl.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    if FileManager.default.fileExists(atPath: dest) {
      try FileManager.default.removeItem(at: destUrl)
    }
    try FileManager.default.copyItem(at: source, to: destUrl)
  }

  // ------------------------------------------------------------------ picked folders (iOS "Allow access")

  /// Folders picked by the user, as bookmarks (kept across launches). While the app runs, access to
  /// each one stays open, so Flutter can list, open, rename and delete the real files in place.
  private static let foldersKey = "ios_folder_bookmarks"
  private static let filesKey = "ios_file_bookmarks"
  private static var openFolders: [String: URL] = [:]
  private static var openFiles: [String: URL] = [:]
  private static var bookmarkExpired = false
  private static var folderPicker: FolderPickerDelegate?

  static func pickFolder(_ done: @escaping (String?) -> Void) {
    guard let top = topController() else {
      done(nil)
      return
    }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    picker.allowsMultipleSelection = true
    // No directoryURL: that opened the app's own empty Documents folder. Browse is where
    // On My iPhone, Downloads and iCloud Drive are. The grant is listed under Files and Folders.
    let delegate = FolderPickerDelegate { urls in
      PlatformBridge.folderPicker = nil
      var granted: String?
      for url in urls {
        // Already-open folders return false here. Keep them when a bookmark can still be saved.
        let accessing = url.startAccessingSecurityScopedResource()
        let data = PlatformBridge.bookmarkData(for: url)
        if !accessing && data == nil { continue }
        if let data {
          var saved = (UserDefaults.standard.array(forKey: PlatformBridge.foldersKey) as? [Data]) ?? []
          saved.removeAll { PlatformBridge.resolve($0)?.url.standardizedFileURL.path == url.standardizedFileURL.path }
          saved.append(data)
          UserDefaults.standard.set(saved, forKey: PlatformBridge.foldersKey)
        }
        let path = url.standardizedFileURL.path
        PlatformBridge.openFolders[path] = url
        if granted == nil { granted = path }
      }
      PlatformBridge.allowPhotos {
        done(granted)
      }
    }
    folderPicker = delegate
    picker.delegate = delegate
    top.present(picker, animated: true)
  }

  /// Files of one type (PDF, Word, Excel, PPT, TXT, images). Each picked file is kept and its
  /// path is returned so the list can show it and the first one can open.
  static func pickFiles(extensions: [String], done: @escaping ([String]) -> Void) {
    guard let top = topController() else {
      done([])
      return
    }
    let types = extensions.compactMap { UTType(filenameExtension: $0.lowercased()) }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: types.isEmpty ? [.item] : types, asCopy: false)
    picker.allowsMultipleSelection = true
    let delegate = FolderPickerDelegate { urls in
      PlatformBridge.folderPicker = nil
      var paths: [String] = []
      for url in urls {
        if let path = PlatformBridge.keepPickedFile(url) { paths.append(path) }
      }
      done(paths)
    }
    folderPicker = delegate
    picker.delegate = delegate
    top.present(picker, animated: true)
  }

  /// Keeps a file the user just opened from Files. A readable security-scoped file stays in place.
  /// Anything else is copied into the app so it can still be opened and listed.
  static func keepPickedFile(_ url: URL) -> String? {
    let accessing = url.startAccessingSecurityScopedResource()
    let path = url.standardizedFileURL.path
    if let data = bookmarkData(for: url) {
      var saved = (UserDefaults.standard.array(forKey: filesKey) as? [Data]) ?? []
      saved.removeAll { resolve($0)?.url.standardizedFileURL.path == path }
      saved.append(data)
      UserDefaults.standard.set(saved, forKey: filesKey)
      openFiles[path] = url
      if FileManager.default.isReadableFile(atPath: path) || FileManager.default.fileExists(atPath: path) { return path }
    }
    if accessing { url.stopAccessingSecurityScopedResource() }
    let fm = FileManager.default
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let dir = docs.appendingPathComponent("library/import", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var name = url.lastPathComponent.isEmpty ? "document" : url.lastPathComponent
    if (name as NSString).pathExtension.isEmpty,
       let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
       let ext = type.preferredFilenameExtension {
      name += ".\(ext)"
    }
    let dest = uniqueURL(in: dir, name: name)
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      try fm.copyItem(at: url, to: dest)
      return dest.path
    } catch {
      NSLog("Picked file copy failed: \(error.localizedDescription)")
      return nil
    }
  }

  /// The picked folders that still exist, with access opened (paths for Flutter).
  static func folders() -> [String] {
    var saved = (UserDefaults.standard.array(forKey: foldersKey) as? [Data]) ?? []
    var paths: [String] = []
    var changed = false
    for (i, data) in saved.enumerated().reversed() {
      let resolved = resolve(data)
      guard let url = resolved?.url else {
        saved.remove(at: i)
        changed = true
        bookmarkExpired = true
        continue
      }
      let path = url.standardizedFileURL.path
      if openFolders[path] == nil {
        // false means this URL is already scoped, or the picker URL is held under another path.
        // Dropping it here hid every file in the folder the user had just allowed.
        _ = url.startAccessingSecurityScopedResource()
        openFolders[path] = url
      }
      if resolved?.stale == true, let fresh = bookmarkData(for: url) {
        saved[i] = fresh
        changed = true
      }
      paths.insert(path, at: 0)
    }
    if changed { UserDefaults.standard.set(saved, forKey: foldersKey) }
    return paths
  }

  static func removeFolder(_ path: String) {
    var saved = (UserDefaults.standard.array(forKey: foldersKey) as? [Data]) ?? []
    saved.removeAll { PlatformBridge.resolve($0)?.url.standardizedFileURL.path == path }
    UserDefaults.standard.set(saved, forKey: foldersKey)
    if let url = openFolders.removeValue(forKey: path) {
      url.stopAccessingSecurityScopedResource()
    }
  }

  private static func resolve(_ data: Data) -> (url: URL, stale: Bool)? {
    var stale = false
    // iOS document bookmarks restore the picker grant without the macOS .withSecurityScope flag.
    guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) else {
      return nil
    }
    return (url, stale)
  }

  /// A bookmark the app can resolve after the next launch. A normal document bookmark keeps the
  /// grant. .minimalBookmark does not survive a force-quit, so it is only the fallback.
  /// .withSecurityScope is macOS-only and is not used.
  private static func bookmarkData(for url: URL) -> Data? {
    if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
      return data
    }
    return try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
  }

  /// Files inside the folders the user allowed, read with the security-scoped URL (not a plain path).
  /// Open grants that folder only — iOS has no all-files switch — and every supported file under it
  /// is returned for the lists.
  static func scanPickedFolders(extensions: Set<String>) -> [[String: Any]] {
    _ = folders()
    restoreOpenedFiles()
    let roots = Array(openFolders.values)
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.path
    var files: [[String: Any]] = []
    let skip = Set(["library", "signatures", "tpl_images", "tessdata", "Inbox"])
    for root in roots {
      collect(url: root, extensions: extensions, maxDepth: 20, docs: docs, skip: skip, into: &files)
      if files.count >= 20000 { break }
    }
    for url in openFiles.values {
      appendFile(url, extensions: extensions, into: &files)
      if files.count >= 20000 { break }
    }
    return files
  }

  /// Security-scoped files opened from another app, restored after the next launch.
  private static func restoreOpenedFiles() {
    var saved = (UserDefaults.standard.array(forKey: filesKey) as? [Data]) ?? []
    var changed = false
    for (i, data) in saved.enumerated().reversed() {
      guard let resolved = resolve(data) else {
        saved.remove(at: i)
        changed = true
        bookmarkExpired = true
        continue
      }
      let url = resolved.url
      let path = url.standardizedFileURL.path
      if openFiles[path] == nil {
        _ = url.startAccessingSecurityScopedResource()
        openFiles[path] = url
      }
      if resolved.stale, let fresh = bookmarkData(for: url) {
        saved[i] = fresh
        changed = true
      }
    }
    if changed { UserDefaults.standard.set(saved, forKey: filesKey) }
  }

  /// Walks a granted folder. On My iPhone and iCloud report many real folders with no
  /// isDirectory flag, so those were skipped and every PDF, Word, Excel, PPT and TXT inside
  /// them never reached the list. Each level is listed on the security-scoped URL, then with
  /// a coordinated read when that list is empty.
  private static func collect(
    url: URL,
    extensions: Set<String>,
    maxDepth: Int,
    docs: String?,
    skip: Set<String>,
    into files: inout [[String: Any]]
  ) {
    let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .contentTypeKey]
    var visited = Set<String>()
    func walk(_ dir: URL, depth: Int) {
      if depth > maxDepth || files.count >= 20000 { return }
      let key = dir.standardizedFileURL.resolvingSymlinksInPath().path
      if !visited.insert(key).inserted { return }
      _ = dir.startAccessingSecurityScopedResource()
      let parent = dir.standardizedFileURL.path
      for item in childURLs(at: dir, keys: keys) {
        if files.count >= 20000 { return }
        let name = item.lastPathComponent
        if name.isEmpty { continue }
        let values = try? item.resourceValues(forKeys: Set(keys))
        if isDirectory(item, values: values) {
          if name.hasPrefix(".") { continue }
          if docs != nil && parent == docs && skip.contains(name) { continue }
          walk(item, depth: depth + 1)
          continue
        }
        appendFile(item, extensions: extensions, values: values, into: &files)
      }
    }
    walk(url, depth: 0)
  }

  /// File-provider folders often omit isDirectory. A missing flag is not "this is a file".
  /// PowerPoint files are packages, so iPhone reports them as folders and the list skipped them.
  private static let slideExtensions: Set<String> = ["ppt", "pptx", "pptm", "pps", "ppsx", "pot", "potx", "odp"]

  private static func isDirectory(_ url: URL, values: URLResourceValues?) -> Bool {
    if slideExtensions.contains(url.pathExtension.lowercased()) { return false }
    if let flag = values?.isDirectory { return flag }
    var isDir = ObjCBool(false)
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) { return isDir.boolValue }
    return false
  }

  private static func appendFile(
    _ item: URL,
    extensions: Set<String>,
    values: URLResourceValues? = nil,
    into files: inout [[String: Any]]
  ) {
    if files.count >= 20000 { return }
    var shown = item.lastPathComponent
    var path = item.path
    if shown.hasPrefix(".") {
      guard let real = icloudRealName(shown) else { return }
      shown = real
      path = item.deletingLastPathComponent().appendingPathComponent(real).path
    }
    let ext = (shown as NSString).pathExtension.lowercased()
    if !extensions.contains(ext) { return }
    var size = values?.fileSize ?? 0
    if size <= 0, let attrs = try? FileManager.default.attributesOfItem(atPath: item.path),
       let number = attrs[.size] as? NSNumber {
      size = number.intValue
    }
    let modified = Int((values?.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000)
    files.append(["path": path, "size": max(size, 0), "modified": modified])
  }

  /// Lists a security-scoped folder. A plain listing throws for some iPhone folders; the
  /// coordinated read is the one the system allows after the user taps Open.
  private static func childURLs(at url: URL, keys: [URLResourceKey]) -> [URL] {
    _ = url.startAccessingSecurityScopedResource()
    if let listed = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: []),
       !listed.isEmpty {
      return listed
    }
    var listed: [URL] = []
    var error: NSError?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { readURL in
      _ = readURL.startAccessingSecurityScopedResource()
      listed = (try? FileManager.default.contentsOfDirectory(at: readURL, includingPropertiesForKeys: keys, options: [])) ?? []
    }
    if !listed.isEmpty { return listed }
    guard let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: keys,
      options: [.skipsSubdirectoryDescendants]
    ) else { return [] }
    return enumerator.compactMap { $0 as? URL }
  }

  /// Documents in the granted folders, plus the images in the photo library (those are not files
  /// inside a Files folder). Asks for photos once a folder has been allowed and the user has not
  /// answered yet.
  static func scanForLibrary(extensions: Set<String>, done: @escaping ([[String: Any]]) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let docs = scanPickedFolders(extensions: extensions)
      let room = max(0, 20000 - docs.count)
      let finish: ([[String: Any]]) -> Void = { photos in
        var all = docs
        var seen = Set(docs.compactMap { $0["path"] as? String })
        for photo in photos {
          guard let path = photo["path"] as? String, seen.insert(path).inserted else { continue }
          all.append(photo)
          if all.count >= 20000 { break }
        }
        DispatchQueue.main.async { done(all) }
      }
      let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      if status == .notDetermined && !openFolders.isEmpty {
        DispatchQueue.main.async {
          PHPhotoLibrary.requestAuthorization(for: .readWrite) { newStatus in
            DispatchQueue.global(qos: .userInitiated).async {
              let allowed = newStatus == .authorized || newStatus == .limited
              finish(allowed ? scanPhotos(extensions: extensions, limit: room) : [])
            }
          }
        }
        return
      }
      let allowed = status == .authorized || status == .limited
      finish(allowed ? scanPhotos(extensions: extensions, limit: room) : [])
    }
  }

  /// The system photo prompt. Called after the user picks a folder, so images are included in the
  /// scan that follows. Does nothing when the user has already answered.
  static func accessState() -> [String: Any] {
    let photo: String
    switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
    case .authorized: photo = "authorized"
    case .limited: photo = "limited"
    case .denied, .restricted: photo = "denied"
    case .notDetermined: photo = "notDetermined"
    @unknown default: photo = "notDetermined"
    }
    return ["photo": photo, "folders": folders().count, "bookmarkExpired": bookmarkExpired]
  }

  static func noteForeground() {
    channel?.invokeMethod("onLibraryForeground", arguments: nil)
  }

  static func allowPhotos(_ done: @escaping () -> Void) {
    let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    guard status == .notDetermined else {
      done()
      return
    }
    PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
      DispatchQueue.main.async { done() }
    }
  }

  /// Images and screenshots as library ids. List cells load a small thumbnail; the full
  /// photo is written only when the user opens it.
  private static func scanPhotos(extensions: Set<String>, limit: Int) -> [[String: Any]] {
    if limit <= 0 { return [] }
    PhotoHub.shared.start()
    return PhotoHub.shared.index(extensions: extensions, limit: min(limit, 2000))
  }

  /// ".Name.ext.icloud" → "Name.ext" (a file iCloud has not downloaded yet).
  private static func icloudRealName(_ name: String) -> String? {
    let suffix = ".icloud"
    guard name.count > suffix.count + 1, name.hasPrefix("."), name.lowercased().hasSuffix(suffix) else { return nil }
    let real = String(name.dropFirst().dropLast(suffix.count))
    return real.isEmpty || real.hasPrefix(".") ? nil : real
  }

  static func storage() -> [String: Int64] {
    let home = URL(fileURLWithPath: NSHomeDirectory())
    let values = try? home.resourceValues(forKeys: [
      .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
    ])
    return [
      "total": Int64(values?.volumeTotalCapacity ?? 0),
      "free": values?.volumeAvailableCapacityForImportantUsage ?? 0,
    ]
  }
}

/// Lets a photo thumbnail answer the method channel once.
private final class PhotoOnce {
  private let lock = NSLock()
  private var sent = false
  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if sent { return false }
    sent = true
    return true
  }
}

/// Photo library index, small thumbnails, and a full-file export only when a photo is opened.
final class PhotoHub: NSObject, PHPhotoLibraryChangeObserver {
  static let shared = PhotoHub()
  private let thumbs = PHCachingImageManager()
  private var started = false

  func start() {
    if started { return }
    started = true
    PHPhotoLibrary.shared().register(self)
  }

  func photoLibraryDidChange(_ changeInstance: PHChange) {
    DispatchQueue.main.async {
      PlatformBridge.channel?.invokeMethod("onPhotosChanged", arguments: nil)
    }
  }

  func index(extensions: Set<String>, limit: Int) -> [[String: Any]] {
    let options = PHFetchOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    options.fetchLimit = limit
    let assets = PHAsset.fetchAssets(with: .image, options: options)
    var files: [[String: Any]] = []
    let scale = CGSize(width: 84 * UIScreen.main.scale, height: 84 * UIScreen.main.scale)
    let request = PHImageRequestOptions()
    request.deliveryMode = .fastFormat
    request.resizeMode = .fast
    request.isNetworkAccessAllowed = true
    var batch: [PHAsset] = []
    assets.enumerateObjects { asset, _, stop in
      if files.count >= limit {
        stop.pointee = true
        return
      }
      let resources = PHAssetResource.assetResources(for: asset)
      let resource = resources.first { $0.type == .photo || $0.type == .fullSizePhoto } ?? resources.first
      var name = resource?.originalFilename ?? "IMG.jpg"
      if (name as NSString).pathExtension.isEmpty { name += ".jpg" }
      let ext = (name as NSString).pathExtension.lowercased()
      if !extensions.contains(ext) { return }
      let encoded = asset.localIdentifier.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? asset.localIdentifier
      let safeName = name.replacingOccurrences(of: "/", with: "_")
      let path = "/ph/\(encoded)/\(safeName)"
      let modified = Int((asset.creationDate ?? Date()).timeIntervalSince1970 * 1000)
      files.append(["path": path, "size": 0, "modified": modified])
      batch.append(asset)
      if batch.count == 40 {
        self.thumbs.startCachingImages(for: batch, targetSize: scale, contentMode: .aspectFill, options: request)
        batch.removeAll()
      }
    }
    if !batch.isEmpty {
      thumbs.startCachingImages(for: batch, targetSize: scale, contentMode: .aspectFill, options: request)
    }
    return files
  }

  func thumbnail(path: String, done: @escaping (FlutterStandardTypedData?) -> Void) {
    guard let asset = asset(for: path) else {
      done(nil)
      return
    }
    let scale = UIScreen.main.scale
    let size = CGSize(width: 84 * scale, height: 84 * scale)
    let options = PHImageRequestOptions()
    options.deliveryMode = .opportunistic
    options.resizeMode = .fast
    options.isNetworkAccessAllowed = true
    options.isSynchronous = false
    let gate = PhotoOnce()
    thumbs.requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: options) { image, info in
      let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
      let failed = info?[PHImageErrorKey] != nil || (info?[PHImageCancelledKey] as? Bool) == true
      if degraded && !failed { return }
      guard gate.claim() else { return }
      guard let image, let data = image.jpegData(compressionQuality: 0.72) else {
        done(nil)
        return
      }
      done(FlutterStandardTypedData(bytes: data))
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
      guard gate.claim() else { return }
      done(nil)
    }
  }

  /// A JPEG Flutter can draw for a photo-library id or a file on disk. HEIC, HEIF, WebP, GIF,
  /// BMP and TIFF are included, because the Flutter image decoder rejects several of them.
  func previewJpeg(path: String, done: @escaping (FlutterStandardTypedData?) -> Void) {
    let finish: (Data?) -> Void = { data in
      DispatchQueue.main.async {
        done(data.map { FlutterStandardTypedData(bytes: $0) })
      }
    }
    if path.hasPrefix("/ph/") {
      guard let asset = asset(for: path) else {
        finish(nil)
        return
      }
      let options = PHImageRequestOptions()
      options.isNetworkAccessAllowed = true
      options.deliveryMode = .highQualityFormat
      options.resizeMode = .fast
      options.version = .current
      let gate = PhotoOnce()
      let side = max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) * UIScreen.main.scale * 2
      let target = CGSize(width: min(side, 4096), height: min(side, 4096))
      PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: options) { image, info in
        let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
        let failed = info?[PHImageErrorKey] != nil || (info?[PHImageCancelledKey] as? Bool) == true
        if degraded && !failed { return }
        guard gate.claim() else { return }
        finish(image?.jpegData(compressionQuality: 0.92))
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
        guard gate.claim() else { return }
        finish(nil)
      }
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let image = UIImage(contentsOfFile: path)
      if let jpeg = image?.jpegData(compressionQuality: 0.92) {
        finish(jpeg)
        return
      }
      finish(try? Data(contentsOf: URL(fileURLWithPath: path)))
    }
  }

  /// Writes the full photo (iCloud included) and coordinates the write so the file stays consistent.
  func materialize(path: String, done: @escaping (String?) -> Void) {
    guard let asset = asset(for: path) else {
      done(nil)
      return
    }
    let ext = (path as NSString).pathExtension
    let id = asset.localIdentifier.replacingOccurrences(of: "/", with: "_")
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    let dir = support?.appendingPathComponent("photos", isDirectory: true)
    if let dir { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    guard let dest = dir?.appendingPathComponent(id).appendingPathExtension(ext) else {
      done(nil)
      return
    }
    if FileManager.default.fileExists(atPath: dest.path),
       let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber),
       size.intValue > 0 {
      done(dest.path)
      return
    }
    let options = PHImageRequestOptions()
    options.isNetworkAccessAllowed = true
    options.deliveryMode = .highQualityFormat
    options.version = .current
    PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
      guard let data else {
        done(nil)
        return
      }
      var error: NSError?
      NSFileCoordinator().coordinate(writingItemAt: dest, options: .forReplacing, error: &error) { url in
        try? data.write(to: url, options: .atomic)
      }
      done(FileManager.default.fileExists(atPath: dest.path) ? dest.path : nil)
    }
  }

  private func asset(for path: String) -> PHAsset? {
    let parts = path.split(separator: "/").map(String.init)
    guard parts.count >= 3, parts[0] == "ph" else { return nil }
    let id = parts[1].removingPercentEncoding ?? parts[1]
    return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
  }
}

/// Delegate of the "pick a folder" document picker (kept alive by PlatformBridge while it is open).
final class FolderPickerDelegate: NSObject, UIDocumentPickerDelegate {
  private let done: ([URL]) -> Void

  init(done: @escaping ([URL]) -> Void) {
    self.done = done
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    done(urls)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    done([])
  }
}

/// Data source of the QuickLook preview: one file.
final class PreviewSource: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
  private let url: URL

  init(url: URL) {
    self.url = url
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
    1
  }

  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    url as NSURL
  }

  func previewControllerDidDismiss(_ controller: QLPreviewController) {
    if PlatformBridge.preview === self { PlatformBridge.preview = nil }
  }
}

/// Delegate of the "Save to Drive" export picker (kept alive by PlatformBridge while it is open).
final class ExportPickerDelegate: NSObject, UIDocumentPickerDelegate {
  private let done: (String) -> Void

  init(done: @escaping (String) -> Void) {
    self.done = done
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    done(urls.isEmpty ? "failed" : "ok")
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    done("cancelled")
  }
}

/// Delegate of the feedback e-mail sheet: closes it and reports how it ended.
final class MailDelegate: NSObject, MFMailComposeViewControllerDelegate {
  private let done: (String) -> Void

  init(done: @escaping (String) -> Void) {
    self.done = done
  }

  func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
    let outcome: String
    switch result {
    case .sent: outcome = "sent"
    case .saved: outcome = "saved"
    case .cancelled: outcome = "cancelled"
    default: outcome = "failed"
    }
    controller.dismiss(animated: true) { self.done(outcome) }
  }
}


// MARK: - StoreKit 2 subscriptions (YourDocs iOS Premium)

/// StoreKit 2 for the iOS subscriptions `yourdocs_ios_premium_yearly` / `yourdocs_ios_premium_monthly`
/// (the Android Google Play ids are never used here).
///
/// Verification is StoreKit's own `.verified` result on this device. Premium does not wait for
/// a server. A transaction is finished only after Dart has applied that entitlement (`iapFinish`).
/// Unverified results are never reported as purchases and never unlock anything.
@MainActor
final class IAPStore {
  static let shared = IAPStore()
  static let productIds = ["yourdocs_ios_premium_yearly", "yourdocs_ios_premium_monthly"]

  /// Verified transactions waiting until Dart has saved the entitlement, then finish().
  private var waiting: [UInt64: Transaction] = [:]
  /// Events seen before Dart asked for them (the listener starts before the Flutter engine).
  private var queued: [[String: Any]] = []
  private var dartReady = false
  private var updates: Task<Void, Never>?
  private var products: [String: Product] = [:]
  /// Kept for the length of a purchase so StoreKit can present on a view that is in a window.
  private var purchaseHostWindow: UIWindow?

  func start() {
    guard updates == nil else { return }
    updates = Task { @MainActor [weak self] in
      for await result in Transaction.updates {
        self?.handle(result, via: "updates")
      }
    }
  }

  private func handle(_ result: VerificationResult<Transaction>, via: String) {
    switch result {
    case .verified(let transaction):
      waiting[transaction.id] = transaction
      emit(payload(result, transaction, via: via))
    case .unverified(let transaction, _):
      // never unlock; leave it unfinished (StoreKit retries) and tell Dart for logging only
      emit(["event": "unverified", "productId": transaction.productID, "transactionId": String(transaction.id), "via": via])
    }
  }

  private func emit(_ event: [String: Any]) {
    guard dartReady, let channel = PlatformBridge.channel else {
      queued.append(event)
      return
    }
    channel.invokeMethod("onIapTransaction", arguments: event)
  }

  func payload(_ result: VerificationResult<Transaction>, _ t: Transaction, via: String) -> [String: Any] {
    var environment = ""
    if #available(iOS 16.0, *) {
      environment = t.environment.rawValue
    }
    return [
      "event": "transaction",
      "via": via,
      "verified": true,
      "jws": result.jwsRepresentation,
      "bundleId": Self.bundleId(from: result.jwsRepresentation),
      "transactionId": String(t.id),
      "originalTransactionId": String(t.originalID),
      "productId": t.productID,
      "expiresMs": t.expirationDate.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0,
      "revoked": t.revocationDate != nil,
      "upgraded": t.isUpgraded,
      "environment": environment,
      "offerDiscountType": Self.offerDiscount(from: result.jwsRepresentation),
    ]
  }

  /// Dart is listening: returns the events seen so far plus every unfinished verified transaction.
  func attach() async -> [[String: Any]] {
    var events = queued
    queued.removeAll()
    // Open the listener before the unfinished walk. That walk suspends, and an update
    // arriving then must reach Flutter instead of sitting in a queue nobody reads.
    dartReady = true
    var seen = Set(events.compactMap { $0["transactionId"] as? String })
    for await result in Transaction.unfinished {
      if case .verified(let t) = result, !seen.contains(String(t.id)) {
        waiting[t.id] = t
        seen.insert(String(t.id))
        events.append(payload(result, t, via: "unfinished"))
      }
    }
    return events
  }

  /// Product.products(for:) with Apple's localized price, period and introductory offer.
  func loadProducts(_ ids: [String]) async throws -> [[String: Any]] {
    let list = try await Product.products(for: ids)
    var out: [[String: Any]] = []
    for p in list {
      products[p.id] = p
      var item: [String: Any] = [
        "id": p.id,
        "displayName": p.displayName,
        "displayPrice": p.displayPrice,
        "price": NSDecimalNumber(decimal: p.price).doubleValue,
        "currencyCode": p.priceFormatStyle.currencyCode,
      ]
      if let sub = p.subscription {
        item["periodUnit"] = Self.unit(sub.subscriptionPeriod.unit)
        item["periodValue"] = sub.subscriptionPeriod.value
        if let intro = sub.introductoryOffer {
          item["introMode"] = intro.paymentMode == .freeTrial ? "freeTrial"
            : intro.paymentMode == .payAsYouGo ? "payAsYouGo" : "payUpFront"
          item["introUnit"] = Self.unit(intro.period.unit)
          item["introValue"] = intro.period.value
          item["introPeriodCount"] = intro.periodCount
          item["introDisplayPrice"] = intro.displayPrice
          item["introEligible"] = await sub.isEligibleForIntroOffer
        }
      }
      out.append(item)
    }
    return out
  }

  private static func unit(_ u: Product.SubscriptionPeriod.Unit) -> String {
    switch u {
    case .day: return "day"
    case .week: return "week"
    case .month: return "month"
    case .year: return "year"
    @unknown default: return "unknown"
    }
  }

  /// Product.purchase(). The transaction is NOT finished here.
  func purchase(id: String, accountToken: String?) async -> [String: Any] {
    do {
      var product = products[id]
      if product == nil { product = try await Product.products(for: [id]).first }
      guard let product else { return ["status": "unavailable"] }
      var options: Set<Product.PurchaseOption> = []
      if let token = accountToken, let uuid = UUID(uuidString: token) {
        options.insert(.appAccountToken(uuid))
      }
      let result = try await confirmPurchase(of: product, options: options)
      switch result {
      case .success(let verification):
        switch verification {
        case .verified(let t):
          waiting[t.id] = t
          var out = payload(verification, t, via: "purchase")
          out["status"] = "success"
          out["price"] = NSDecimalNumber(decimal: product.price).doubleValue
          out["currencyCode"] = product.priceFormatStyle.currencyCode
          if let detail = await subscriptionDetail(for: product, transactionId: t.id) {
            out["state"] = detail.state
            if detail.graceExpiresMs > 0 { out["graceExpiresMs"] = detail.graceExpiresMs }
            if let renew = detail.willAutoRenew { out["willAutoRenew"] = renew }
          }
          return out
        case .unverified:
          return ["status": "unverified", "verified": false]
        }
      case .userCancelled:
        return ["status": "cancelled"]
      case .pending:
        // Ask to Buy / Strong Customer Authentication: arrives later through Transaction.updates
        return ["status": "pending"]
      @unknown default:
        return ["status": "failed"]
      }
    } catch StoreKitError.userCancelled {
      return ["status": "cancelled"]
    } catch StoreKitError.networkError {
      return ["status": "failed", "reason": "network"]
    } catch {
      return ["status": "failed", "reason": String(describing: type(of: error))]
    }
  }

  /// Shows the App Store payment sheet on the screen that is open.
  /// A view StoreKit cannot use must not end the purchase: the sheet is tried on the Flutter
  /// view, then on a window that is in the scene.
  private func confirmPurchase(
    of product: Product,
    options: Set<Product.PurchaseOption>
  ) async throws -> Product.PurchaseResult {
    guard let anchor = Self.purchaseAnchor() else {
      return try await product.purchase(options: options)
    }
    anchor.window.makeKeyAndVisible()
    if #available(iOS 18.2, *) {
      do {
        return try await product.purchase(confirmIn: anchor.controller, options: options)
      } catch StoreKitError.userCancelled {
        throw StoreKitError.userCancelled
      } catch {
        return try await purchaseInHostWindow(product: product, scene: anchor.scene, options: options)
      }
    }
    if #available(iOS 17.0, *) {
      return try await product.purchase(confirmIn: anchor.scene, options: options)
    }
    return try await product.purchase(options: options)
  }

  /// A clear window in the same scene, used only when the Flutter view cannot host the sheet.
  private func purchaseInHostWindow(
    product: Product,
    scene: UIWindowScene,
    options: Set<Product.PurchaseOption>
  ) async throws -> Product.PurchaseResult {
    let host = UIViewController()
    host.view.backgroundColor = .clear
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.backgroundColor = .clear
    window.windowLevel = .normal
    window.makeKeyAndVisible()
    purchaseHostWindow = window
    defer {
      window.isHidden = true
      purchaseHostWindow = nil
    }
    if #available(iOS 18.2, *) {
      return try await product.purchase(confirmIn: host, options: options)
    }
    if #available(iOS 17.0, *) {
      return try await product.purchase(confirmIn: scene, options: options)
    }
    return try await product.purchase(options: options)
  }

  /// The view controller StoreKit can present on: the one whose view is still in the window.
  private static func purchaseAnchor() -> (controller: UIViewController, scene: UIWindowScene, window: UIWindow)? {
    guard let scene = PlatformBridge.activeScene() else { return nil }
    let window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first { !$0.isHidden } ?? scene.windows.first
    guard let window, let root = window.rootViewController else { return nil }
    var controller = root
    while let presented = controller.presentedViewController {
      if presented.view.window == nil { break }
      controller = presented
    }
    if controller.view.window == nil { controller = root }
    return (controller, scene, window)
  }

  /// Called after Dart has applied the StoreKit entitlement for this transaction.
  func finish(transactionId: String) async -> Bool {
    guard let id = UInt64(transactionId) else { return false }
    if let t = waiting.removeValue(forKey: id) {
      await t.finish()
      return true
    }
    for await result in Transaction.unfinished {
      if case .verified(let t) = result, t.id == id {
        await t.finish()
        return true
      }
    }
    return false
  }

  /// Transaction.currentEntitlements (verified only); with `sync`, AppStore.sync() first — that
  /// may ask the user to sign in, so it is used only when they tap Restore.
  func entitlements(sync: Bool) async -> [String: Any] {
    var syncError: String?
    if sync {
      do {
        try await AppStore.sync()
      } catch StoreKitError.userCancelled {
        syncError = "cancelled"
      } catch {
        syncError = "failed"
      }
    }
    var items: [[String: Any]] = []
    for await result in Transaction.currentEntitlements {
      if case .verified(let t) = result, t.productType == .autoRenewable {
        var item = payload(result, t, via: sync ? "restore" : "current")
        item["inCurrentEntitlements"] = true
        items.append(item)
      }
    }
    let status = await subscriptionStatuses()
    var out: [String: Any] = ["items": items, "statuses": status.items]
    if let syncError { out["syncError"] = syncError }
    if status.failed { out["statusError"] = true }
    return out
  }

  /// `Product.SubscriptionInfo.status` for the two subscriptions: grace, billing retry, expiry,
  /// revocation, and whether auto-renew is still on. A failed read is reported, not invented.
  private func subscriptionStatuses() async -> (items: [[String: Any]], failed: Bool) {
    var items: [[String: Any]] = []
    var failed = false
    var loadedAny = false
    for id in Self.productIds {
      var product = products[id]
      if product == nil {
        if let fetched = try? await Product.products(for: [id]).first {
          products[fetched.id] = fetched
          product = fetched
        }
      }
      guard let product, let subscription = product.subscription else { continue }
      do {
        let list = try await subscription.status
        loadedAny = true
        for status in list {
          switch status.transaction {
          case .verified(let transaction):
            var item = payload(status.transaction, transaction, via: "status")
            item["state"] = Self.renewalStateName(status.state)
            item["inCurrentEntitlements"] = false
            if case .verified(let renewal) = status.renewalInfo {
              item["willAutoRenew"] = renewal.willAutoRenew
              if let date = renewal.gracePeriodExpirationDate {
                item["graceExpiresMs"] = Int64(date.timeIntervalSince1970 * 1000)
              }
            }
            items.append(item)
          case .unverified(let transaction, _):
            items.append([
              "verified": false,
              "productId": transaction.productID,
              "transactionId": String(transaction.id),
              "state": Self.renewalStateName(status.state),
              "via": "status",
            ])
          }
        }
      } catch {
        failed = true
      }
    }
    if loadedAny { failed = false }
    return (items, failed)
  }

  private func subscriptionDetail(for product: Product, transactionId: UInt64) async -> (state: String, graceExpiresMs: Int64, willAutoRenew: Bool?)? {
    guard let subscription = product.subscription else { return nil }
    guard let list = try? await subscription.status else { return nil }
    var fallback: (state: String, graceExpiresMs: Int64, willAutoRenew: Bool?)?
    for status in list {
      guard case .verified(let transaction) = status.transaction else { continue }
      var grace: Int64 = 0
      var renew: Bool?
      if case .verified(let renewal) = status.renewalInfo {
        renew = renewal.willAutoRenew
        if let date = renewal.gracePeriodExpirationDate {
          grace = Int64(date.timeIntervalSince1970 * 1000)
        }
      }
      let detail = (state: Self.renewalStateName(status.state), graceExpiresMs: grace, willAutoRenew: renew)
      if transaction.id == transactionId { return detail }
      if transaction.productID == product.id { fallback = detail }
    }
    return fallback
  }

  private static func renewalStateName(_ state: Product.SubscriptionInfo.RenewalState) -> String {
    switch state {
    case .subscribed: return "subscribed"
    case .expired: return "expired"
    case .inBillingRetryPeriod: return "inBillingRetryPeriod"
    case .inGracePeriod: return "inGracePeriod"
    case .revoked: return "revoked"
    default: return "unknown"
    }
  }

  /// `FREE_TRIAL`, `PAY_AS_YOU_GO`, or `PAY_UP_FRONT` when this transaction is an intro offer.
  private static func offerDiscount(from jws: String) -> String {
    guard let object = decodedPayload(from: jws) else { return "" }
    return object["offerDiscountType"] as? String ?? ""
  }

  /// Bundle id inside a JWS StoreKit has already verified. Empty when the payload cannot be read.
  private static func bundleId(from jws: String) -> String {
    return decodedPayload(from: jws)?["bundleId"] as? String ?? ""
  }

  private static func decodedPayload(from jws: String) -> [String: Any]? {
    let parts = jws.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2 else { return nil }
    var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let remainder = payload.count % 4
    if remainder > 0 { payload += String(repeating: "=", count: 4 - remainder) }
    guard let data = Data(base64Encoded: payload),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return object
  }
}

extension PlatformBridge {
  /// The iOS purchase methods of the platform channel (see IAPStore).
  static func handleIap(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) -> Bool {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "iapAttach":
      Task { @MainActor in result(await IAPStore.shared.attach()) }
    case "iapProducts":
      let ids = args?["ids"] as? [String] ?? []
      Task { @MainActor in
        do {
          result(try await IAPStore.shared.loadProducts(ids))
        } catch {
          result(FlutterError(code: "products_failed", message: String(describing: type(of: error)), details: nil))
        }
      }
    case "iapPurchase":
      let id = args?["id"] as? String ?? ""
      let token = args?["appAccountToken"] as? String
      Task { @MainActor in result(await IAPStore.shared.purchase(id: id, accountToken: token)) }
    case "iapFinish":
      let id = args?["transactionId"] as? String ?? ""
      Task { @MainActor in result(await IAPStore.shared.finish(transactionId: id)) }
    case "iapEntitlements":
      let sync = args?["sync"] as? Bool ?? false
      Task { @MainActor in result(await IAPStore.shared.entitlements(sync: sync)) }
    default:
      return false
    }
    return true
  }
}

/// Starts Crashlytics on every launch, including a home-screen relaunch, and sends
/// a crash file left from the previous session. NSLog is used because Device Console
/// does not show Swift print.
enum CrashlyticsReport {
  private static var started = false

  /// Drops the remembered collection flag before Firebase starts. The crash file is left in place.
  static func clearCollectionStickyFlag() {
    UserDefaults.standard.removeObject(forKey: "firebase_crashlytics_collection_enabled")
    guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
      return
    }
    let url = base.appendingPathComponent("com.crashlytics").appendingPathComponent("CLSUserDefaults.plist")
    guard let stored = NSMutableDictionary(contentsOf: url),
          stored["com.crashlytics.data_collection"] != nil else { return }
    stored.removeObject(forKey: "com.crashlytics.data_collection")
    stored.write(to: url, atomically: true)
    NSLog("Crashlytics: cleared sticky collection flag; Info.plist enables collection")
  }

  static func activate() {
    if started { return }
    started = true
    NSLog("Crashlytics: activate")
    // After the first Flutter frame. Reading the saved session on the main thread
    // deadlocks the next home-screen launch on the launch screen.
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
      reportWhenReady(attempt: 0)
    }
  }

  private static func reportWhenReady(attempt: Int) {
    guard FirebaseApp.app() != nil else {
      NSLog("Crashlytics: launch firebase=nil attempt=\(attempt)")
      if attempt < 5 {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
          reportWhenReady(attempt: attempt + 1)
        }
      }
      return
    }
    logBundleConfig()
    report(pass: "launch")
  }

  /// TODO: REMOVE BEFORE APP STORE SUBMISSION.
  /// Temporary first-crash dashboard unlock. Called only from crashlyticsTestCrash.
  /// Writes a fatal on-demand report while the process is still alive. A normal
  /// record(exceptionModel:) is a non-fatal and does not clear "waiting for a crash".
  static func recordTestCrash() {
    if FirebaseApp.app() == nil {
      FirebaseApp.configure()
    }
    logRuntimeIdentity(pass: "test")
    let crashlytics = Crashlytics.crashlytics()
    crashlytics.setCrashlyticsCollectionEnabled(true)
    NSLog("Crashlytics: test isCrashlyticsCollectionEnabled=%@", crashlytics.isCrashlyticsCollectionEnabled() ? "yes" : "NO")
    crashlytics.log("Test Crash (QA)")
    let model = ExceptionModel(name: "FirebaseCrashlyticsTestCrash", reason: "Test Crash (QA)")
    model.stackTrace = [StackFrame(symbol: "crashlyticsTestCrash", file: "AppDelegate.swift", line: 115)]
    if model.responds(to: NSSelectorFromString("setOnDemand:")) {
      model.setValue(true, forKey: "onDemand")
    }
    if model.responds(to: NSSelectorFromString("setIsFatal:")) {
      model.setValue(true, forKey: "isFatal")
    }
    let selector = NSSelectorFromString("recordOnDemandExceptionModel:")
    if crashlytics.responds(to: selector) {
      crashlytics.perform(selector, with: model)
      NSLog("Crashlytics: recordOnDemandExceptionModel called onDemand=yes isFatal=yes")
    } else {
      NSLog("Crashlytics: recordOnDemandExceptionModel MISSING; non-fatal record only")
      crashlytics.record(exceptionModel: model)
    }
    logStoredReports(pass: "recorded")
    crashlytics.sendUnsentReports()
    NSLog("Crashlytics: test sendUnsentReports called")
    NSLog("Crashlytics: test watch Device Console for GoogleDataTransport errors and Completed report submission")
  }

  static func report(pass: String) {
    guard FirebaseApp.app() != nil else {
      NSLog("Crashlytics: %@ firebase=nil", pass)
      return
    }
    logRuntimeIdentity(pass: pass)
    let crashlytics = Crashlytics.crashlytics()
    crashlytics.setCrashlyticsCollectionEnabled(true)
    NSLog("Crashlytics: %@ isCrashlyticsCollectionEnabled=%@", pass, crashlytics.isCrashlyticsCollectionEnabled() ? "yes" : "NO")
    // The report manager starts when collection turns on. Read the saved session after that,
    // still off the main thread so the launch screen can finish.
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
      let crashlytics = Crashlytics.crashlytics()
      let crashed = crashlytics.didCrashDuringPreviousExecution()
      NSLog("Crashlytics: %@ previousExecutionCrashed=%@", pass, crashed ? "yes" : "no")
      logStoredReports(pass: pass)
      // Once per launch. checkForUnsentReports and checkAndUpdateUnsentReports share one
      // SDK token; a second call in this process is ignored and logs an error.
      crashlytics.checkForUnsentReports { unsent in
        NSLog("Crashlytics: %@ unsentReports=%@", pass, unsent ? "yes" : "no")
        crashlytics.sendUnsentReports()
        NSLog("Crashlytics: %@ sendUnsentReports called", pass)
        NSLog("Crashlytics: %@ watch Device Console for GoogleDataTransport errors and Completed report submission", pass)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
          logStoredReports(pass: "\(pass)-afterUpload")
        }
      }
    }
  }

  /// Bundle and Firebase app the running process is actually using.
  private static func logRuntimeIdentity(pass: String) {
    let bundle = Bundle.main.bundleIdentifier ?? "nil"
    let plistOn = Bundle.main.object(forInfoDictionaryKey: "FirebaseCrashlyticsCollectionEnabled") as? Bool ?? false
    let app = FirebaseApp.app()
    let googleAppID = app?.options.googleAppID ?? "nil"
    let projectID = app?.options.projectID ?? "nil"
    NSLog("Crashlytics: %@ bundle=%@", pass, bundle)
    NSLog("Crashlytics: %@ googleAppID=%@", pass, googleAppID)
    NSLog("Crashlytics: %@ projectID=%@", pass, projectID)
    NSLog("Crashlytics: %@ plistCollectionEnabled=%@", pass, plistOn ? "yes" : "no")
    NSLog("Crashlytics: %@ bundleMatch=%@", pass, bundle == "com.ol.documents.reader.docera.offline" ? "yes" : "NO")
    NSLog("Crashlytics: %@ googleAppIDMatch=%@", pass, googleAppID == "1:690152943967:ios:6f2ee632f170eec4a786ea" ? "yes" : "NO")
    NSLog("Crashlytics: %@ projectIDMatch=%@", pass, projectID == "documents-reader-your-docsera" ? "yes" : "NO")
  }

  /// Reads the plist that was copied into this .app. A mismatch sends the crash to a different Firebase app.
  private static func logBundleConfig() {
    guard let path = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
          let plist = NSDictionary(contentsOfFile: path) else {
      NSLog("Crashlytics: GoogleService-Info.plist missing from the app bundle")
      return
    }
    let bundle = plist["BUNDLE_ID"] as? String ?? ""
    let appId = plist["GOOGLE_APP_ID"] as? String ?? ""
    let sender = plist["GCM_SENDER_ID"] as? String ?? ""
    let key = plist["API_KEY"] as? String ?? ""
    NSLog("Crashlytics: bundle=%@ match=%@", bundle, bundle == "com.ol.documents.reader.docera.offline" ? "yes" : "NO")
    NSLog("Crashlytics: googleAppId=%@ match=%@", appId, appId == "1:690152943967:ios:6f2ee632f170eec4a786ea" ? "yes" : "NO")
    NSLog("Crashlytics: senderIdMatch=%@", sender == "690152943967" ? "yes" : "NO")
    NSLog("Crashlytics: apiKeyPresent=%@", key.isEmpty ? "NO" : "yes")
  }

  /// Crashlytics keeps an unsent report under Caches. A count that stays above zero was not uploaded.
  static func logStoredReports(pass: String) {
    let fm = FileManager.default
    guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else {
      NSLog("Crashlytics: %@ caches=missing", pass)
      return
    }
    guard let items = try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil) else {
      NSLog("Crashlytics: %@ caches=unreadable", pass)
      return
    }
    var files = 0
    for item in items {
      let name = item.lastPathComponent.lowercased()
      guard name.contains("crashlytics") || name.contains("google-sdks") || name.contains("com.crashlytics") else { continue }
      NSLog("Crashlytics: %@ dir=%@", pass, item.lastPathComponent)
      guard let enumerator = fm.enumerator(at: item, includingPropertiesForKeys: nil) else { continue }
      for case let file as URL in enumerator {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { continue }
        files += 1
        if files <= 20 {
          NSLog("Crashlytics: %@ file=%@", pass, file.lastPathComponent)
        }
      }
    }
    NSLog("Crashlytics: %@ storedFiles=%d", pass, files)
  }
}

/// Holds Apple's push token until Firebase can take it, and answers the FCM test button.
private final class ApnsWait {
  static let shared = ApnsWait()

  private var token: Data?
  private var failure: String?
  private var pending: FlutterResult?
  private var generation = 0
  private var observing = false
  private var attempts = 0
  /// The first write uses a different value so a production type already stored for these
  /// bytes is replaced. Later writes must not do that: each replacement throws away the FCM
  /// token and the topic subscription, so a push never has a stable registration.
  private var didForceSandbox = false
  private var didScheduleCorrection = false

  func register(_ result: @escaping FlutterResult) {
    if let token {
      attempts = 0
      scheduleWrite()
      result(["ok": true])
      return
    }
    generation += 1
    let gen = generation
    pending = result
    DispatchQueue.main.async {
      UIApplication.shared.registerForRemoteNotifications()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
      guard let self, self.generation == gen, let pending = self.pending else { return }
      self.pending = nil
      let message = "Apple did not return a push token. Turn on Push Notifications for this App ID and use a provisioning profile that includes it."
      NSLog("FCM_APNS_ERROR: %@", message)
      pending(["ok": false, "error": message])
    }
  }

  func remember(_ deviceToken: Data) {
    token = deviceToken
    failure = nil
    attempts = 0
    scheduleWrite()
  }

  func didRegister(_ deviceToken: Data) {
    token = deviceToken
    failure = nil
    attempts = 0
    scheduleWrite()
    // One later write beats a production registration that the swizzled proxy already started.
    // It must not run again from a token refresh, or the topic subscription is dropped.
    if !didScheduleCorrection {
      didScheduleCorrection = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
        guard let self, let token = self.token, FirebaseApp.app() != nil else { return }
        self.forceSandbox(token)
      }
    }
    NSLog("FCM_APNS: registered")
    guard let pending else { return }
    self.pending = nil
    pending(["ok": true])
  }

  func didFail(_ error: Error) {
    let text = error.localizedDescription
    failure = text
    NSLog("FCM_APNS_ERROR: %@", text)
    guard let pending else { return }
    self.pending = nil
    pending(["ok": false, "error": text])
  }

  /// Apple's token often arrives before Firebase is configured. Hold it and hand it to FCM once
  /// Firebase exists. The entitlements use the development APNs environment, including Release;
  /// marking that token as production makes Firebase refuse it.
  private func scheduleWrite() {
    guard let token else { return }
    if FirebaseApp.app() != nil {
      writeSandbox(token)
      return
    }
    if !observing {
      observing = true
      NotificationCenter.default.addObserver(self, selector: #selector(firebaseReady), name: Notification.Name("FIRAppReadyToConfigureSDKNotification"), object: nil)
    }
    attempts += 1
    if attempts > 40 { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      self?.scheduleWrite()
    }
  }

  @objc private func firebaseReady() {
    scheduleWrite()
  }

  /// A second setAPNSToken with the same bytes is ignored, which leaves a Release
  /// build's production type in place. The first write uses a different value.
  /// Every later write of those same bytes is ignored, so the FCM token stays put.
  private func writeSandbox(_ token: Data) {
    if didForceSandbox {
      Messaging.messaging().setAPNSToken(token, type: .sandbox)
      return
    }
    didForceSandbox = true
    forceSandbox(token)
  }

  private func forceSandbox(_ token: Data) {
    didForceSandbox = true
    let messaging = Messaging.messaging()
    messaging.setAPNSToken(Data([0]), type: .sandbox)
    messaging.setAPNSToken(token, type: .sandbox)
  }
}

/// Keeps the in-app message listener across pauses and holds a message that arrives on the
/// splash screen, Welcome back, or a full-screen ad until a stable screen is in front.
/// A button with no action URL dismisses the message.
final class FiamGate: NSObject, InAppMessagingDisplay {
  static let shared = FiamGate()

  private var stock: InAppMessagingDisplay?
  private var blocked = true
  private var waitingMessage: InAppMessagingDisplayMessage?
  private var waitingDelegate: InAppMessagingDisplayDelegate?
  private var liveGate: FiamActionGate?

  func install() {
    claim()
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(claimFromNotification), name: UIApplication.willResignActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(claimFromNotification), name: UIApplication.didBecomeActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(claimFromNotification), name: UIScene.didActivateNotification, object: nil)
    // Firebase installs its own renderer when the app is configured. Take the gate back after that,
    // or a message is fetched and then never drawn.
    center.addObserver(self, selector: #selector(firebaseReady), name: Notification.Name("FIRAppReadyToConfigureSDKNotification"), object: nil)
    // The card's window is created at the normal level, under the Flutter view, and often
    // after the short raise timer has finished. Raise it as soon as it becomes visible.
    center.addObserver(self, selector: #selector(windowBecameVisible(_:)), name: UIWindow.didBecomeVisibleNotification, object: nil)
  }

  @objc private func windowBecameVisible(_ note: Notification) {
    guard let window = note.object as? UIWindow, isMessageWindow(window) else { return }
    raise(window)
  }

  @objc private func claimFromNotification() {
    claim()
  }

  @objc private func firebaseReady() {
    DispatchQueue.main.async { [weak self] in self?.claim() }
  }

  func setBlocked(_ value: Bool) {
    blocked = value
    claim()
    if !value {
      // The card is often created a moment after the splash, and Flutter covers a
      // window that stays at the normal level. Keep raising it for a few seconds.
      scheduleLift()
    }
  }

  func claim() {
    // install() runs in didFinishLaunching, before Dart calls Firebase.initializeApp().
    // inAppMessaging() is non-optional in Swift and returns nil until then, which is
    // EXC_BAD_ACCESS at address 0 and leaves the launch screen up. The configure
    // notification and the active notifications call this again once Firebase exists.
    guard FirebaseApp.app() != nil else { return }
    let fiam = InAppMessaging.inAppMessaging()
    if let current = fiam.messageDisplayComponent as AnyObject?, current !== self {
      stock = fiam.messageDisplayComponent
    }
    // The default renderer draws the card. Installing this gate before that renderer
    // exists queues the message and it never appears.
    guard stock != nil else {
      if !blocked { scheduleLift() }
      return
    }
    if (fiam.messageDisplayComponent as AnyObject?) !== self {
      fiam.messageDisplayComponent = self
    }
    if !blocked {
      flush()
      // The card's window is created at the normal level, under the Flutter view.
      scheduleLift()
    }
  }

  func displayMessage(_ messageForDisplay: InAppMessagingDisplayMessage, displayDelegate: InAppMessagingDisplayDelegate) {
    if blocked || stock == nil {
      if waitingMessage == nil {
        waitingMessage = messageForDisplay
        waitingDelegate = displayDelegate
      } else {
        displayDelegate.messageDismissed?(messageForDisplay, dismissType: .unspecified)
      }
      if stock == nil { claim() }
      return
    }
    present(messageForDisplay, displayDelegate)
  }

  private func flush() {
    guard let message = waitingMessage, let delegate = waitingDelegate else { return }
    waitingMessage = nil
    waitingDelegate = nil
    present(message, delegate)
  }

  private func present(_ message: InAppMessagingDisplayMessage, _ delegate: InAppMessagingDisplayDelegate) {
    guard let stock else {
      waitingMessage = message
      waitingDelegate = delegate
      return
    }
    let gate = FiamActionGate(inner: delegate) { [weak self] in
      self?.liveGate = nil
    }
    liveGate = gate
    stock.displayMessage(message, displayDelegate: gate)
    NSLog("FIAM: presenting")
    scheduleLift()
  }

  private var liftTicks = 0

  /// Raise the message for a few seconds. Image cards add their window after the first paint.
  private func scheduleLift() {
    liftTicks = 16
    liftMessageWindows()
    tickLift()
  }

  private func tickLift() {
    guard liftTicks > 0 else { return }
    liftTicks -= 1
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self else { return }
      self.liftMessageWindows()
      self.tickLift()
    }
  }

  /// Firebase draws the card in its own window. Raise that window above the Flutter view.
  private func liftMessageWindows() {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    for scene in scenes {
      for window in scene.windows where isMessageWindow(window) {
        raise(window)
      }
    }
  }

  private func raise(_ window: UIWindow) {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let foreground = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    if window.windowScene == nil {
      window.windowScene = foreground
    }
    window.windowLevel = .alert + 1
    window.isHidden = false
  }

  private func isMessageWindow(_ window: UIWindow) -> Bool {
    let windowName = String(describing: type(of: window))
    if windowName.contains("FIRIAM") || windowName.contains("InAppMessaging") || windowName.contains("IAMRendering") {
      return true
    }
    return containsMessageController(window.rootViewController)
  }

  private func containsMessageController(_ controller: UIViewController?) -> Bool {
    guard let controller else { return false }
    let name = String(describing: type(of: controller))
    if name.contains("FIRIAM") || name.contains("InAppMessaging") || name.contains("IAMRendering") {
      return true
    }
    if containsMessageController(controller.presentedViewController) { return true }
    return controller.children.contains { containsMessageController($0) }
  }
}

/// The messaging plugin misses launch when the Flutter engine starts afterwards, so a
/// foreground push has no delegate and iOS shows nothing. Install that setup once, then
/// show a banner. iOS 14+ ignores the alert-only option the plugin sets.
final class PushPresent: NSObject, UNUserNotificationCenterDelegate {
  static let shared = PushPresent()
  private var next: UNUserNotificationCenterDelegate?

  static func installAfterPlugins() {
    DispatchQueue.main.async {
      shared.install()
    }
  }

  /// Local notifications replace this delegate after launch. Take it back, or a remote
  /// push in the foreground is handed to a handler that never tells iOS to show it.
  private func install() {
    UIApplication.shared.registerForRemoteNotifications()
    if !observingActive {
      observingActive = true
      NotificationCenter.default.addObserver(self, selector: #selector(reinstall), name: UIApplication.didBecomeActiveNotification, object: nil)
    }
    let center = UNUserNotificationCenter.current()
    if center.delegate == nil {
      NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: UIApplication.shared)
    }
    if center.delegate === self { return }
    // Keep Flutter's delegate. The local-notification plugin drops a remote push
    // without calling the completion, so it must not become the forward target.
    if let current = center.delegate, String(describing: type(of: current)).contains("AppDelegate") {
      next = current
    }
    center.delegate = self
  }

  private var observingActive = false

  @objc private func reinstall() {
    install()
  }

  private func isLocalNotification(_ notification: UNNotification) -> Bool {
    notification.request.content.userInfo["NotificationId"] != nil
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    // A local reminder keeps its own presentation. A remote push must show a banner:
    // iOS 14 and later ignores the alert-only option, and the local-notification
    // handler returns without calling this completion for a remote push.
    if isLocalNotification(notification), let next, next !== self {
      next.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
      return
    }
    // FlutterAppDelegate forwards this to the messaging plugin, which reports onMessage
    // and then asks for an alert. iOS 14 and later ignores that alert, so add the banner
    // and call completion once. The plugin is not the notification delegate: it refuses
    // to replace FlutterAppDelegate, so forwarding only to the plugin never runs.
    let show: (UNNotificationPresentationOptions) -> Void = { options in
      var shown = options
      shown.formUnion([.banner, .list, .sound])
      completionHandler(shown)
    }
    if let next, next !== self {
      next.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: show)
      return
    }
    show([])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if isLocalNotification(response.notification), let next, next !== self {
      next.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
      return
    }
    // A remote tap has to reach FlutterAppDelegate, which forwards it to Firebase.
    // The messaging plugin is not the delegate, and the local-notification handler
    // returns without calling the completion.
    if let next, next !== self {
      next.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
      return
    }
    completionHandler()
  }
}

/// A message button with no action URL closes the message instead of opening a link.
final class FiamActionGate: NSObject, InAppMessagingDisplayDelegate {
  private let inner: InAppMessagingDisplayDelegate
  private let finished: () -> Void

  init(inner: InAppMessagingDisplayDelegate, finished: @escaping () -> Void) {
    self.inner = inner
    self.finished = finished
  }

  func impressionDetected(for inAppMessage: InAppMessagingDisplayMessage) {
    inner.impressionDetected?(for: inAppMessage)
  }

  func messageClicked(_ inAppMessage: InAppMessagingDisplayMessage, with action: InAppMessagingAction) {
    if action.actionURL == nil {
      inner.messageDismissed?(inAppMessage, dismissType: .typeUserTapClose)
      finished()
      return
    }
    inner.messageClicked?(inAppMessage, with: action)
  }

  func messageDismissed(_ inAppMessage: InAppMessagingDisplayMessage, dismissType: InAppMessagingDismissType) {
    inner.messageDismissed?(inAppMessage, dismissType: dismissType)
    finished()
  }

  func displayError(for inAppMessage: InAppMessagingDisplayMessage, error: Error) {
    inner.displayError?(for: inAppMessage, error: error)
    finished()
  }
}

/// Advanced native ad for the file conversion result. Same pieces as the Android result:
/// Ad label, media, icon, headline, body, and the action button. Hidden by Flutter when it does not load.
final class ResultNativeFactory: NSObject, FLTNativeAdFactory {
  func createNativeAd(_ nativeAd: NativeAd, customOptions: [AnyHashable: Any]? = nil) -> NativeAdView? {
    let dark = (customOptions?["dark"] as? NSNumber)?.boolValue ?? (customOptions?["dark"] as? Bool ?? false)
    let view = ResultNativeLayout(dark: dark)
    view.bind(nativeAd)
    return view
  }
}

final class ResultNativeLayout: NativeAdView {
  private let badge = UILabel()
  private let media = MediaView()
  private let iconImage = UIImageView()
  private let headlineLabel = UILabel()
  private let bodyLabel = UILabel()
  private let actionButton = UIButton(type: .system)

  init(dark: Bool) {
    super.init(frame: .zero)
    let card = dark ? UIColor(red: 0.086, green: 0.125, blue: 0.125, alpha: 1) : UIColor.white
    let ink = dark ? UIColor(red: 0.886, green: 0.910, blue: 0.941, alpha: 1) : UIColor(red: 0.122, green: 0.161, blue: 0.200, alpha: 1)
    let muted = dark ? UIColor(red: 0.580, green: 0.639, blue: 0.722, alpha: 1) : UIColor(red: 0.392, green: 0.455, blue: 0.545, alpha: 1)
    backgroundColor = card
    layer.cornerRadius = 12
    clipsToBounds = true

    badge.text = "Ad"
    badge.font = .systemFont(ofSize: 10, weight: .medium)
    badge.textColor = .white
    badge.backgroundColor = UIColor(white: 0.15, alpha: 1)
    badge.textAlignment = .center
    badge.layer.cornerRadius = 3
    badge.clipsToBounds = true

    media.contentMode = .scaleAspectFill
    media.clipsToBounds = true

    iconImage.contentMode = .scaleAspectFit
    iconImage.layer.cornerRadius = 6
    iconImage.clipsToBounds = true

    headlineLabel.font = .systemFont(ofSize: 14, weight: .medium)
    headlineLabel.textColor = ink
    headlineLabel.numberOfLines = 1

    bodyLabel.font = .systemFont(ofSize: 12)
    bodyLabel.textColor = muted
    bodyLabel.numberOfLines = 2

    actionButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
    actionButton.setTitleColor(UIColor(red: 0.059, green: 0.463, blue: 0.431, alpha: 1), for: .normal)
    actionButton.backgroundColor = UIColor(red: 1, green: 0.94, blue: 0.90, alpha: 1)
    actionButton.layer.cornerRadius = 8
    actionButton.isUserInteractionEnabled = false

    for item in [badge, media, iconImage, headlineLabel, bodyLabel, actionButton] {
      item.translatesAutoresizingMaskIntoConstraints = true
      addSubview(item)
    }
    mediaView = media
    iconView = iconImage
    headlineView = headlineLabel
    bodyView = bodyLabel
    callToActionView = actionButton
  }

  required init?(coder: NSCoder) {
    return nil
  }

  func bind(_ nativeAd: NativeAd) {
    headlineLabel.text = nativeAd.headline
    bodyLabel.text = nativeAd.body
    bodyLabel.isHidden = nativeAd.body == nil
    iconImage.image = nativeAd.icon?.image
    iconImage.isHidden = nativeAd.icon == nil
    let action = nativeAd.callToAction
    actionButton.setTitle(action, for: .normal)
    actionButton.isHidden = action == nil
    self.nativeAd = nativeAd
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let width = bounds.width
    badge.frame = CGRect(x: 12, y: 12, width: 28, height: 16)
    media.frame = CGRect(x: 12, y: 36, width: max(0, width - 24), height: 140)
    let rowY: CGFloat = 186
    iconImage.frame = CGRect(x: 12, y: rowY, width: 40, height: 40)
    let textX: CGFloat = iconImage.isHidden ? 12 : 62
    headlineLabel.frame = CGRect(x: textX, y: rowY, width: max(0, width - textX - 12), height: 18)
    bodyLabel.frame = CGRect(x: textX, y: rowY + 20, width: max(0, width - textX - 12), height: 32)
    actionButton.frame = CGRect(x: 12, y: 236, width: max(0, width - 24), height: 40)
  }
}
