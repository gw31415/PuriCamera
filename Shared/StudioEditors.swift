import SwiftUI

/// The unapplied expression settings. It outlives the page, so switching pages or a revision
/// conflict never discards work.
final class ExpressionDraft: ObservableObject {
  static let shared = ExpressionDraft()
  @Published private(set) var base = Profile()
  @Published var draft = Profile()

  @Published var device = DeviceExpressionOptions()
  @Published private(set) var appliedDevice = DeviceExpressionOptions()
  @Published private(set) var loaded = false

  init() {
    #if os(iOS)
      work.async {
        let state = Adaptation.shared.state
        let options = DeviceExpressionOptions(
          inference: Inference.shared.options, enabled: state.enabled, strength: state.strength)
        DispatchQueue.main.async {
          self.device = options
          self.appliedDevice = options
          self.loaded = true
        }
      }
    #endif
  }

  func confirm(_ options: DeviceExpressionOptions) {
    appliedDevice = options
  }

  func calibrationChanged(enabled: Bool) {
    appliedDevice.enabled = enabled
    device.enabled = enabled
  }

  var changes: DeviceExpressionOptions? { device == appliedDevice ? nil : device }
  var dirty: Bool { changes != nil || !ProfileMerge.same(base, draft) }
  /// Follows the applied settings while there is nothing to lose.
  func sync(_ latest: Profile) {
    if ProfileMerge.same(base, draft) || ProfileMerge.same(draft, latest) {
      base = latest
      draft = latest
    }
  }
  func reset(_ latest: Profile) {
    device = appliedDevice
    base = latest
    draft = latest
  }
  /// Absent expression settings are compared as the compatibility preset they evaluate as, so
  /// a first edit does not count the untouched defaults as changes over another device's.
  func merge(_ latest: Profile) -> ProfileMerge? {
    var profiles = [base, draft, latest]
    if profiles.contains(where: { $0.v2 != nil }) {
      for i in profiles.indices { profiles[i].v2 = profiles[i].expression }
    }
    return ProfileMerge(base: profiles[0], draft: profiles[1], latest: profiles[2])
  }
  func rebase(_ latest: Profile) {
    guard let merged = merge(latest) else { return }
    base = latest
    draft = merged.profile
  }
}

extension Profile {
  /// Editing view of `v2`. Absent settings read as the compatibility preset, which is how
  /// they evaluate, and stay absent until something is changed.
  var expression: ExpressionSettings {
    get {
      if let v2 { return v2 }
      var s = ExpressionSettings()
      s.preset = .legacy
      return s
    }
    set { if newValue != expression { v2 = newValue } }
  }
}

private func ruleIssue(_ rule: ExpressionRule, _ axes: [String: ExpressionAxis]) -> String? {
  var r = rule
  // A one-sided input legitimately rests on a bound; the response only needs a nonzero span.
  if r.low == r.neutral, r.high > r.neutral { r.low -= 1 }
  if r.high == r.neutral, r.low < r.neutral { r.high += 1 }
  return r.issue(axes: axes)
}

private func channelName(_ id: String) -> String {
  guard let c = ExpressionChannel.dictionary[id] else { return id.isEmpty ? "なし" : id }
  return c.group + " ・ " + c.name
}

/// Menus over the channel dictionary, by kind and then group.
private struct ChannelMenu: View {
  var excluding: Set<String> = []
  let choose: (ExpressionChannel) -> Void
  var body: some View {
    ForEach(ExpressionChannel.Kind.allCases, id: \.self) { kind in
      let channels = ExpressionChannel.all.filter { $0.kind == kind && !excluding.contains($0.id) }
      if !channels.isEmpty {
        Menu(LocalizedStringKey(kind.rawValue)) {
          ForEach(Array(Set(channels.map(\.group))).sorted(), id: \.self) { group in
            Section(group) {
              ForEach(channels.filter { $0.group == group }) { c in
                Button(c.name) { choose(c) }
              }
            }
          }
        }
      }
    }
  }
}

/// Channel selection, with a free field for IDs this version lacks.
private struct ChannelPicker: View {
  let title: LocalizedStringKey
  @Binding var id: String
  var optional = false
  var body: some View {
    LabeledContent(title) {
      Menu(channelName(id)) {
        if optional { Button("なし") { id = "" } }
        ChannelMenu { id = $0.id }
      }
    }
    TextField("チャンネルID", text: $id).autocorrectionDisabled()
      #if os(iOS)
        .textInputAutocapitalization(.never)
      #endif
    if !id.isEmpty && ExpressionChannel.dictionary[id] == nil {
      Text("このバージョンでは未対応のIDです。設定は保持されます。").font(.caption).foregroundStyle(.secondary)
    }
  }
}

