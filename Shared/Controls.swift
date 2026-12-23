import SwiftUI
import UniformTypeIdentifiers

func previewVisible(_ phase: ScenePhase) -> Bool {
  #if os(macOS)
    return phase != .background
  #else
    return phase == .active
  #endif
}

enum Page: String, Identifiable, Hashable {
  static let customizationTitle = "アバターの設定"
  static let customization: [Page] = [.face, .expression, .audio, .parameters, .models]

  case face = "顔の動き"
  case parameters = "Live2Dパラメータ"
  case expression = "表情"
  case audio = "音声"
  case models = "モデル管理"
  case pair = "ペアリング"
  case settings = "一般"
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .face: return "person.crop.circle"
    case .parameters: return "slider.horizontal.3"
    case .expression: return "face.smiling"
    case .audio: return "mic"
    case .models: return "square.3.layers.3d"
    case .pair: return "link"
    case .settings: return "gearshape"
    }
  }
}

struct StreamingModelRow: View {
  var body: some View {
    LabeledContent("配信モデル") { ModelPicker() }
  }
}

struct StreamingHint: View {
  var body: some View {
    Text("PCの通話・配信アプリで、カメラとして「PuriCamera」を選んでください。")
      .font(.caption).foregroundStyle(.secondary)
  }
}

struct RoutePicker: View {
  @Binding var route: Route
  @Binding var phone: Bool?
  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
      GridRow {
        Text("描画する端末")
        Picker("描画する端末", selection: $phone) {
          Text("自動").tag(Bool?.none)
          Text("PC").tag(Bool?.some(false))
          Text("iPhone").tag(Bool?.some(true))
        }
      }
      GridRow {
        Text("接続方法")
        Picker("接続方法", selection: $route) {
          ForEach(Route.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
      }
    }.font(.callout).pickerStyle(.segmented).labelsHidden()
    Text("アバターの映像を作る端末を選びます。「自動」では温度や電源、処理負荷、接続方法を考慮します。iPhoneの映像が届く速度が落ち続けると、転送量の少ないPC描画を優先します。")
      .font(.caption).foregroundStyle(.secondary)
  }
}
struct PreviewPicture: View {
  let frame: PreviewEngine.Frame
  var key: String?
  var body: some View {
    Image(decorative: frame.image, scale: 1).resizable().scaledToFit()
      .overlay(alignment: .bottomTrailing) {
        if let key, let index = frame.ids[key] {
          let v = frame.values[index]
          Text(v.formatted(.number.precision(.fractionLength(2)))).monospacedDigit().font(
            .caption.bold()
          ).padding(7).background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white)
            .padding(8)
        }
      }
  }
}

