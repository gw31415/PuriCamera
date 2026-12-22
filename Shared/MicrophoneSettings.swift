import SwiftUI

@MainActor
final class MicrophoneModel: ObservableObject {
  static let shared = MicrophoneModel()
  @Published var status = MicrophoneStatus()

  init() {
    // Queued before any device section, so availability observation is in place first.
    work.async {
      Microphone.shared.onStatus = { snapshot in
        DispatchQueue.main.async { MicrophoneModel.shared.status = snapshot }
      }
    }
  }
  func set(_ preferences: MicrophonePreferences) {
    status.preferences = preferences
    work.async { Microphone.shared.setPreferences(preferences) }
  }
  func trial(_ on: Bool) {
    status.trial = on
    work.async { Microphone.shared.setTrial(on) }
  }
  func retry() { work.async { Microphone.shared.refresh() } }
}

/// A name over its wrapping state, compact at any Dynamic Type size.
struct StatusRow: View {
  let name: String
  let detail: String
  let icon: String?
  init(_ name: String, _ detail: String, icon: String? = nil) {
    self.name = name
    self.detail = detail
    self.icon = icon
  }
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      if let icon { Image(systemName: icon).accessibilityHidden(true) }
      VStack(alignment: .leading, spacing: 2) {
        Text(name)
        Text(detail).font(.subheadline).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .accessibilityElement(children: .combine)
  }
}

/// Input selection, the explicit trial demand and this device's consent and learning.
/// Opening the page alone records nothing.
struct MicrophoneSettings: View {
  /// Off when opened from the expression page, so the two pages do not stack endlessly.
  var linksToExpression = true
  @ObservedObject private var model = MicrophoneModel.shared
  #if os(iOS)
    private let phone = true
  #else
    private let phone = false
  #endif

  private func binding<T>(_ path: WritableKeyPath<MicrophonePreferences, T>) -> Binding<T> {
    Binding(
      get: { model.status.preferences[keyPath: path] },
      set: {
        var next = model.status.preferences
        next[keyPath: path] = $0
        model.set(next)
      })
  }
  private func device(_ name: String, _ available: Bool, _ reason: String) -> some View {
    StatusRow(name, reason, icon: available ? "checkmark.circle" : "mic.slash")
  }

  var body: some View {
    Form {
      if phone {
        Section {
          Picker("入力方式", selection: binding(\.mode)) {
            Text("オフ").tag(MicrophoneMode.off)
            Text("自動").tag(MicrophoneMode.auto)
            Text("iPhone").tag(MicrophoneMode.iphone)
            Text("Mac").tag(MicrophoneMode.mac)
          }
          switch model.status.preferences.mode {
          case .auto:
            Picker("優先する端末", selection: binding(\.priority)) {
              Text("iPhone").tag(MicrophoneSource.iphone)
              Text("Mac").tag(MicrophoneSource.mac)
            }
          case .iphone, .mac:
            Toggle("使えないときは別の端末に切り替える", isOn: binding(\.fallback))
          case .off:
            EmptyView()
          }
          Stepper(value: binding(\.trim), in: MicrophonePreferences.trimRange, step: 10) {
            LabeledContent("同期の補正", value: "\(model.status.preferences.trim) ms")
          }
        } header: {
          Text("音声の入力元")
        } footer: {
          Text("正の値で口の動きが遅くなります。各端末のマイクは、その端末で許可したときだけ使います。")
        }
      } else {
        Section {
          Text("入力元はiPhoneのPuriCameraで選びます。Macのマイクを使うには、下の「この端末のマイクを使う」をオンにし、iPhoneで入力方式を「Mac」または「自動」にしてください。")
            .font(.callout)
        } header: {
          Text("音声の入力元")
        }
      }
      Section {
        StatusRow("状態", model.status.message)
        device(
          phone ? "iPhone" : "Mac", model.status.localAvailable, model.status.localReason)
        if phone {
          device("Mac", model.status.remoteAvailable, model.status.remoteReason)
        } else {
          device("iPhoneとの接続", model.status.connected, model.status.connected ? "接続中" : "未接続")
        }
        Toggle(
          "音声を試す・学習する",
          isOn: Binding(get: { model.status.trial }, set: { model.trial($0) }))
        Button("マイクを再確認") { model.retry() }
      } header: {
        Text("現在の状態")
      } footer: {
        Text("試用はこの画面を閉じると終了します。学習は、この端末のマイクが入力元として使用中のときに行えます。")
      }
      AudioDeviceSettings()
      if linksToExpression {
        Section {
          NavigationLink("声の推論と表情の設定") { ExpressionPage() }
        } footer: {
          Text("口の開きに使う音声の割合や、声を使う推論は「表情」で調整します。")
        }
      }
    }
    .formStyle(.grouped)
    .onDisappear { model.trial(false) }
  }
}
