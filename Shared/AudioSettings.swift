import SwiftUI

/// Mirrors AudioCapture for SwiftUI. Every call hops to work; state arrives on main.
@MainActor
final class AudioDeviceModel: ObservableObject {
  static let shared = AudioDeviceModel()
  @Published var state = AudioCaptureState()
  @Published var inputs: [AudioInput] = []
  private var known: AudioInput?

  init() {
    // The shared model lives as long as the process, like the capture it mirrors.
    work.async {
      let capture = AudioCapture.shared
      capture.onState = { snapshot in
        DispatchQueue.main.async { AudioDeviceModel.shared.apply(snapshot) }
      }
      capture.refresh()
    }
  }
  private func apply(_ snapshot: AudioCaptureState) {
    state = snapshot
    if known != snapshot.input {
      known = snapshot.input
      work.async { [weak self] in
        let inputs = AudioCapture.shared.inputs
        DispatchQueue.main.async { self?.inputs = inputs }
      }
    }
  }
  func appear() {
    work.async {
      let inputs = AudioCapture.shared.inputs
      DispatchQueue.main.async { self.inputs = inputs }
      AudioCapture.shared.refresh()
    }
  }
  func enable() { work.async { AudioCapture.shared.requestConsent() } }
  func disable() { work.async { AudioCapture.shared.revokeConsent() } }
  func select(_ id: String) { work.async { AudioCapture.shared.selectInput(id) } }
  func test() { work.async { AudioCapture.shared.startTest(learning: false) } }
  func endTest() { work.async { AudioCapture.shared.endTest() } }
  func learn() { work.async { AudioCapture.shared.startTest(learning: true) } }
  func cancelLearning() { endTest() }
  func applyLearning(_ id: UUID) {
    work.async {
      AudioCapture.shared.applyLearning(id)
      AudioCapture.shared.endTest()
    }
  }
  func restoreLearning() { work.async { AudioCapture.shared.restoreLearning() } }
  func resetLearning() { work.async { AudioCapture.shared.resetLearning() } }
  func openSettings() {
    #if os(iOS)
      if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    #else
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
        NSWorkspace.shared.open(url)
      }
    #endif
  }
}

/// Sections for a Form: local microphone consent, input device and per-mic vowel learning.
/// Testing and learning request temporary local access independently of streaming.
struct AudioDeviceSettings: View {
  @State private var confirmingDeletion = false
  @ObservedObject private var model = AudioDeviceModel.shared
  private static let kana = ["無音": "静かにする", "A": "ア", "I": "イ", "U": "ウ", "E": "エ", "O": "オ"]

  private var consent: Binding<Bool> {
    Binding(
      get: { model.state.consent },
      set: { if $0 { model.enable() } else { model.disable() } })
  }
  private var selection: Binding<String> {
    Binding(get: { model.state.preferred }, set: { model.select($0) })
  }

