import SwiftUI

extension Adaptation {
  /// Confined to the session `work` queue.
  static let shared = Adaptation(storage: .local("adaptation.json"))
}

@MainActor
final class AdaptationModel: ObservableObject {
  static let shared = AdaptationModel()
  @Published var state = Adaptation.State()

  init() {
    work.async {
      Adaptation.shared.changed = { state in
        DispatchQueue.main.async { AdaptationModel.shared.state = state }
      }
      Adaptation.shared.changed(Adaptation.shared.state)
    }
  }
  func calibration(_ action: @escaping (Adaptation) -> Bool) {
    work.async {
      guard action(Adaptation.shared) else { return }
      Studio.shared.mark("personal")
      Studio.shared.announce()
      let enabled = Adaptation.shared.state.enabled
      DispatchQueue.main.async { ExpressionDraft.shared.calibrationChanged(enabled: enabled) }
    }
  }

  func run(_ action: @escaping (Adaptation) -> Void) {
    work.async { action(Adaptation.shared) }
  }
}

/// A Form section. Capturing needs a live camera, so place it on a page that already
/// watches the preview, and call `AdaptationModel.shared.run { $0.cancel() }` when that
/// page closes. The section itself cannot: a Form drops rows that scroll out of sight.
struct AdaptationSettings: View {
  @ObservedObject private var store = ExpressionDraft.shared
  @ObservedObject private var model = AdaptationModel.shared
  @State private var confirmingDelete = false

  var body: some View {
    let s = model.state
    return Section {
      if !store.loaded {
        ProgressView("校正設定を読み込み中")
      } else if !s.calibrated {
        Text("正面を向いて口を閉じたときにアバターの口が開く場合は、まず「顔の動き」で「開き始め」を調整してください。それでも開く場合は、iPhoneで唇を軽く閉じて「中立」を収録してください。")
      }
      if !s.calibrated { Text("強さは収録前に設定できます。補正を使うにはiPhoneで収録結果を適用してください。").font(.caption) }
      Toggle(
        "個人校正を使う",
        isOn: $store.device.enabled
      ).disabled(!s.calibrated || !store.loaded)
      VStack(alignment: .leading) {
        LabeledContent(
          "強さ", value: Double(store.device.strength), format: .percent.precision(.fractionLength(0))
        )
        Slider(
          value: $store.device.strength,
          in: 0...1, step: 0.05
        ).disabled(!store.loaded).accessibilityLabel("個人校正の強さ")
      }
      #if os(iOS)
        if s.suggestDownClosed {
          Label(
            "下を向くとアバターの口が半開きになりますか？ 自分の口を閉じている場合だけ、下の「下を向いて口を閉じる」を収録してください。", systemImage: "lightbulb"
          )
          .font(.callout)
        } else {
          Text("下を向いたときだけアバターの口が開く場合は「下を向いて口を閉じる」だけを収録してください。普段のカメラ位置で試してください。")
            .font(.callout).foregroundStyle(.secondary)
        }
        ForEach(AdaptationStep.allCases) { step in
          LabeledContent {
            if s.capturing == step {
              Button("中止", role: .cancel) { model.run { $0.abort() } }.buttonStyle(.borderless)
            } else {
              Button("収録") { model.run { $0.begin(step) } }.buttonStyle(.borderless)
                .disabled(s.capturing != nil).accessibilityLabel("\(step.label)を収録")
            }
          } label: {
            Text(step.label)
            if s.capturing == step {
              ProgressView(value: s.progress)
            } else if let count = s.counts[step] {
              Text("\(s.hasCandidate ? "未適用" : "適用済み")・\(count)件")
            }
          }
        }
        if !s.message.isEmpty { Text(s.message) }
        if s.hasCandidate {
          if s.metrics.isEmpty {
            Text("顔を検出すると現在の値と未適用の収録結果を比較できます。")
          } else {
            LabeledContent(
              "比較・適用時の強さ", value: Double(s.strength), format: .percent.precision(.fractionLength(0))
            )
          }
          ForEach(s.metrics) { m in
            LabeledContent(ExpressionChannel.dictionary["arkit." + m.id]?.name ?? m.id) {
              Text(
                "適用前 \(m.before, format: .percent.precision(.fractionLength(0))) → 適用後 \(m.after, format: .percent.precision(.fractionLength(0)))"
              )
              .monospacedDigit()
            }
          }
          Text("画面を離れると未適用の収録は消えます。保存するには「収録結果を適用」を押してください。").font(.callout)
          Button("収録結果を適用") { model.calibration { $0.accept() } }.disabled(s.capturing != nil)
          Button("未適用の収録をすべて破棄", role: .destructive) { model.run { $0.cancel() } }
        }
      #else
        Text("新しい校正の収録はiPhoneで行います。")
      #endif
      if s.canUndo { Button("前の校正に戻す") { model.calibration { $0.undo() } } }
      if s.calibrated || s.canUndo {
        Button("校正を削除", role: .destructive) { confirmingDelete = true }
          .confirmationDialog(
            "現在と以前の校正、未適用の収録をすべて削除しますか？", isPresented: $confirmingDelete, titleVisibility: .visible
          ) {
            Button("削除", role: .destructive) { model.calibration { $0.delete() } }
          }
      }
    } header: {
      Text("個人校正")
    } footer: {
      Text("収録した表情を基に顔の動きを補正します。個人校正のオン・オフと強さを保存するには「変更を適用」を押してください。校正の統計値はペアリングした端末と同期し、削除も反映されます。")
    }
  }
}
