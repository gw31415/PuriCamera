import SwiftUI
import UniformTypeIdentifiers

func previewVisible(_ phase: ScenePhase) -> Bool {
  #if os(macOS)
    return phase != .background
  #else
    return phase == .active
  #endif
}

enum Page: String, CaseIterable, Identifiable, Hashable {
  case face = "顔入力"
  case parameters = "Live2D"
  case expression = "表情"
  case audio = "音声"
  case models = "モデル"
  case pair = "ペアリング"
  case settings = "設定"
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .face: return "faceid"
    case .parameters: return "slider.horizontal.3"
    case .expression: return "face.smiling"
    case .audio: return "mic"
    case .models: return "square.3.layers.3d"
    case .pair: return "link"
    case .settings: return "gearshape"
    }
  }
}
struct RoutePicker: View {
  @Binding var route: Route
  @Binding var phone: Bool
  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
      GridRow {
        Text("描画する端末")
        Picker("描画する端末", selection: $phone) {
          Text("Mac").tag(false)
          Text("iPhone").tag(true)
        }
      }
      GridRow {
        Text("接続方法")
        Picker("接続方法", selection: $route) {
          ForEach(Route.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
      }
    }.font(.callout).pickerStyle(.segmented).labelsHidden()
  }
}
struct Monitor: View {
  @ObservedObject var display = Studio.shared.preview
  var key: String?
  var body: some View {
    Color(red: 0.12, green: 0.18, blue: 0.26)
      .aspectRatio(16 / 9, contentMode: .fit)
      .overlay {
        if let frame = display.image {
          Image(decorative: frame, scale: 1).resizable().scaledToFit()
        } else {
          ProgressView().tint(.white)
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if let key, let v = display.value[key] {
          Text(v.formatted(.number.precision(.fractionLength(2)))).monospacedDigit().font(
            .caption.bold()
          ).padding(7).background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white)
            .padding(8)
        }
      }
      #if os(iOS)
        .clipShape(.rect(cornerRadius: 17))
      #endif
  }
}
private struct BadgeImage: View {
  let image: CGImage
  var body: some View {
    GeometryReader { area in
      let side = min(area.size.width, area.size.height)
      // Keep the lower 7/8 of both 16:9 renders in the same square viewport.
      Image(decorative: image, scale: 1).resizable().scaledToFill()
        .frame(width: side, height: side * 8 / 7)
        .frame(width: side, height: side, alignment: .bottom)
        .clipShape(Circle())
    }
  }
}

private struct BadgeFrame: View {
  @ObservedObject var display = Studio.shared.preview
  var body: some View {
    GeometryReader { area in
      if let image = display.image {
        BadgeImage(image: image)
      } else {
        Circle().fill(.black.opacity(0.6)).overlay { ProgressView().tint(.white) }
      }
    }
    .allowsHitTesting(false)
  }
}

struct InlineModel: View {
  @ObservedObject var studio = Studio.shared
  @Environment(\.scenePhase) private var phase
  @State private var token = UUID()
  @State private var playing = false
  @State private var visible = false
  var covered = false
  var compact = false

