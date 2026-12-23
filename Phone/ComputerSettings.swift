import SwiftUI

struct ComputerSettings: View {
  @ObservedObject var state: PhoneState
  @State private var editing: Computer?
  @State private var deleting: Computer?
  @State private var consent: Computer?
  @State private var name = ""

  private func status(_ pc: Computer) -> String {
    if state.failed.contains(pc.id) { return "待ち受け失敗" }
    if state.selected == pc.id { return state.mode == nil ? "接続中" : state.live ? "配信中" : "接続済み" }
    return state.available.contains(pc.id) ? "待機中" : "オフライン"
  }

  var body: some View {
    Section {
      if !state.computers.entries.isEmpty {
        Picker("接続先", selection: Binding(get: { state.computers.pinned }, set: state.select)) {
          Text("自動").tag(UUID?.none)
          ForEach(state.computers.entries) { pc in
            Text(pc.name).tag(Optional(pc.id))
          }
        }
        ForEach(state.computers.entries) { pc in
          HStack {
            Image(systemName: pc.desktop == .mac ? "macbook" : "desktopcomputer")
              .foregroundStyle(state.selected == pc.id ? Color.green : Color.secondary)
            VStack(alignment: .leading) {
              Text(pc.name)
              Text(pc.desktop.rawValue + " · " + status(pc)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
              Button("このPCに固定") { state.select(pc.id) }
              if pc.desktop == .windows {
                if pc.windowsRendering == true {
                  Button("モデル転送を停止して映像のみに戻す") { state.allowRendering(pc.id,false) }
                } else {
                  Button("Windowsでの描画を許可…") { consent = pc }
                }
              }
              Button("名前を変更") { name = pc.name; editing = pc }
              Button("登録を削除", role: .destructive) { deleting = pc }
            } label: {
              Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }.accessibilityLabel(pc.name + "の操作")
          }
        }
        if state.computers.pinned != nil {
          Text("固定したPCがオフラインの間は、ほかのPCに接続しません。")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if let issue = state.computerError {
        Text(issue).foregroundStyle(.red)
        Button("登録を読み直す") { state.reload() }
      }
      if !state.failed.isEmpty {
        Button("待ち受けを再試行") { state.reload() }
      }
      NavigationLink {
        DesktopInstallHelp()
      } label: {
        Label("PC版の入れ方", systemImage: "desktopcomputer")
      }
      PairControls(flow: state.flow, saved: "", forget: {})
    } header: {
      Text("ペアリング済みのPC")
    } footer: {
      Text("自動では配信中のPCを優先し、ほかのPCには同時に配信しません。接続先のMacとはモデルや設定も同期します。")
    }
    .alert("Windowsへモデルと表情を送信しますか？",isPresented:Binding(get:{ consent != nil },set:{ if !$0 { consent = nil } }),presenting:consent) { pc in
      Button("このPCに許可") { state.allowRendering(pc.id,true) }
      Button("映像のみ",role:.cancel) {}
    } message: { pc in
      Text("「\(pc.name)」に現在と今後選択するモデルのMOC・テクスチャ・背景と顔の動きを反映したパラメータを送信します。PC側で内容を取得できます。転送できる素材だけを使用してください。許可はこのメニューから取り消せます。")
    }
    .alert("名前を変更", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
      TextField("PCの名前", text: $name)
      Button("保存") { if let pc = editing { state.rename(pc.id, name) } }
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      Button("キャンセル", role: .cancel) {}
    }
    .confirmationDialog("このiPhoneから登録を削除しますか？",
      isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      titleVisibility: .visible, presenting: deleting
    ) { pc in
      Button(pc.name + "の登録を削除", role: .destructive) { state.remove(pc.id) }
      Button("キャンセル", role: .cancel) {}
    } message: { _ in
      Text("このPCとの接続を終了します。固定先を削除すると自動選択に戻ります。")
    }
  }
}