private struct ActionPicker: View {
  let title: LocalizedStringKey
  @Binding var selection: String
  let actions: [String]
  var body: some View {
    Picker(title, selection: $selection) {
      Text("なし").tag("")
      ForEach(actions, id: \.self) { Text($0).tag($0) }
      // Actions are shared between models; keep one this model does not have.
      if !selection.isEmpty && !actions.contains(selection) {
        Text(selection + "（このモデルにはありません）").tag(selection)
      }
    }
  }
}

private struct RuleEditor: View {
  @Binding var rule: ExpressionRule
  let parameter: Parameter?
  private var inputRange: ClosedRange<Float> {
    guard let c = ExpressionChannel.dictionary[rule.input] else { return -1...1 }
    return c.low...c.high
  }
  @ViewBuilder private func bound(
    _ title: String, _ toggle: LocalizedStringKey, _ value: Binding<Float?>,
    _ range: ClosedRange<Float>, _ fallback: Float
  ) -> some View {
    Toggle(
      toggle,
      isOn: Binding(
        get: { value.wrappedValue != nil }, set: { value.wrappedValue = $0 ? fallback : nil }))
    if value.wrappedValue != nil {
      AdjustmentRow(
        title,
        Binding(get: { value.wrappedValue ?? fallback }, set: { value.wrappedValue = $0 }), range)
    }
  }
  var body: some View {
    ChannelPicker(title: "入力", id: $rule.input)
    AdjustmentRow("入力の下端", $rule.low, inputRange)
    AdjustmentRow("入力の中立", $rule.neutral, inputRange)
    AdjustmentRow("入力の上端", $rule.high, inputRange)
    if let p = parameter {
      bound("出力の下限", "出力の下限を指定", $rule.minimum, p.low...p.high, p.low)
      bound("出力の上限", "出力の上限を指定", $rule.maximum, p.low...p.high, p.high)
    }
    AdjustmentRow("応答曲線", $rule.curve, 0.1...4)
    AdjustmentRow("重み", $rule.weight, 0...2)
    AdjustmentRow("遊び", $rule.dead, 0...0.9)
    Toggle("反転", isOn: $rule.invert)
    Picker("合成方法", selection: $rule.blend) {
      ForEach(ExpressionRule.Blend.allCases, id: \.self) {
        Text(LocalizedStringKey($0.rawValue)).tag($0)
      }
    }
    Stepper("優先順位 \(rule.priority)", value: $rule.priority, in: -999...999)
    ChannelPicker(title: "発動条件", id: $rule.condition, optional: true)
    if !rule.condition.isEmpty {
      let c = ExpressionChannel.dictionary[rule.condition]
      AdjustmentRow("条件のしきい値", $rule.threshold, (c?.low ?? -1)...(c?.high ?? 1))
    }
  }
}

struct ExpressionPage: View {
  @ObservedObject var studio = Studio.shared
  @ObservedObject var store = ExpressionDraft.shared
  @Environment(\.scenePhase) private var phase
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var token = UUID()
  @State private var before = false
  @State private var visible = false