  private var available: Bool { studio.previewAvailable && studio.editorOwner == nil && !covered }
  private var showing: Bool { playing && available && visible && previewVisible(phase) }
  private func sync() {
    #if os(macOS)
      FloatingPreview.shared.inline(showing)
    #else
      studio.watch(token, showing ? studio.selection : nil)
    #endif
  }
  private var avatar: some View {
    ModelBadge(file: studio.selected)
      .overlay { if showing { BadgeFrame() } }
      .overlay(Circle().strokeBorder(.white, lineWidth: compact ? 2 : 3))
      .compositingGroup()
      .shadow(color: .blue.opacity(0.14), radius: 10, y: 4)
      .overlay {
        if available {
          GeometryReader { g in
            let side = min(g.size.width, g.size.height)
            let diameter = min(48, side * 0.29)
            let center = side * 0.84
            ZStack {
              Circle().fill(Color.accentColor.gradient)
              Image(systemName: showing ? "pause.fill" : "play.fill")
                .font(.system(size: diameter * 0.4, weight: .semibold))
                .foregroundStyle(.white)
                .offset(x: showing ? 0 : diameter * 0.025)
            }
            .frame(width: diameter, height: diameter)
            .overlay(Circle().strokeBorder(.white, lineWidth: diameter * 0.07))
            .compositingGroup()
            .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
            .position(x: center, y: center)
            .accessibilityHidden(true)
          }
        }
      }
  }
  private var caption: some View {
    VStack(spacing: compact ? 10 : 6) {
      Menu {
        ForEach(studio.models) { item in
          Button {
            var next = studio.selection
            next.model = item.id
            studio.apply(next)
          } label: {
            if studio.selection.model == item.id {
              Label(item.name, systemImage: "checkmark")
            } else {
              Text(studio.canPreviewModel(item.id) ? item.name : item.name + "（未同期）")
            }
          }.disabled(studio.selection.model == item.id || !studio.canPreviewModel(item.id))
        }
      } label: {
        HStack(spacing: 5) {
          Text(studio.selected?.name ?? "PuriCamera").lineLimit(1).minimumScaleFactor(0.75)
          Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(
            .secondary)
        }.font(compact ? .headline : .title2.bold()).foregroundStyle(.primary)
      }.menuIndicator(.hidden).disabled(!studio.previewAvailable || studio.pending)
        #if os(macOS)
          .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        #endif
      if available {
        Button {
          playing.toggle()
        } label: {
          Label(
            showing ? "プレビューを停止" : "ライブプレビュー",
            systemImage: showing ? "pause.circle.fill" : "video.fill"
          )
          .foregroundStyle(.blue).font(.subheadline.weight(.medium))
        }.buttonStyle(.plain)
      } else if studio.editorOwner != nil {
        Text("調整中").font(.caption).foregroundStyle(.secondary)
      }
    }
  }
  var body: some View {
    Group {
      #if os(macOS)
        HStack(spacing: 12) {
          Button {
            FloatingPreview.shared.toggle()
          } label: {
            avatar.frame(width: 148, height: 148).contentShape(Circle())
          }.buttonStyle(.plain).accessibilityLabel("プレビューウインドウを開閉").help("プレビューウインドウを開閉")
            .overlay(alignment: .bottomTrailing) {
              if available {
                Button {
                  playing.toggle()
                } label: {
                  Color.clear.frame(width: 48, height: 48).contentShape(Circle())
                }.buttonStyle(.plain).accessibilityLabel(showing ? "プレビューを停止" : "ライブプレビュー")
              }
            }
          caption
        }
      #else
        VStack(spacing: 12) {
          Button {
            playing.toggle()
          } label: {
            avatar.contentShape(Circle())
          }.buttonStyle(.plain).disabled(!available)
            .accessibilityLabel(showing ? "プレビューを停止" : "ライブプレビュー")
          caption.layoutPriority(1)
        }
      #endif
    }
    .onAppear {
      visible = true
      sync()
    }
    .onDisappear {
      visible = false
      playing = false
      sync()
    }
    .onChange(of: showing) { _, _ in sync() }
    #if os(macOS)
      .onChange(of: studio.connected) { _, connected in if !connected { playing = false } }
    #endif
    .onChange(of: studio.selection) { _, _ in if showing { sync() } }
    #if os(macOS)
      .background(
        MenuVisibility { shown in
          visible = shown
          if !shown {
            playing = false
            sync()
          }
        })
    #endif
  }
}

#if os(macOS)
  // MenuBarExtra may retain its SwiftUI hierarchy while the menu is hidden.
  private struct MenuVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void
    init(_ changed: @escaping (Bool) -> Void) { self.changed = changed }
    final class Observer: NSView {
      var changed: ((Bool) -> Void)?
      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
          NotificationCenter.default.addObserver(
            self, selector: #selector(refresh), name: NSWindow.didChangeOcclusionStateNotification,
            object: window)
        }
        refresh()
      }
      @objc func refresh() {
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          changed?(window?.occlusionState.contains(.visible) == true)
        }
      }
    }
    func makeNSView(context: Context) -> Observer {
      let v = Observer()
      v.changed = changed
      return v
    }
    func updateNSView(_ view: Observer, context: Context) { view.changed = changed }
  }
#endif