  private var status: some View {
    Group {
      if model.state.permission == .denied {
        Label("マイクの許可がありません", systemImage: "mic.slash")
        #if os(macOS)
          Button("システム設定を開く") { model.openSettings() }
        #else
          Button("設定アプリを開く") { model.openSettings() }
        #endif
      } else if model.state.testing && model.state.active {
        Text("この端末のマイクを使用中")
      } else if model.state.consent {
        Label(model.state.reason, systemImage: model.state.available ? "mic.fill" : "mic.slash")
          .foregroundStyle(model.state.available ? .primary : .secondary)
      } else {
        Text("オフ").foregroundStyle(.secondary)
      }
      if !model.state.notice.isEmpty {
        Text(model.state.notice).font(.callout).foregroundStyle(.secondary)
      }
    }
  }
  private var meter: some View {
    VStack(alignment: .leading, spacing: 6) {
      ProgressView(value: model.state.level) { Text("入力レベル") }.progressViewStyle(.linear)
      ProgressView(value: model.state.speech) { Text("発話") }.progressViewStyle(.linear)
    }
  }
  private var device: some View {
    Picker("入力デバイス", selection: selection) {
      Text("システムの既定").tag("")
      ForEach(model.inputs) { input in Text(input.name).tag(input.id) }
    }
  }
  private func comparison(_ candidate: AudioCandidateState) -> some View {
    Group {
      Text("画面を離れると未適用の学習結果は消えます。「アイウエオ」と発音して、適用前と適用後の認識を比べてください。")
        .font(.callout)
      ForEach(Array(["ア", "イ", "ウ", "エ", "オ"].enumerated()), id: \.offset) { i, name in
        LabeledContent(name) {
          Text("\(percent(candidate.before, i)) → \(percent(candidate.after, i))").monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
          "\(name)、適用前\(percent(candidate.before, i))、適用後\(percent(candidate.after, i))")
      }
      Button("学習結果を適用") { model.applyLearning(candidate.id) }
      Button("未適用の学習結果を破棄", role: .destructive) { model.cancelLearning() }
    }
  }
  private func percent(_ values: [Float]?, _ i: Int) -> String {
    guard let values, values.indices.contains(i) else { return "未学習" }
    return "\(Int((values[i] * 100).rounded()))%"
  }
  private var learning: some View {
    Group {
      if let l = model.state.learning {
        VStack(alignment: .leading, spacing: 8) {
          Text(l.label == "無音" ? "無音を学習中" : "「\(Self.kana[l.label] ?? l.label)」を学習中")
            .font(.headline)
          Group {
            if l.needsPause {
              Text("いったん声を止めてください")
            } else if l.label == "無音" {
              Text("そのまま静かにしてください")
            } else if l.progress > 0 {
              Text("そのまま声を伸ばしてください")
            } else {
              Text("「\(Self.kana[l.label] ?? l.label)」と少し長めに発音してください")
            }
          }.font(.callout).foregroundStyle(.secondary)
          if !l.hint.isEmpty { Text(l.hint).font(.caption).foregroundStyle(.orange) }
          ProgressView(value: l.recording ? l.progress : 0).progressViewStyle(.linear)
          ProgressView(value: l.level).progressViewStyle(.linear).tint(.green)
            .accessibilityLabel("学習中の入力レベル")
          Text("3回中\(l.repetition)回目").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        Button("学習を中止", role: .destructive) { model.cancelLearning() }
      } else if let candidate = model.state.candidate {
        comparison(candidate)
      } else {
        HStack {
          Text("このマイクの学習")
          Spacer()
          Text(model.state.learned == nil ? (model.state.restorable ? "前の学習結果のみ" : "未学習") : "学習済み").foregroundStyle(.secondary)
        }
        Button(model.state.learned == nil ? "学習を開始" : "もう一度学習") { model.learn() }
          .disabled(model.state.requesting || model.state.permission == .denied)
        if model.state.restorable {
          Button("前の学習結果に戻す") { model.restoreLearning() }
        }
        if model.state.learned != nil || model.state.restorable {
          Button("学習結果を削除", role: .destructive) { confirmingDeletion = true }
            .confirmationDialog("このマイクの現在と以前の学習結果をすべて削除しますか？", isPresented: $confirmingDeletion, titleVisibility: .visible) {
              Button("削除", role: .destructive) { model.resetLearning() }
            }
        }
        if !model.state.issue.isEmpty {
          Label(model.state.issue, systemImage: "exclamationmark.triangle").font(.callout)
        }
      }
    }
  }

  var body: some View {
    Group {
      Section {
        #if os(macOS)
          device
        #endif
        Toggle("プレビュー・配信でこのマイクを使う", isOn: consent)
          .disabled(model.state.requesting)
        if model.state.requesting {
          HStack {
            ProgressView()
            Text("マイクの許可を確認中")
          }
        }
        status
        if model.state.active { meter }
        if model.state.learning == nil && model.state.candidate == nil {
          if model.state.testing {
            Button("テストを終了") { model.endTest() }
          } else if !model.state.active && model.state.permission != .denied {
            Button("このマイクをテスト") { model.test() }.disabled(model.state.requesting)
          }
        }
      } header: {
        Text("マイク")
      } footer: {
        Text("テストと母音の学習では、この端末のマイクが一時的にオンになります。画面を閉じるとテストは終了します。音声そのものは保存も送信もしません。")
        #if os(macOS)
          Text("デバイスを外すと、再接続するまでシステムの既定に切り替わります。")
        #endif
      }
      Section {
        learning
      } header: {
        Text("母音の学習")
      } footer: {
        Text("最初は静かにしてください。次に、表示された母音を、間を空けて3回ずつ発音してください。声が安定した部分を自動で切り出して使います。「学習結果を適用」を押すと、音声の特徴を示す統計値だけをマイク別に保存し、ペアリングした端末と同期します。")
      }
    }
  }
}