struct Monitor: View {
  @ObservedObject var display = Studio.shared.preview
  var key: String?
  var fullScreen = false
  var body: some View {
    Color(red: 0.12, green: 0.18, blue: 0.26)
      .aspectRatio(16 / 9, contentMode: .fit)
      .overlay {
        if let frame = display.frame {
          PreviewPicture(frame: frame, key: key)
        } else {
          ProgressView().tint(.white)
        }
      }
      #if os(iOS)
        .clipShape(.rect(cornerRadius: fullScreen ? 0 : 17))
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

private struct ModelChoiceDialog: ViewModifier {
  @Binding var choice: ModelFile?
  @ObservedObject private var studio = Studio.shared

  func body(content: Content) -> some View {
    content.confirmationDialog(
      "配信モデルを切り替えますか？",
      isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
      titleVisibility: .visible, presenting: choice
    ) { m in
      Button(m.name + " を使用") {
        var p = studio.selection
        p.model = m.id
        studio.apply(p)
      }
    }
  }
}

struct ModelPicker: View {
  @State private var choice: ModelFile?
  @ObservedObject private var studio = Studio.shared
  var body: some View {
    Menu {
      ForEach(studio.models) { item in
        Button {
          choice = item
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
        Text(studio.selected?.name ?? "未選択").lineLimit(1).minimumScaleFactor(0.75)
        Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(
          .secondary)
      }.font(.headline).foregroundStyle(.primary)
    }.modifier(ModelChoiceDialog(choice: $choice)).menuIndicator(.hidden).disabled(!studio.previewAvailable || studio.pending)
      #if os(macOS)
        .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
      #endif
  }
}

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
    var parts = [channel?.eye == true ? "開きの感度 " + n(a.gain) : "感度 " + n(a.gain)]
    if let c = channel {
      if c.positive {
        parts.append((c.eye ? "閉じたとみなす値 " : "開き始め ") + n(a.lo))
        parts.append((c.eye ? "全開とみなす値 " : "最大入力 ") + n(a.hi))
      } else {
        parts.append("中央の遊び " + n(a.dead))
      }
      parts.append("顔の動きの基準位置 " + n(a.offset))
      parts.append("追従の速さ " + n(a.response))
      if a.both { parts.append("左右に同じ設定を使う") }
    } else {
      let source = Channel.all.first { $0.id == a.source }
      let name = source.map { $0.group + "・" + $0.name }
      parts.append("入力 " + (name ?? (a.source.isEmpty ? "モデル標準" : a.source == "ParamBreath" ? "呼吸" : a.source)))
      parts.append("オフセット " + n(a.offset))
      parts.append("滑らかさ " + n(1 - a.response))
      parts.append("最小値 " + n(a.lo))
      parts.append("最大値 " + n(a.hi))
    }
    if a.invert { parts.append("反転") }
    return parts.joined(separator: "・")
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
      studio.watch(token, before || !valid ? start : draft)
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
            }.disabled(value == original || !valid)
          }
        #else
          Monitor(key: key)
            .overlay(alignment: .topLeading) {
              Button(before ? "調整中に戻る" : "適用前と比較") {
                before.toggle()
                refresh()
              }.disabled(value == original || !valid).buttonStyle(.borderedProminent).controlSize(.small).padding(9)
            }
        #endif
        Text(
          before || !valid
            ? "適用前を表示中"
            : studio.parameters.contains(where: { $0.id == key })
              ? (value == original ? "適用済みの設定を表示中" : "プレビュー中（配信には未反映）")
              : "このモデルに対応する項目はありません"
        ).font(.caption).foregroundStyle(.secondary)
      } else {
        Label(stale ? "設定が更新されました。下書きは残っています。" : "MacとiPhoneを接続すると動きを確認できます。", systemImage: "info.circle").font(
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
            Text("配信モデルが変わりました。下書きを残すにはこの画面を開いたまま、ペアリングした端末で元のモデルに戻してください。その後「最新の設定を基に下書きを更新」を押してください。")
          }
          Button("最新の設定を基に下書きを更新") { rebase() }.disabled(otherModel)
        }
      }
      if let c = channel {
        Section {
          if c.eye { Toggle("左右に同じ設定を使う", isOn: $value.both) }
          if start.params[start.model]?[key]?.fixed == true {
            Label("「Live2Dパラメータ」の固定値が優先されます。", systemImage: "lock.fill").foregroundStyle(.secondary)
          }
          AdjustmentRow(c.eye ? "開きの感度" : "感度", $value.gain, 0...3)
          if c.positive {
            AdjustmentRow(c.eye ? "閉じたとみなす値" : "開き始め", $value.lo, 0...0.95)
            AdjustmentRow(c.eye ? "全開とみなす値" : "最大入力", $value.hi, 0.05...1)
          } else {
            AdjustmentRow("中央の遊び", $value.dead, 0...0.5)
          }
          AdjustmentRow("顔の動きの基準位置", $value.offset, -1...1)
          Toggle("反転", isOn: $value.invert)
          AdjustmentRow("追従の速さ", $value.response, 0.01...1)
        } header: {
          Text(c.group + "・モデル共通")
        } footer: {
          if key == "ParamEyeBallX" || key == "ParamEyeBallY" {
            Text("視線がずれるときは、正面を見たまま「正面を再設定」を押してください。Macではプレビューにポインタを重ねると表示されます。iPhoneでは設定を閉じ、プレビュー下部の左から2番目にある顔のボタンを押してください。瞳の動きが小さいときは感度を上げます。")
          }
          if key == "ParamMouthOpenY" {
            Text("口を閉じてもアバターの口が開くときは「開き始め」を少し上げます。下を向いたときだけ開く場合は、iPhoneの「表情」→「個人校正」で「下を向いて口を閉じる」を収録してください。")
          }
          LabeledContent("パラメータID", value: key)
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
              ForEach(Channel.all) { c in Text(c.group + "・" + c.name).tag(c.id) }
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
          Text(p.id + "・初期値 " + p.base.formatted())
        } footer: {
          if !value.fixed { Text("「表情」でこのパラメータに入力を割り当てると、連動よりもその割り当てが優先されます。") }
        }
      }
      Button("この項目の調整を初期設定に戻す") { value = initial }
    }.formStyle(.grouped)
  }
  private var rangeError: String {
    guard let channel else { return "最小値は最大値以下にしてください。" }
    return channel.eye ? "「閉じたとみなす値」は「全開とみなす値」より小さくしてください。"
      : "「開き始め」は「最大入力」より小さくしてください。"
  }
  var actions: some View {
    VStack {
      if studio.pending {
        Text("設定の反映を待っています。").font(.caption)
      } else if value != original {
        Label("この画面を離れると未適用の変更は失われます。", systemImage: "exclamationmark.triangle").font(.callout)
      }
      if !valid { Text(rangeError).foregroundStyle(.red).font(.caption) }
      Button {
        let next = draft
        submitted = next
        studio.apply(next)
      } label: {
        Text("変更を適用").frame(maxWidth: .infinity)
      }.buttonStyle(.borderedProminent).controlSize(.large).disabled(
        !valid || stale || studio.pending || value == original)
    }.padding(.horizontal).padding(.vertical, 12)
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
      } else if value == original && parameter != nil && new.model != start.model {
        // The parameter belongs to the previous model.
        dismiss()
      } else {
        if value == original { rebase() }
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
  private func option(_ key: WritableKeyPath<TrackingOptions, Bool>) -> Binding<Bool> {
    Binding {
      (studio.selection.tracking ?? TrackingOptions())[keyPath: key]
    } set: { enabled in
      var profile = studio.selection
      var options = profile.tracking ?? TrackingOptions()
      options[keyPath: key] = enabled
      profile.tracking = options
      studio.apply(profile)
    }
  }
  var body: some View {
    List {
      Section("正面の再設定") {
        Toggle("新しい正面へ滑らかに戻す", isOn: option(\.smoothCenter))
      }.disabled(studio.pending)
      Section {
        Toggle("飲み物などで口元が隠れたら口の動きを抑える", isOn: option(\.protectMouth))
        Toggle("一時的な遮りでは表情と姿勢を保つ", isOn: option(\.holdOcclusion))
        Toggle("長く見失ったらゆっくり自然な姿勢へ戻す", isOn: option(\.relax))
        Toggle("画面外への移動・iPhone未接続時にモデルを消す", isOn: option(\.fadeExit))
        Toggle("再認識したら滑らかに追従を再開", isOn: option(\.smoothReturn))
      } header: {
        Text("顔を見失ったとき")
      } footer: {
        Text("画面の端へ移動して顔を見失ったときは、背景を残してモデルをフェードアウトします。Mac版の起動中は、iPhoneが未接続の間もプレビューと仮想カメラに背景だけを表示します。")
      }.disabled(studio.pending)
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
                if v.both { Text("左右共通").font(.caption) }
                Text("感度 " + v.gain.formatted(.number.precision(.fractionLength(2))) + "×").foregroundStyle(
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
    let changed = Toggle("調整済みのみ", isOn: $modified).toggleStyle(.button)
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
    let map = studio.selection.params[studio.selection.model] ?? [:]
    let params = studio.parameters.filter {
      (!modified || map[$0.id] != nil)
        && (search.isEmpty || ($0.name + $0.id).localizedCaseInsensitiveContains(search))
    }
    let groups = Array(Set(studio.parameters.map(\.group))).sorted()
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
        TextField("名前・IDで検索", text: $search)
          .textFieldStyle(.plain)
          .autocorrectionDisabled()
          #if os(iOS)
            .textInputAutocapitalization(.never)
            .submitLabel(.search)
          #endif
        if !search.isEmpty {
          Button("検索をクリア", systemImage: "xmark.circle.fill") { search = "" }
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
      .padding(.horizontal)
      .padding(.top, 8)
      filters(groups)
      List {
        if studio.parameters.isEmpty {
          Text("モデルのパラメータをまだ取得できていません。")
        } else if !params.contains(where: { group.isEmpty || $0.group == group }) {
          Text("条件に合うパラメータがありません。検索語や絞り込みを変更してください。")
        }
        ForEach(groups.filter { group.isEmpty || group == $0 }, id: \.self) { section in
          let rows = params.filter { $0.group == section }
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
                    if let adjustment = map[p.id] {
                      Text(adjustment.fixed ? "固定値 " + adjustment.value.formatted() : "連動（調整済み）").foregroundStyle(.blue)
                    } else {
                      Text("連動（初期値 " + p.base.formatted() + "）").monospacedDigit().foregroundStyle(.secondary)
                    }
                  }.modifier(DetailRow())
                }
              }
            }
          }
        }
        if !map.isEmpty {
          Section {
            Button("このモデルのLive2Dパラメータをリセット", role: .destructive) { confirm = true }.modifier(DetailRow())
          }
        }
      }.scrollDismissesKeyboard(.interactively)
    }.confirmationDialog("このモデルのLive2Dパラメータをリセットしますか？", isPresented: $confirm, titleVisibility: .visible) {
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
  @State private var deleting: ModelFile?
  var body: some View {
    List {
      if !studio.compatibility.isEmpty {
        Section { Label(studio.compatibility, systemImage: "exclamationmark.triangle") }
      }
      Section {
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
          let canChoose = studio.canPreviewModel(model.id)
          let selected = studio.selection.model == model.id
          let mismatch =
            match && studio.peerManifests[model.id].map { $0 != model.manifest } == true
          HStack {
            Button {
              choice = model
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
                        ? "付属ファイルが異なります。両端末のモデルを確認してください。"
                        : match
                          ? (studio.peerManifests[model.id] == nil ? "接続先に同じモデルがあります（付属ファイルは未確認）" : "同期済み")
                          : studio.syncID == model.id
                            ? "同期中" : "未同期"
                  ).font(
                    .caption
                  ).foregroundStyle(.secondary)
                }
                Spacer()
                if selected { Text("配信モデル").font(.caption).foregroundStyle(.secondary) }
              }.modifier(DetailRow())
            }.buttonStyle(.plain).disabled(selected || !canChoose || studio.pending)
            if !model.bundled {
              Button("削除", systemImage: "trash", role: .destructive) { deleting = model }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
                .disabled(studio.syncID != nil || studio.importing || studio.pending)
            }
          }
          if !model.actionIssues.isEmpty {
            DisclosureGroup("表情・モーションの注意（\(model.actionIssues.count)件）") {
              ForEach(model.actionIssues, id: \.self) { Text($0).font(.caption) }
            }
          }
        }
      }
      Section {
        Button("モデルを追加", systemImage: "plus") { picking = true }.disabled(studio.importing)
        if studio.importing { ProgressView() }
      } footer: {
        Text("モデルのフォルダまたはZIPファイルを選んでください。追加・変更・削除はペアリングした端末と自動同期します。接続していない間の変更は次の接続時に反映されます。")
      }
    }.fileImporter(isPresented: $picking, allowedContentTypes: [.folder, .zip]) { result in
      do { studio.install(try result.get()) } catch { studio.issue = error.localizedDescription }
    }.modifier(ModelChoiceDialog(choice: $choice))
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
          + "このモデルの背景一覧も削除し、ペアリングした端末に反映します。ほかのモデルの背景は残ります。"
      )
    }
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
  var label: String { (phone ? "iPhone描画" : "PC描画") + "・" + (usb ? "USB" : "ワイヤレス") }
}

struct VideoControls: View {
  @Binding var options: VideoOptions
  var body: some View {
    Group {
      Picker("動作品質", selection:$options.quality) {
        Text("自動").tag(0)
        Text("低遅延優先").tag(1)
        Text("画質優先").tag(2)
        Text("省電力優先").tag(3)
      }
      DisclosureGroup("iPhone描画の詳細設定") {
        Toggle("両端で対応する場合はHEVCを使用",isOn:$options.hevc)
        Toggle("全フレームをキーフレームにする",isOn:$options.intra)
        Text("通常は最大15フレーム間隔です。画質設定はiPhoneで描画するときの転送量に反映されます。")
          .font(.caption)
      }
    }
  }
}