struct AdjustmentRow: View {
  let label: String
  @Binding var x: Float
  let bounds: ClosedRange<Float>
  @ScaledMetric(relativeTo: .body) private var fieldWidth: CGFloat = 85
  init(_ label: String, _ x: Binding<Float>, _ bounds: ClosedRange<Float>) {
    self.label = label
    _x = x
    self.bounds = bounds
  }
  var body: some View {
    VStack {
      HStack {
        Text(label)
        Spacer()
        TextField(
          label,
          value: Binding(
            get: { x }, set: { x = min(bounds.upperBound, max(bounds.lowerBound, $0)) }),
          format: .number.precision(.fractionLength(0...3))
        ).font(.body.monospacedDigit()).foregroundStyle(.blue).multilineTextAlignment(.trailing)
          .textFieldStyle(.roundedBorder).frame(width: fieldWidth)
      }
      if bounds.upperBound > bounds.lowerBound {
        Slider(value: $x, in: bounds) { Text(label) }
        HStack {
          Text(bounds.lowerBound.formatted())
          Spacer()
          Text(bounds.upperBound.formatted())
        }.font(.caption).foregroundStyle(.secondary)
      }
    }.padding(.vertical, 4)
  }
}
extension Parameter {
  var initial: Adjustment { Adjustment(lo: low, hi: high, value: base) }
}
struct Editor: View {
  @ObservedObject var studio = Studio.shared
  @Environment(\.dismiss) var dismiss
  @Environment(\.scenePhase) var phase
  let channel: Channel?
  let parameter: Parameter?
  @State private var start: Profile
  /// This item's value in `start`, to tell an edit from an untouched draft.
  @State private var original: Adjustment
  let initial: Adjustment
  let key: String
  @State var value: Adjustment
  @State private var before = false
  @State private var token = UUID()
  @State private var submitted: Profile?
  init(face: Channel? = nil, param: Parameter? = nil, profile: Profile) {
    channel = face
    parameter = param
    _start = State(initialValue: profile)
    let id = face?.id ?? param?.id ?? ""
    key = id
    let standard = face?.initial ?? param?.initial ?? Adjustment()
    initial = standard
    let current =
      (face != nil ? profile.face[id] : profile.params[profile.model]?[id]) ?? standard
    _value = State(initialValue: current)
    _original = State(initialValue: current)
  }
  private var latest: Adjustment {
    (channel != nil ? studio.selection.face[key] : studio.selection.params[start.model]?[key])
      ?? initial
  }
  private func summary(_ a: Adjustment) -> String {
    let n = { (x: Float) in x.formatted(.number.precision(.fractionLength(0...3))) }
    if a.fixed { return "固定値 " + n(a.value) }
    var parts = [
      "感度 " + n(a.gain), "補正 " + n(a.offset), "範囲 " + n(a.lo) + "〜" + n(a.hi),
      "反応 " + n(a.response),
    ]
    if a.dead != 0 { parts.append("遊び " + n(a.dead)) }
    if a.invert { parts.append("反転") }
    if a.both { parts.append("左右連動") }
    if !a.source.isEmpty { parts.append("入力 " + a.source) }
    return parts.joined(separator: " ・ ")
  }
  private func rebase() {
    let next = latest
    if value == original { value = next }
    original = next
    start = studio.selection
  }
  var valid: Bool { channel != nil ? value.lo < value.hi : value.fixed || value.lo <= value.hi }
  var draft: Profile {
    var p = start
    if value != original { p.set(key, value == initial ? nil : value, faceInput: channel != nil) }
    return p
  }
  var stale: Bool { studio.selection.revision != start.revision }
  func refresh(reveal: Bool = false) {
    #if os(macOS)
      FloatingPreview.shared.edit(
        token, stale ? nil : before || !valid ? start : draft, key: key, reveal: reveal)
    #else
      guard studio.editorOwner == token, previewVisible(phase), !stale else {
        studio.watch(token, nil)
        return
      }
      if valid || before { studio.watch(token, before ? start : draft) }
    #endif
  }
  var preview: some View {
    VStack(spacing: 8) {
      if studio.previewAvailable && !stale {
        #if os(macOS)
          HStack {
            Button("プレビューを表示", systemImage: "macwindow") { refresh(reveal: true) }
            Button(before ? "調整中に戻る" : "適用前と比較") {
              before.toggle()
              refresh(reveal: true)
            }
          }
        #else
          Monitor(key: key)
            .overlay(alignment: .topLeading) {
              Button(before ? "調整中に戻る" : "適用前と比較") {
                before.toggle()
                refresh()
              }.buttonStyle(.borderedProminent).controlSize(.small).padding(9)
            }
        #endif
        Text(
          before
            ? "適用前を表示中"
            : studio.parameters.contains(where: { $0.id == key })
              ? "自分だけのプレビュー" : "このモデルに対応する項目はありません"
        ).font(.caption).foregroundStyle(.secondary)
      } else {
        Label(stale ? "設定が更新されました。下書きは残っています" : "接続すると動きを確認できます", systemImage: "info.circle").font(
          .callout
        ).padding()
      }
    }
  }
  var form: some View {
    Form {
      if stale {
        let otherModel = parameter != nil && studio.selection.model != start.model
        Section("設定の競合") {
          LabeledContent("最新", value: summary(latest))
          LabeledContent("下書き", value: summary(value == original ? latest : value))
          if otherModel {
            Text("配信モデルが切り替わりました。元のモデルに戻すと再適用できます。")
          }
          Button("最新の設定に下書きを重ねる") { rebase() }.disabled(otherModel)
        }
      }
      if let c = channel {
        Section {
          if c.eye { Toggle("左右に同じ設定を使う", isOn: $value.both) }
          if start.params[start.model]?[key]?.fixed == true {
            Label("Live2D 側の固定値が優先されます", systemImage: "lock.fill").foregroundStyle(.secondary)
          }
          AdjustmentRow(c.eye ? "開きの感度" : "感度", $value.gain, 0...3)
          if c.positive {
            AdjustmentRow(c.eye ? "閉じたとみなす値" : "開き始め", $value.lo, 0...0.95)
            AdjustmentRow(c.eye ? "全開とみなす値" : "最大入力", $value.hi, 0.05...1)
          } else {
            AdjustmentRow("中央の遊び", $value.dead, 0...0.5)
          }
          AdjustmentRow("中心の補正", $value.offset, -1...1)
          Toggle("反転", isOn: $value.invert)
          AdjustmentRow("追従の速さ", $value.response, 0.01...1)
        } header: {
          Text(c.group + " ・ モデル共通")
        } footer: {
          Text(key)
        }
      } else if let p = parameter {
        Section {
          Picker("動作", selection: $value.fixed) {
            Text("連動").tag(false)
            Text("固定値").tag(true)
          }.pickerStyle(.segmented)
          if value.fixed {
            AdjustmentRow("固定値", $value.value, p.low...p.high)
          } else {
            Picker("入力", selection: $value.source) {
              Text("モデル標準").tag("")
              ForEach(Channel.all) { c in Text(c.group + " ・ " + c.name).tag(c.id) }
              Text("呼吸").tag("ParamBreath")
            }
            Toggle("反転", isOn: $value.invert)
            AdjustmentRow("感度", $value.gain, 0...3)
            AdjustmentRow("オフセット", $value.offset, (p.low - p.high)...(p.high - p.low))
            AdjustmentRow(
              "滑らかさ", Binding(get: { 1 - value.response }, set: { value.response = 1 - $0 }),
              0...0.99)
            AdjustmentRow("最小値", $value.lo, p.low...p.high)
            AdjustmentRow("最大値", $value.hi, p.low...p.high)
          }
        } header: {
          Text(p.id + " ・ 初期値 " + p.base.formatted())
        }
      }
      Button("初期値を試す") { value = initial }
    }.formStyle(.grouped)
  }
  var actions: some View {
    VStack {
      if !valid { Text("入力範囲を確認してください").foregroundStyle(.red).font(.caption) }
      Button {
        let next = draft
        submitted = next
        studio.apply(next)
      } label: {
        Text("変更を適用").frame(maxWidth: .infinity)
      }.buttonStyle(.borderedProminent).controlSize(.large).disabled(
        !valid || stale || studio.pending || !canEdit)
    }.padding(.horizontal).padding(.vertical, 12)
  }
  var canEdit: Bool {
    #if os(macOS)
      studio.connected
    #else
      true
    #endif
  }
  var body: some View {
    Group {
      #if os(macOS)
        VStack(spacing: 0) {
          preview.padding()
          form
          actions
        }
      #else
        GeometryReader { geo in
          let wide = geo.size.width > geo.size.height
          if wide {
            HStack(spacing: 0) {
              preview.padding().frame(width: geo.size.width * 0.47)
              VStack(spacing: 0) {
                form
                actions
              }
            }
          } else {
            VStack(spacing: 0) {
              preview.frame(height: min(geo.size.height * 0.38, 260)).padding(.horizontal)
                .padding(
                  .top)
              form
              actions
            }
          }
        }
      #endif
    }
    .navigationTitle(channel?.name ?? parameter?.name ?? "調整")
    .onAppear {
      studio.editorOwner = token
      refresh(reveal: true)
    }.onDisappear {
      #if os(macOS)
        FloatingPreview.shared.finish(token)
      #else
        studio.watch(token, nil)
      #endif
      if studio.editorOwner == token { studio.editorOwner = nil }
    }
    .onChange(of: value) { _, _ in
      before = false
      refresh(reveal: true)
    }
    .onChange(of: studio.connected) { _, _ in refresh() }
    .onChange(of: phase) { _, _ in refresh() }
    .onChange(of: studio.selection) { _, new in
      if let submitted, new.revision != start.revision, submitted.face == new.face,
        submitted.params == new.params, submitted.model == new.model
      {
        dismiss()
      } else {
        refresh()
      }
    }
  }
}
// Keep native list insets. Add space inside the label so the whole row stays tappable.
private struct DetailRow: ViewModifier {
  @ScaledMetric(relativeTo: .body) private var inset: CGFloat = 5
  func body(content: Content) -> some View {
    content.padding(.vertical, inset).contentShape(Rectangle())
  }
}

