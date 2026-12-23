import SwiftUI

@MainActor private final class RigReview: ObservableObject {
  @Published var record = RigRecord()
  @Published var busy = false
  @Published var message = ""
  private var key = ""
  private var task: Task<Void, Never>?
  deinit { task?.cancel() }

  func open(_ file: ModelFile) {
    guard key != RigRecord.key(file) else { return }
    cancel()
    key = RigRecord.key(file)
    record = RigRecord.load(file, .standard)
    message = ""
  }
  func cancel() {
    task?.cancel()
    task = nil
    busy = false
  }
  func analyze(_ file: ModelFile, _ profile: Binding<Profile>) {
    cancel()
    let snapshot = profile.wrappedValue
    let before = RigRecord.Fingerprint(snapshot, file.id)
    busy = true
    message = ""
    task = Task {
      let worker = Task.detached(priority: .utility) { try RigAnalyzer.analyze(file, profile: snapshot) }
      let result = await withTaskCancellationHandler {
        await worker.result
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled, key == RigRecord.key(file) else { return }
      busy = false
      let now = profile.wrappedValue
      guard now.model == file.id, RigRecord.Fingerprint(now, file.id) == before else {
        message = "解析中に下書きが変わりました。もう一度解析してください。"
        return
      }
      switch result {
      case .success(let found):
        record.replace(found, profile: now, model: file.id)
        record.save(file, .standard)
        if found.isEmpty { message = "提案できる未割り当てのパラメータはありません。" }
      case .failure:
        message = "モデルを解析できませんでした。"
      }
    }
  }
}

/// Optional per-model mapping suggestions (§10.1). Only the add and undo buttons edit the draft.
struct RigSettings: View {
  let file: ModelFile
  @Binding var profile: Profile
  @AppStorage("rig.enabled") private var enabled = false
  @State private var confirmingDelete = false
  @StateObject private var review = RigReview()

  @ObservedObject private var studio = Studio.shared
  private var projected: RigRecord { review.record.projected(profile, model: file.id) }
  private var stale: Bool { projected.stale(profile, model: file.id) }

  var body: some View {
    Section {
      Toggle("割り当て候補を表示", isOn: $enabled)
      if enabled { controls }
    } header: {
      Text("モデルの割り当て候補")
    } footer: {
      Text("候補の表示、判定、反転、感度、動きの強さはこの端末に自動保存されます。確認して追加し、「変更を適用」を押すまで配信は変わりません。")
    }
    .onAppear { review.open(file) }
    .onChange(of: studio.selection) { _, _ in
      review.record = RigRecord.load(file, .standard)
    }
    .onChange(of: RigRecord.key(file)) { _, _ in review.open(file) }
    .onChange(of: enabled) { _, on in if !on { review.cancel() } }
    if enabled {
      ForEach(projected.candidates) { candidate($0) }
      if !projected.candidates.isEmpty {
        Section { addCandidates }
      }
    }
  }

  @ViewBuilder private var controls: some View {
    if review.busy {
      ProgressView("解析中")
      Button("解析を中止", role: .cancel) { review.cancel() }
    } else {
      Button("モデルを解析") { review.analyze(file, $profile) }.disabled(profile.model != file.id)
    }
    if !review.message.isEmpty { Text(review.message).font(.callout) }
    if !projected.candidates.isEmpty {
      if stale {
        Label("割り当てが変わりました。もう一度解析してください。", systemImage: "exclamationmark.triangle")
      }
      if !stale && !projected.candidates.contains(where: { $0.decision == .confirmed }) {
        Text("追加する候補の「判定」で「採用」を選んでください。").font(.caption)
      }
      addCandidates
      if profile.expression.preset == .legacy {
        Text("旧バージョンの動きを保つ「互換」プリセットでは、追加した割り当ては反映されません。").font(.caption)
      }
    }
    if !projected.added.isEmpty {
      Button("直前の追加を下書きから取り消す") {
        review.record.undo(in: &profile, model: file.id)
      }.disabled(profile.model != file.id)
    }
    if review.record != RigRecord() {
      Button("このモデルの解析データを削除", role: .destructive) { confirmingDelete = true }
        .confirmationDialog("この端末から、このモデルの割り当て候補と判定を削除しますか？", isPresented: $confirmingDelete, titleVisibility: .visible) {
          Button("解析データを削除", role: .destructive) { delete() }
        }
    }
  }

  private var addCandidates: some View {
    Button("採用した候補を下書きに追加") {
      if review.record.apply(to: &profile, model: file.id) {
        review.record.save(file, .standard)
        review.message = ""
      } else {
        review.message = "追加できる候補がありません。もう一度解析してください。"
      }
    }
    .disabled(stale || !projected.candidates.contains { $0.decision == .confirmed })
  }

  private func delete() {
    review.cancel()
    review.message = ""
    RigRecord.delete(file, .standard)
    review.record = RigRecord()
  }

  private func edit<T>(_ c: RigCandidate, _ path: WritableKeyPath<RigCandidate, T>) -> Binding<T> {
    Binding(
      get: { (review.record.candidates.first { $0.id == c.id } ?? c)[keyPath: path] },
      set: { value in
        guard let i = review.record.candidates.firstIndex(where: { $0.id == c.id }) else { return }
        review.record.candidates[i][keyPath: path] = value
        review.record.save(file, .standard)
      })
  }

  private func candidate(_ c: RigCandidate) -> some View {
    let input = ExpressionChannel.dictionary[c.input]?.name ?? c.input
    return Section("\(c.name)（\(c.output)）") {
      LabeledContent("現在", value: "割り当てなし")
      LabeledContent("追加する入力", value: input)
      LabeledContent("確信度", value: "\(Int((c.confidence * 100).rounded()))%")
      if let r = c.rule, let low = r.minimum, let high = r.maximum {
        LabeledContent(
          "出力範囲", value: String(format: "%.2f 〜 %.2f（初期値 %.2f）", low, high, c.base))
      }
      if c.lowChanges == false && c.highChanges == false {
        Text("このパラメータによる見た目の変化は確認できませんでした。").font(.caption).foregroundStyle(.secondary)
      }
      if c.input == "face.cheek" {
        Text("赤面の演出用パラメータの可能性があります。").font(.caption).foregroundStyle(.secondary)
      }
      Toggle("反転", isOn: edit(c, \.inverted))
      AdjustmentRow("感度", edit(c, \.gain), 0.5...2)
      AdjustmentRow("動きの強さ", edit(c, \.strength), 0...1)
      Picker(
        "判定",
        selection: Binding(
          get: { c.decision },
          set: {
            review.record.decide(c.output, $0)
            review.record.save(file, .standard)
          })
      ) {
        ForEach(RigDecision.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
      }
      .accessibilityHint("\(c.name)の候補を採用するか、却下するか、今後も無効にするかを選びます")
    }
  }
}
