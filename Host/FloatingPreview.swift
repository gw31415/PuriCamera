import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class FloatingPreview: NSObject, NSWindowDelegate, ObservableObject {
  static let shared = FloatingPreview()
  private let token = UUID()
  private var editor: UUID?
  private var draft: Profile?
  private var open = false
  @Published private(set) var parameter: String?
  @Published var dropTargeted = false
  @Published private(set) var hovering = false
  private lazy var panel: NSPanel = {
    let p = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 384, height: 216),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    p.title = "PuriCamera プレビュー"
    p.titleVisibility = .hidden
    p.titlebarAppearsTransparent = true
    p.isReleasedWhenClosed = false
    p.hidesOnDeactivate = false
    p.level = .floating
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    p.isMovableByWindowBackground = true
    p.contentMinSize = NSSize(width: 224, height: 126)
    p.contentAspectRatio = NSSize(width: 16, height: 9)
    p.backgroundColor = .black
    let host = PreviewHost(rootView: FloatingImage(controller: self))
    host.sizingOptions = []
    p.contentView = host
    host.registerForDraggedTypes(BackgroundImport.types)
    p.delegate = self
    if let screen = NSScreen.main {
      let area = screen.visibleFrame
      p.setFrameTopLeftPoint(NSPoint(x: area.maxX - 408, y: area.minY + 240))
    }
    p.setFrameAutosaveName("PuriCameraFloatingPreview")
    return p
  }()
  func hover(_ visible: Bool) {
    hovering = visible
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      panel.standardWindowButton(kind)?.isHidden = !visible
    }
  }
  func toggle() {
    if panel.isVisible && !panel.isMiniaturized {
      panel.close()
    } else {
      show()
    }
  }
  func show() {
    open = true
    if panel.isMiniaturized { panel.deminiaturize(nil) }
    if !panel.isVisible {
      hover(false)
      panel.orderFrontRegardless()
    }
    sync()
  }
  func edit(_ id: UUID, _ profile: Profile?, key: String, reveal: Bool) {
    editor = id
    draft = profile
    parameter = key
    if reveal { show() } else { sync() }
  }
  func finish(_ id: UUID) {
    guard id == editor else { return }
    editor = nil
    draft = nil
    parameter = nil
    sync()
  }
  func sync() {
    let floating = open && !panel.isMiniaturized
    let studio = Studio.shared
    let profile =
      draft.flatMap { $0.revision == studio.selection.revision ? $0 : nil } ?? studio.selection
    studio.watch(token, studio.connected && floating ? profile : nil)
  }
  func windowWillClose(_ notification: Notification) {
    open = false
    sync()
  }
  func windowDidMiniaturize(_ notification: Notification) { sync() }
  func windowDidDeminiaturize(_ notification: Notification) { sync() }
}

private final class PreviewHost: NSHostingView<FloatingImage> {
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    let accepted = !Studio.shared.backgroundBusy && sender.draggingSourceOperationMask.contains(.copy)
    FloatingPreview.shared.dropTargeted = accepted
    return accepted ? .copy : []
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    FloatingPreview.shared.dropTargeted ? .copy : []
  }
  override func draggingExited(_ sender: NSDraggingInfo?) {
    FloatingPreview.shared.dropTargeted = false
  }
  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    FloatingPreview.shared.dropTargeted
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    FloatingPreview.shared.dropTargeted = false
    return BackgroundImport.receive(sender.draggingPasteboard)
  }
  private var tracking: NSTrackingArea?
  override var mouseDownCanMoveWindow: Bool { true }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(
      rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self,
      userInfo: nil)
    tracking = area
    addTrackingArea(area)
  }
  override func mouseEntered(with event: NSEvent) { FloatingPreview.shared.hover(true) }
  override func mouseExited(with event: NSEvent) { FloatingPreview.shared.hover(false) }
}

// Keep window movement separate from incoming file drops and the buttons above this layer.
private struct PreviewDragArea: NSViewRepresentable {
  final class DragView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {
      window?.performDrag(with: event)
    }
  }

  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ view: DragView, context: Context) {}
}