struct FaceView: View {
  @ObservedObject var studio = Studio.shared
  var body: some View {
    List {
      ForEach(["目の開き", "視線", "口", "眉", "顔の向き", "体の追従"], id: \.self) { group in
        Section(group) {
          ForEach(Channel.all.filter { $0.group == group }) { c in
            NavigationLink {
              Editor(face: c, profile: studio.selection)
            } label: {
              HStack {
                Text(c.name)
                Spacer()
                let v = studio.selection.face[c.id] ?? c.initial
                if v.both { Image(systemName: "link") }
                Text(v.gain.formatted(.number.precision(.fractionLength(2))) + "×").foregroundStyle(
                  .secondary
                ).monospacedDigit()
              }.modifier(DetailRow())
            }
          }
        }
      }
    }
  }
}
struct ParameterList: View {
  @ObservedObject var studio = Studio.shared
  @State private var search = ""
  @State private var group = ""
  @State private var modified = false
  @State private var confirm = false

  private func filters(_ groups: [String]) -> some View {
    let picker = Picker("部位", selection: $group) {
      Text("すべて").tag("")
      ForEach(groups, id: \.self) { Text($0).tag($0) }
    }.labelsHidden().pickerStyle(.menu)
    let changed = Toggle("変更のみ", isOn: $modified).toggleStyle(.button)
    return ViewThatFits(in: .horizontal) {
      HStack {
        picker.fixedSize()
        Spacer(minLength: 16)
        changed.fixedSize()
      }
      VStack(alignment: .leading) {
        picker
        changed
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal)
    .padding(.top)
    .padding(.bottom, 8)
  }

  var body: some View {
    let params = studio.parameters
    let groups = Array(Set(params.map(\.group))).sorted()
    let map = studio.selection.params[studio.selection.model] ?? [:]
    VStack(spacing: 0) {
      filters(groups)
      List {
        ForEach(groups.filter { group.isEmpty || group == $0 }, id: \.self) { section in
          let rows = params.filter {
            $0.group == section && (!modified || map[$0.id] != nil)
              && (search.isEmpty || ($0.name + $0.id).localizedCaseInsensitiveContains(search))
          }
          if !rows.isEmpty {
            Section(section) {
              ForEach(rows) { p in
                NavigationLink {
                  Editor(param: p, profile: studio.selection)
                } label: {
                  HStack {
                    VStack(alignment: .leading, spacing: 4) {
                      Text(p.name)
                      Text(p.id).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if map[p.id] != nil {
                      Image(systemName: "slider.horizontal.3").foregroundStyle(.blue)
                    } else {
                      Text(p.base.formatted()).monospacedDigit().foregroundStyle(.secondary)
                    }
                  }.modifier(DetailRow())
                }
              }
            }
          }
        }
        if !map.isEmpty {
          Section {
            Button("このモデルの調整をリセット", role: .destructive) { confirm = true }.modifier(DetailRow())
          }
        }
      }.searchable(text: $search, prompt: "名前・IDで検索")
    }.confirmationDialog("このモデルの調整をリセットしますか？", isPresented: $confirm) {
      Button("リセット", role: .destructive) {
        var p = studio.selection
        #if os(macOS)
          FloatingPreview.shared.show()
        #endif
        p.params[p.model] = nil
        studio.apply(p)
      }
    }
  }
}
struct ModelsView: View {
  @ObservedObject var studio = Studio.shared
  @State private var picking = false
  @State private var choice: ModelFile?
  @AppStorage("syncModels") private var syncModels = true
  @State private var manual: ModelFile?
  /// The iPhone copy shown when the confirmation opened, in `Packet.replacing` terms.
  @State private var seen: String?
  #if os(iOS)
    @State private var deleting: ModelFile?
  #endif
  private func confirm(_ model: ModelFile) {
    seen = studio.peer.contains(model.id) ? studio.peerManifests[model.id] : ""
    manual = model
  }
  var body: some View {
    List {
      if !studio.compatibility.isEmpty {
        Section { Label(studio.compatibility, systemImage: "exclamationmark.triangle") }
      }
      Section {
        #if os(macOS)
          Toggle("iPhoneに自動同期", isOn: $syncModels)
            .onChange(of: syncModels) { _, enabled in
              if enabled {
                work.async {
                  studio.failedModels.removeAll()
                  studio.syncMissing()
                }
              }
            }
        #endif
        if let id = studio.syncID {
          ProgressView(value: studio.syncProgress) {
            Text(studio.models.first { $0.id == id }?.name ?? "モデルを受信中")
          } currentValueLabel: {
            Text(studio.syncProgress == 1 ? "確認中" : studio.syncProgress.formatted(.percent))
          }
        }
      }
      Section("モデルライブラリ") {
        ForEach(studio.models) { model in
          let match = studio.peer.contains(model.id)
          #if os(iOS)
            let canChoose = studio.canPreviewModel(model.id)
            let missing = "Macにありません"
          #else
            let canChoose = match
            let missing = "iPhoneにありません"
          #endif
          let selected = studio.selection.model == model.id
          let mismatch =
            match && studio.peerManifests[model.id].map { $0 != model.manifest } == true
          #if os(macOS)
            let syncable = studio.connected && !model.bundled && studio.syncID == nil
          #else
            let syncable = false
          #endif
          // Tapping a missing model offers the transfer; a present one is selected.
          let transferable = syncable && !match
          Button {
            if transferable { confirm(model) } else { choice = model }
          } label: {
            HStack {
              Image(systemName: selected ? "checkmark.circle.fill" : "person.crop.square").font(
                .title2
              ).foregroundStyle(selected ? Color.accentColor : .secondary)
              VStack(alignment: .leading, spacing: 4) {
                Text(model.name)
                Text(
                  !studio.connected
                    ? (model.bundled ? "内蔵モデル" : "この端末に保存済み")
                    : mismatch
                      ? "付属ファイルが異なります"
                      : match
                      ? (studio.peerManifests[model.id] == nil ? "モデルIDが一致" : "同期済み")
                      : studio.syncID == model.id
                        ? "同期中" : transferable ? "iPhoneに転送…" : missing
                ).font(
                  .caption
                ).foregroundStyle(.secondary)
              }
              Spacer()
              if selected { Text("使用中").font(.caption).foregroundStyle(.secondary) }
            }.modifier(DetailRow())
          }.disabled(!transferable && (selected || !canChoose || studio.pending))
          #if os(iOS)
            .swipeActions(allowsFullSwipe: false) {
              if !model.bundled {
                Button("削除", systemImage: "trash") { deleting = model }.tint(.red)
                  .disabled(studio.syncID != nil || studio.importing || studio.pending)
              }
            }
          #endif
          if mismatch && syncable {
            Button("iPhoneの付属ファイルを置き換える…", systemImage: "arrow.triangle.2.circlepath") {
              confirm(model)
            }
          }
          #if os(iOS)
            if mismatch && !model.bundled {
              Text("自動では置き換えません。Macの内容にそろえるには、Macの「モデル」画面で操作してください。")
                .font(.caption).foregroundStyle(.secondary)
            }
          #endif
          if !model.actionIssues.isEmpty {
            DisclosureGroup("表情・モーションの注意（\(model.actionIssues.count)件）") {
              ForEach(model.actionIssues, id: \.self) { Text($0).font(.caption) }
            }
          }
        }
      }
      Section {
        NavigationLink("表情の割り当てと自動最適化") { ExpressionPage() }
      } footer: {
        Text("使用中のモデルが対象です。")
      }
      Section {
        Button("モデルを追加", systemImage: "plus") { picking = true }.disabled(studio.importing)
        if studio.importing { ProgressView() }
      } footer: {
        #if os(iOS)
          Text("追加したモデルは、一覧で左にスワイプすると削除できます。Macのモデルは残ります。")
        #else
          Text("MacのモデルをiPhoneに転送します。付属ファイルが異なる場合は、内容を確認してから置き換えてください。")
        #endif
      }
    }.confirmationDialog(
      seen != "" ? "iPhoneの付属ファイルを置き換えますか？" : "iPhoneに転送しますか？",
      isPresented: Binding(get: { manual != nil }, set: { if !$0 { manual = nil } }),
      presenting: manual
    ) { model in
      let replacing = seen != ""
      let confirmed = seen
      Button(
        model.name + (replacing ? " を置き換える" : " を転送"), role: replacing ? .destructive : nil
      ) { work.async { studio.syncMissing(model.id, confirmed: confirmed) } }
    } message: { _ in
      if seen != "" {
        Text("iPhoneの付属ファイル（表情・モーションなど）をMacの内容に置き換えます。iPhoneだけにある付属ファイルは削除されます。")
      }
    }.fileImporter(isPresented: $picking, allowedContentTypes: [.folder, .zip]) { result in
      do { studio.install(try result.get()) } catch { studio.issue = error.localizedDescription }
    }.confirmationDialog(
      "配信モデルを切り替えますか？",
      isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
      presenting: choice
    ) { m in
      Button(m.name + " を使用") {
        var p = studio.selection
        p.model = m.id
        studio.apply(p)
      }
    }
    #if os(iOS)
      .alert(
        "モデルを削除しますか？",
        isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
        presenting: deleting
      ) { model in
        Button(model.name + " を削除", role: .destructive) {
          studio.deleteModel(model.id, manifest: model.manifest)
        }
        Button("キャンセル", role: .cancel) {}
      } message: { model in
        Text(
          (studio.selection.model == model.id ? "内蔵モデルのArch-chanに切り替えます。" : "")
            + "このiPhoneからのみ削除します。Macで自動同期がオンの場合は、再び転送されることがあります。"
        )
      }
    #endif
  }
}
struct CommonPage: View {
  let page: Page
  @ViewBuilder var body: some View {
    switch page {
    case .face: FaceView()
    case .parameters: ParameterList()
    case .expression: ExpressionPage()
    case .audio: MicrophoneSettings()
    case .models: ModelsView()
    default: EmptyView()
    }
  }
}
struct ModelBadge: View {
  let file: ModelFile?
  @State private var portrait: CGImage?
  var body: some View {
    GeometryReader { g in
      ZStack {
        Circle().fill(.white.opacity(0.55))
        if let portrait {
          BadgeImage(image: portrait)
        } else {
          Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.blue)
        }
      }
    }.aspectRatio(1, contentMode: .fit)
      .task(id: file?.id) {
        portrait = nil
        guard let file else { return }
        let result = await Task.detached(priority: .utility) { () -> CGImage? in
          guard let a = try? Avatar(file), let b = try? Renderer(a, preview: true).draw(a.base)
          else { return nil }
          let image = CIImage(cvPixelBuffer: b)
          return CIContext().createCGImage(
            image, from: image.extent)
        }.value
        if !Task.isCancelled { portrait = result }
      }
  }
}
struct StudioAlert: ViewModifier {
  @ObservedObject var studio = Studio.shared
  func body(content: Content) -> some View {
    content.alert(
      "PuriCamera",
      isPresented: Binding(get: { !studio.issue.isEmpty }, set: { if !$0 { studio.issue = "" } })
    ) {
      Button("OK") { studio.issue = "" }
    } message: {
      Text(studio.issue)
    }
  }
}
extension Mode {
  var label: String { (phone ? "iPhone描画" : "Mac描画") + " · " + (usb ? "USB" : "ワイヤレス") }
}
