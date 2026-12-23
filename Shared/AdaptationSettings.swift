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
  #if os(iOS)
    @ObservedObject private var store = ExpressionDraft.shared
    @ObservedObject private var model = AdaptationModel.shared
    @State private var confirmingDelete = false
  #endif

  var body: some View {
    #if os(iOS)
      phone
    #else
      Section("個人校正") {
        Text("顔の個人校正はiPhoneで行います。iPhoneの表情設定で「個人校正」を収録・適用すると、補正済みの表情がMacへ届きます。")
          .foregroundStyle(.secondary)
      }
    #endif
  }

  #if os(iOS)
    private var phone: some View {
      let s = model.state
      return Section {
        if !store.loaded {
          ProgressView("校正設定を読み込み中")
        } else if !s.calibrated {
          Text("正面でも口が開くときは、唇を軽く閉じて「中立」を収録してください。")
        }
        Toggle(
          "個人校正を使う",
          isOn: $store.device.enabled
        ).disabled(!s.calibrated || !store.loaded)
        VStack(alignment: .leading) {
          LabeledContent("強さ", value: Double(store.device.strength), format: .percent.precision(.fractionLength(0)))
          Slider(
            value: $store.device.strength,
            in: 0...1, step: 0.05
          ).disabled(!store.loaded).accessibilityLabel("個人校正の強さ")
        }
        if s.suggestDownClosed {
          Label("下を向いたときに口が半開きになりますか？　実際には閉じている場合だけ、下の「下を向いて口を閉じる」を収録してください。", systemImage: "lightbulb")
            .font(.callout)
        } else {
          Text("下を向いたときだけ口が開く場合は「下を向いて口を閉じる」だけを収録できます。普段のカメラ位置で試してください。")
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
            Text("顔を検出すると現在の値と候補を比較できます。")
          } else {
            LabeledContent("比較・適用時の強さ", value: Double(s.strength), format: .percent.precision(.fractionLength(0)))
          }
          ForEach(s.metrics) { m in
            LabeledContent(ExpressionChannel.dictionary["arkit." + m.id]?.name ?? m.id) {
              Text("現在 \(m.before, format: .percent.precision(.fractionLength(0))) → 候補 \(m.after, format: .percent.precision(.fractionLength(0)))")
                .monospacedDigit()
            }
          }
          Text("画面を離れると未適用の収録は消えます。「変更を適用」では収録は保存されません。").font(.callout)
          Button("校正を適用") { model.calibration { $0.accept() } }.disabled(s.capturing != nil)
          Button("未適用の収録をすべて破棄", role: .destructive) { model.run { $0.cancel() } }
        }
        if s.canUndo { Button("直前の校正を元に戻す") { model.calibration { $0.undo() } } }
        if s.calibrated || s.canUndo {
          Button("校正を削除", role: .destructive) { confirmingDelete = true }
            .confirmationDialog("現在と以前の校正、未適用の収録をすべて削除しますか？", isPresented: $confirmingDelete, titleVisibility: .visible) {
              Button("削除", role: .destructive) { model.calibration { $0.delete() } }
            }
        }
      } header: {
        Text("個人校正")
      } footer: {
        Text("オン・オフと強さは「変更を適用」で保存します。「校正を適用」で収録を確定し、個人校正をオンにします。まず普段の表情を「中立」として収録し、必要な動きを追加してください。「収録」を押したら、約1秒経ってから表情を保ってください。適用するまで配信は変わりません。「中立」から収録し直すと以前の校正を置き換えます。下向きだけの追加では、ほかの校正を残します。保存するのは統計値だけで、このiPhoneの外へは送りません。頭の向きと視線は変更しません。")
      }
    }
  #endif
}