private struct FloatingImage: View {
  @ObservedObject var controller: FloatingPreview
  @ObservedObject var studio = Studio.shared
  var body: some View {
    ZStack(alignment: .top) {
      if studio.connected {
        Monitor(key: controller.parameter).allowsHitTesting(false)
      } else {
        Label("iPhoneの接続を待っています", systemImage: "iphone").foregroundStyle(.white)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      PreviewDragArea().frame(maxWidth: .infinity, maxHeight: .infinity)
      if controller.hovering {
        LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
          .frame(height: 46).allowsHitTesting(false)
        VStack {
          Spacer()
          BackgroundControls(floating: true)
            .background(.black.opacity(0.65), in: Capsule())
            .padding(8)
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
      .overlay {
        if controller.dropTargeted {
          RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3)
            .allowsHitTesting(false)
        }
      }
  }
}

@MainActor
private final class BackgroundSettings: ObservableObject {
  static let shared = BackgroundSettings()
  var busy: Bool { Studio.shared.backgroundBusy }

  func choose() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    panel.allowsMultipleSelection = false
    panel.level = .floating
    NSApp.activate()
    panel.begin { response in
      if response == .OK, let url = panel.url { self.set(url) }
    }
  }

  func set(_ url: URL?) {
    guard !busy else { return }
    Studio.shared.setBackground(url: url)
  }
}

@MainActor
enum BackgroundImport {
  static let types: [NSPasteboard.PasteboardType] =
    [.fileURL, .png, .tiff] + (NSFilePromiseReceiver.readableDraggedTypes + NSImage.imageTypes)
      .map { NSPasteboard.PasteboardType($0) }

  static func receive(_ board: NSPasteboard) -> Bool {
    guard !Studio.shared.backgroundBusy else { return false }
    // Photos can export a file only after the destination accepts the drop.
    if let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self])
      as? [NSFilePromiseReceiver], let promise = promises.first {
      guard promises.count == 1, promise.fileTypes.count <= 1 else { return false }
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      } catch {
        Studio.shared.report(error.localizedDescription)
        return false
      }
      promise.receivePromisedFiles(atDestination: directory, options: [:],
        operationQueue: OperationQueue()) { url, error in
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
          if let error { throw error }
          let bytes = try Data(contentsOf: url)
          DispatchQueue.main.async { Studio.shared.setBackground(data: bytes) }
        } catch { Studio.shared.report(error.localizedDescription) }
      }
      return true
    }
    if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
      as? [URL], let url = urls.first, FileManager.default.isReadableFile(atPath: url.path) {
      guard urls.count == 1 else { return false }
      Studio.shared.setBackground(url: url)
      return true
    }
    guard let images = board.readObjects(forClasses: [NSImage.self]) as? [NSImage],
      images.count == 1, let data = images.first?.tiffRepresentation else { return false }
    Studio.shared.setBackground(data: data)
    return true
  }
}

private struct BackgroundDrop: ViewModifier {
  @State private var targeted = false
  func body(content: Content) -> some View {
    content.contentShape(Rectangle())
      .overlay {
        if targeted {
          RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3)
            .allowsHitTesting(false)
        }
      }
      .dropDestination(for: URL.self) { urls, _ in
        guard urls.count == 1, let url = urls.first, url.isFileURL,
          !BackgroundSettings.shared.busy
        else { return false }
        BackgroundSettings.shared.set(url)
        return true
      } isTargeted: {
        targeted = $0
      }
  }
}

struct BackgroundControls: View {
  var floating = false
  @ObservedObject private var settings = BackgroundSettings.shared
  @ObservedObject private var studio = Studio.shared

  private var buttons: some View {
    Group {
      Button(studio.background == nil ? "背景画像を選択" : "背景画像を変更", systemImage: "photo") {
        settings.choose()
      }.help("背景画像を選択、または画像を1枚ドロップ")
      if studio.background != nil {
        Button("背景画像を削除", systemImage: "trash", role: .destructive) {
          settings.set(nil)
        }.labelStyle(.iconOnly).help("背景画像を削除")
      }
    }.disabled(settings.busy)
  }

  var body: some View {
    if floating {
      HStack(spacing: 12) {
        Button(studio.centerLabel, systemImage: "faceid") { studio.recenter() }
          .disabled(!studio.connected || studio.centerBusy).help(studio.centerLabel)
        buttons
        Button("設定", systemImage: "gearshape") { WorkspaceWindow.shared.open(.settings) }.help("設定")
      }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.white)
        .font(.system(size: 15)).padding(.horizontal, 10).padding(.vertical, 7)
    } else {
      HStack {
        Button {
          settings.choose()
        } label: {
          Color(red: 0.12, green: 0.18, blue: 0.26)
            .frame(width: 64, height: 36)
            .overlay {
              if let image = studio.background {
                Image(decorative: image, scale: 1).resizable()
              }
              if settings.busy { ProgressView().controlSize(.small) }
            }.clipShape(.rect(cornerRadius: 5))
        }.buttonStyle(.plain).disabled(settings.busy).accessibilityLabel("背景画像を選択")
        Spacer()
        buttons
      }.modifier(BackgroundDrop())
    }
  }
}