  private var settings: Binding<ExpressionSettings> { $store.draft.expression }
  private var model: String { store.draft.model }
  private var file: ModelFile? { studio.models.first { $0.id == model } }
  private var parameters: [Parameter] { model == studio.selection.model ? studio.parameters : [] }
  private var axes: [String: ExpressionAxis] {
    Dictionary(
      parameters.map { ($0.id, ExpressionAxis(low: $0.low, base: $0.base, high: $0.high)) },
      uniquingKeysWith: { a, _ in a })
  }
  private var stale: Bool { store.base.revision != studio.selection.revision }
  private var valid: Bool {
    let s = store.draft.expression
    // Only what was edited here can block; stored settings are preserved as they are.
    let saved = store.base.expression
    return (parameters.isEmpty
      || (s.rules[model] ?? []).allSatisfy {
        saved.rules[model]?.contains($0) == true || ExpressionChannel.dictionary[$0.input] == nil
          || (!$0.condition.isEmpty && ExpressionChannel.dictionary[$0.condition] == nil)
          || ruleIssue($0, axes) == nil
      })
      && s.gestures.allSatisfy { saved.gestures.contains($0) || $0.release <= $0.start }
  }
  private var canEdit: Bool {
    #if os(macOS)
      studio.connected
    #else
      true
    #endif
  }
  private func refresh(reveal: Bool = false) {
    guard visible else { return }
    let shown = stale ? studio.selection : before || !valid ? store.base : store.draft
    #if os(macOS)
      FloatingPreview.shared.edit(token, shown, key: "", reveal: reveal)
    #else
      studio.watch(
        token, previewVisible(phase) ? shown : nil,
        device: stale || before || !valid ? nil : store.changes)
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
          let layout =
            wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
          layout {
            preview.padding(.horizontal).frame(
              width: wide ? geo.size.width * 0.45 : nil,
              height: wide ? nil : min(geo.size.height * 0.34, 240))
            VStack(spacing: 0) {
              form
              if !scrollingActions { actions }
            }
          }
        }
      #endif
    }
    .navigationTitle("表情")
    .onAppear {
      visible = true
      studio.editorOwner = token
      store.sync(studio.selection)
      refresh(reveal: true)
    }
    .onDisappear {
      visible = false
      #if os(macOS)
        FloatingPreview.shared.finish(token)
      #else
        // Capture needs this page's camera demand; unaccepted examples go with the page.
        AdaptationModel.shared.run { $0.cancel() }
        studio.watch(token, nil)
      #endif
      if studio.editorOwner == token { studio.editorOwner = nil }
    }
    .onChange(of: store.draft) { _, _ in
      before = false
      refresh(reveal: true)
    }
    .onChange(of: store.device) { _, _ in
      before = false
      refresh()
    }
    .onChange(of: before) { _, _ in refresh(reveal: true) }
    .onChange(of: studio.selection) { _, latest in
      store.sync(latest)
      refresh()
    }
    .onChange(of: studio.connected) { _, _ in refresh() }
    .onChange(of: phase) { _, _ in refresh() }
  }

  private var preview: some View {
    VStack(spacing: 8) {
      if studio.previewAvailable {
        #if os(iOS)
          Monitor()
        #else
          Button("プレビューを表示", systemImage: "macwindow") { refresh(reveal: true) }
        #endif
        if store.dirty && !stale && valid {
          Toggle("適用前と比較", isOn: $before).toggleStyle(.button)
        }
        Text(stale ? "適用済みの最新設定を表示中" : before || !valid ? "適用前を表示中" : "自分だけのプレビュー")
          .font(.caption).foregroundStyle(.secondary)
      } else {
        Label("接続すると動きを確認できます", systemImage: "info.circle").font(.callout)
      }
    }
  }

  /// A fixed bar would crowd out the form at accessibility text sizes.
  private var scrollingActions: Bool {
    #if os(iOS)
      typeSize.isAccessibilitySize
    #else
      false
    #endif
  }

  private var actions: some View {
    VStack(spacing: 8) {
      Group {
        if studio.pending { Text("設定の反映を待っています") }
        else if stale { Text("「設定の競合」で変更を確認するか、下書きを破棄してください") }
        else if !valid { Text("赤字の項目を確認してください").foregroundStyle(.red) }
        else if !store.dirty { Text("未適用の変更はありません") }
        else if !canEdit { Text("下書きは残ります。iPhoneに接続すると適用できます。") }
        else { Text("下書きに未適用の変更があります") }
      }.font(.caption)
      let layout =
        scrollingActions ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout())
      layout {
        // Explicit styles keep a Form row from triggering both buttons at once.
        Button("下書きを破棄", role: .destructive) { store.reset(studio.selection) }
          .buttonStyle(.bordered)
          .disabled(!store.dirty && !stale)
        if !scrollingActions { Spacer() }
        Button("変更を適用") { studio.apply(store.draft, device: store.changes) }.buttonStyle(.borderedProminent)
          .disabled(!store.dirty || !valid || stale || studio.pending || !canEdit)
      }.controlSize(.large)
    }.padding(.horizontal).padding(.vertical, 12)
  }

  private var form: some View {
    Form {
      #if os(iOS)
        CameraSection()
      #endif
      if scrollingActions { Section { actions } }
      if !studio.compatibility.isEmpty {
        Section { Label(studio.compatibility, systemImage: "exclamationmark.triangle") }
      }
      if stale { conflict }
      basics
      InferenceSettings()
      AdaptationSettings()
      manual
      mapping
      if let file {
        RigSettings(file: file, profile: $store.draft).id(file.id)
      }
      gestures
      triggers
      neutral
    }.formStyle(.grouped)
  }

  private func changes(_ title: LocalizedStringKey, _ paths: [String]) -> some View {
    LabeledContent(title) {
      Text(
        paths.isEmpty
          ? "なし" : Array(Set(paths.map(ProfileMerge.label))).sorted().joined(separator: "\n"))
    }
  }

  private var conflict: some View {
    let merge = store.merge(studio.selection)
    return Section("設定の競合") {
      Label("編集中に設定が更新されました。下書きは残っています。", systemImage: "arrow.triangle.2.circlepath")
      if let merge {
        changes("下書きの変更", merge.mine)
        changes("編集中に変更された設定", merge.theirs)
        if !merge.conflicts.isEmpty { changes("両方で変更（下書きを優先）", merge.conflicts) }
        Button("最新の設定に下書きの変更を重ねる") { store.rebase(studio.selection) }
      } else {
        Text("最新の設定に変更を重ねられません。下書きを破棄すると最新の設定に戻ります。")
      }
    }
  }

  @ViewBuilder private var basics: some View {
    Section {
      Picker("プリセット", selection: settings.preset) {
        ForEach(ExpressionPreset.allCases, id: \.self) {
          Text(LocalizedStringKey($0.rawValue)).tag($0)
        }
      }
    } footer: {
      Text(
        settings.wrappedValue.preset == .legacy
          ? "「互換」は以前の動きを保ちます。割り当てや演出を使うには、別のプリセットを選んでください。"
          : "プリセットはマイクの許可と固定値を変更しません。感度と反転は顔入力で調整します。")
    }
    Section("自然な動き・リップシンク") {
      AdjustmentRow("動きの強度", settings.intensity, 0...1)
      AdjustmentRow("呼吸の深さ", settings.breath, 0...1)
      AdjustmentRow("呼吸の周期（秒）", settings.period, 0.5...10)
      AdjustmentRow("視線の微動", settings.saccade, 0...0.2)
      AdjustmentRow("体が頭に遅れる時間（秒）", settings.bodyLag, 0...0.5)
      AdjustmentRow("口の開きに使う音声の割合", settings.lipSync, 0...1)
      Toggle(
        "口の形のマイナス側を唇の丸めに使う",
        isOn: Binding(
          get: { settings.wrappedValue.rounding[model] == true },
          set: { settings.wrappedValue.rounding[model] = $0 ? true : nil }))
    }
  }

  private func action(_ key: String) -> Binding<String> {
    Binding(
      get: { settings.wrappedValue.actions[key] ?? "" },
      set: { settings.wrappedValue.actions[key] = $0.isEmpty ? nil : $0 })
  }

  private var manual: some View {
    Section {
      ActionPicker(
        title: "表情・モーション", selection: action("manual.always"), actions: file?.actionIDs ?? [])
      ForEach(file?.actionIssues ?? [], id: \.self) {
        Label($0, systemImage: "exclamationmark.triangle").font(.caption)
      }
    } header: {
      Text("手動で表示")
    } footer: {
      Text("「なし」を選んで適用すると解除します。")
    }
  }

  private var rules: Binding<[ExpressionRule]> {
    Binding(
      get: { settings.wrappedValue.rules[model] ?? [] },
      set: { settings.wrappedValue.rules[model] = $0.isEmpty ? nil : $0 })
  }

  private func rule(_ initial: ExpressionRule) -> Binding<ExpressionRule> {
    Binding(
      get: { rules.wrappedValue.first { $0.id == initial.id } ?? initial },
      set: { next in
        if let i = rules.wrappedValue.firstIndex(where: { $0.id == next.id }) {
          rules.wrappedValue[i] = next
        }
      })
  }

  private func add(_ output: String) {
    var r = ExpressionRule(input: "face.mouthOpen", output: output)
    // More than one input on an output is averaged by weight rather than replacing.
    if rules.wrappedValue.contains(where: { $0.output == output }) { r.blend = .average }
    rules.wrappedValue.append(r)
  }

  private var mapping: some View {
    let outputs = Set(rules.wrappedValue.map(\.output))
    let unused = parameters.filter { !outputs.contains($0.id) }
    return Section {
      ForEach(outputs.sorted(), id: \.self) { output in
        let parameter = parameters.first { $0.id == output }
        DisclosureGroup(parameter.map { $0.name + "（" + output + "）" } ?? output) {
          ForEach(rules.wrappedValue.filter { $0.output == output }) { item in
            DisclosureGroup(channelName(item.input)) {
              RuleEditor(rule: rule(item), parameter: parameter)
              Button("この割り当てを削除", role: .destructive) {
                rules.wrappedValue.removeAll { $0.id == item.id }
              }
            }
            if !parameters.isEmpty, let issue = ruleIssue(item, axes) {
              Text(LocalizedStringKey(issue)).font(.caption).foregroundStyle(.red)
            }
          }
          Button("入力を追加", systemImage: "plus") { add(output) }
        }
      }
      if parameters.isEmpty {
        Text("モデルのパラメータを取得すると出力を追加できます。")
      } else if unused.isEmpty {
        Text("すべての出力に割り当てがあります。入力は各出力を開いて追加できます。")
      } else {
        Menu("出力パラメータを追加", systemImage: "plus") {
          ForEach(Array(Set(unused.map(\.group))).sorted(), id: \.self) { group in
            Menu(group) {
              ForEach(unused.filter { $0.group == group }) { p in
                Button(p.name + "（" + p.id + "）") { add(p.id) }
              }
            }
          }
        }
      }
    } header: {
      Text("モデル別の割り当て ・ " + (file?.name ?? ""))
    } footer: {
      Text("割り当てはLive2D調整の連動より優先されます。固定値は常に最優先です。")
    }
  }

  private func gestureBinding(_ initial: ExpressionGesture) -> Binding<ExpressionGesture> {
    Binding(
      get: { settings.wrappedValue.gestures.first { $0.id == initial.id } ?? initial },
      set: { next in
        if let i = settings.wrappedValue.gestures.firstIndex(where: { $0.id == next.id }) {
          settings.wrappedValue.gestures[i] = next
        }
      })
  }

  private var gestures: some View {
    Section("ジェスチャー") {
      ForEach(settings.wrappedValue.gestures) { item in
        let g = gestureBinding(item)
        DisclosureGroup(
          channelName(item.input) + " → " + (item.action.isEmpty ? "なし" : item.action)
        ) {
          ChannelPicker(title: "入力", id: g.input)
          ActionPicker(title: "発動する動作", selection: g.action, actions: file?.actionIDs ?? [])
          AdjustmentRow("開始しきい値", g.start, 0...1)
          AdjustmentRow("解除しきい値", g.release, 0...1)
          AdjustmentRow("最短持続（秒）", g.hold, 0...2)
          AdjustmentRow("再発動待ち（秒）", g.cooldown, 0...5)
          AdjustmentRow("フェード（秒）", g.fade, 0...2)
          TextField("排他グループ", text: g.group)
          Button("このジェスチャーを削除", role: .destructive) {
            settings.wrappedValue.gestures.removeAll { $0.id == item.id }
          }
        }
        if item.release > item.start {
          Text("解除しきい値は開始しきい値以下にしてください").font(.caption).foregroundStyle(.red)
        }
      }
      Button("ジェスチャーを追加", systemImage: "plus") {
        settings.wrappedValue.gestures.append(ExpressionGesture())
      }
    }
  }

  private var triggers: some View {
    let keys = settings.wrappedValue.actions.keys.filter { $0 != "manual.always" }.sorted()
    let available = file?.actionIDs ?? []
    return Section("入力の強さで表示") {
      ForEach(keys, id: \.self) { key in
        DisclosureGroup(channelName(key)) {
          ActionPicker(title: "表情・モーション", selection: action(key), actions: available)
          Text("「なし」を選ぶとこの入力を削除します。").font(.caption)
        }
      }
      let used = Set(settings.wrappedValue.actions.keys)
      if let first = available.first {
        if ExpressionChannel.all.contains(where: { !used.contains($0.id) }) {
          Menu("入力を追加", systemImage: "plus") {
            ChannelMenu(excluding: used) { c in settings.wrappedValue.actions[c.id] = first }
          }
        } else {
          Text("すべての入力を追加済みです。")
        }
      } else {
        Text("表情・モーションのあるモデルを選ぶと入力を追加できます。")
      }
    }
  }

  private var neutral: some View {
    Section("中立値の補正") {
      ForEach(settings.wrappedValue.neutral.keys.sorted(), id: \.self) { key in
        let c = ExpressionChannel.dictionary[key]
        AdjustmentRow(
          channelName(key),
          Binding(
            get: { settings.wrappedValue.neutral[key] ?? 0 },
            set: { settings.wrappedValue.neutral[key] = $0 }),
          (c?.low ?? -1)...(c?.high ?? 1))
        Button("この補正を削除", role: .destructive) { settings.wrappedValue.neutral[key] = nil }
      }
      let used = Set(settings.wrappedValue.neutral.keys)
      if ExpressionChannel.all.contains(where: { !used.contains($0.id) }) {
        Menu("補正を追加", systemImage: "plus") {
          ChannelMenu(excluding: used) { c in settings.wrappedValue.neutral[c.id] = 0 }
        }
      } else {
        Text("すべての入力に補正を追加済みです。")
      }
    }
  }
}
