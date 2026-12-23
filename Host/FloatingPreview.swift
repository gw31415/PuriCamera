import AppKit
import SwiftUI

@MainActor
final class FloatingPreview: NSObject, NSWindowDelegate, ObservableObject {
  static let shared = FloatingPreview()
  private let token = UUID()
  private var editor: UUID?
  private var draft: Profile?
  private var open = false
  private var embedded = false
  func inline(_ enabled: Bool) {
    embedded = enabled
    sync()
  }
  @Published private(set) var parameter: String?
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
    studio.watch(token, studio.connected && (floating || embedded) ? profile : nil)
  }
  func windowWillClose(_ notification: Notification) {
    open = false
    sync()
  }
  func windowDidMiniaturize(_ notification: Notification) { sync() }
  func windowDidDeminiaturize(_ notification: Notification) { sync() }
}

private final class PreviewHost: NSHostingView<FloatingImage> {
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

private struct FloatingImage: View {
  @ObservedObject var controller: FloatingPreview
  @ObservedObject var studio = Studio.shared
  var body: some View {
    ZStack(alignment: .top) {
      if studio.connected {
        Monitor(key: controller.parameter)
      } else {
        Label("iPhoneの接続を待っています", systemImage: "iphone").foregroundStyle(.white)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      if controller.hovering {
        LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
          .frame(height: 46)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea().allowsHitTesting(false)
  }
}
