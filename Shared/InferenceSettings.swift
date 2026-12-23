import SwiftUI

/// Status of applied providers, independent of the editable preview.
private final class InferenceModel: ObservableObject {
  static let shared = InferenceModel()
  @Published var recent: Set<InferenceFeature> = []

  private init() {
    work.async {
      Inference.shared.onFeedback = { recent in
        DispatchQueue.main.async { self.recent = recent }
      }
    }
  }
}

/// Sections for a Form. The options belong to the iPhone; the Mac only explains that.
struct InferenceSettings: View {
  #if os(iOS)
    @ObservedObject private var store = ExpressionDraft.shared
    @ObservedObject private var model = InferenceModel.shared
    @ObservedObject private var mic = MicrophoneModel.shared

    @ViewBuilder private func confirmation(_ feature: InferenceFeature) -> some View {
      let voice = feature == .voiceShape
      let option = store.appliedDevice.inference[feature]
      let applied = model.recent.contains(feature) && mic.status.source != nil
      if option != store.device.inference[feature] {
        Text("「変更を適用」を押すと、配信に反映されます。")
          .font(.subheadline).foregroundStyle(.secondary)
      } else if option.strength == 0 || (voice && store.base.expression.lipSync == 0) {
        Text(option.strength == 0 ? "強さが0%です" : "「口の開きに使う音声の割合」が0%です")
          .font(.subheadline).foregroundStyle(.secondary)
      } else {
        Label {
          Text(voice ? "声を口の動きに反映" : "表情に演出を反映")
        } icon: {
          Image(systemName: applied ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(applied ? Color.green : Color.secondary)
        }
        .accessibilityValue(applied ? "直近4秒間に反映あり" : "直近4秒間に反映なし")
      }
    }

    var body: some View {
      section(
        .voiceShape, "声から口の形を推定", strength: "口形推定の強さ",
        "声に合わせて唇の開閉や丸み、横幅を調整します。先に「音声」で母音を学習してください。")
      section(
        .style, "表情の演出を補う", strength: "表情演出の強さ",
        "顔の動きと声の抑揚がそろったときだけ、笑顔・驚き・困惑の演出を少し強めます。")
      section(
        .events, "笑い声・ため息", strength: "笑い声・ため息の強さ", "笑い声やため息に合わせて演出します。")
    }

    @ViewBuilder private func section(
      _ feature: InferenceFeature, _ title: String, strength: String, _ purpose: String
    ) -> some View {
      let available = Inference.outputs[feature.rawValue] != nil
      let option = store.device.inference[feature]
      Section {
        Toggle(
          title,
          isOn: Binding(
            get: { available && option.enabled },
            set: {
              var next = option
              next.enabled = $0
              store.device.inference[feature] = next
            })
        ).disabled(!available || !store.loaded)
        if available && option.enabled {
          VStack(alignment: .leading) {
            LabeledContent(
              "強さ", value: Double(option.strength),
              format: .percent.precision(.fractionLength(0)))
            Slider(
              value: Binding(
                get: { option.strength },
                set: {
                  var next = option
                  next.strength = $0
                  store.device.inference[feature] = next
                }), in: 0...1, step: 0.05
            ).accessibilityLabel(strength)
          }
        }
        if available && option.enabled { confirmation(feature) }
        if feature == .voiceShape {
          NavigationLink("母音を学習（音声）") {
            MicrophoneSettings(linksToExpression: false).navigationTitle("音声")
          }
        }
      } header: {
        if feature == .voiceShape { Text("端末内推論（このiPhone）") }
      } footer: {
        Text(
          available
            ? purpose + (feature == .voiceShape ? "口形はマイクを使用する端末で推定します。" : "処理はこのiPhone内で行います。")
            : Inference.eventsUnavailable)
      }
    }
  #else
    var body: some View {
      Section("端末内推論") {
        Text("声の口形推定と表情の演出は、iPhoneの設定で個別にオンにします。Macのプレビューは同じ結果を表示します。")
      }
    }
  #endif
}
