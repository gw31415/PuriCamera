import SwiftUI
import ImageIO
#if os(iOS)
import PhotosUI
#endif

struct BackgroundCrop {
  var zoom: CGFloat = 1
  var x: CGFloat = 0.5
  var y: CGFloat = 0.5

  func rect(_ image: CGImage, width: CGFloat) -> CGRect {
    let height = width * 9 / 16
    let scale = max(width / CGFloat(image.width), height / CGFloat(image.height)) * zoom
    let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
    return CGRect(x: (width - w) * x, y: (height - h) * y, width: w, height: h)
  }

  func moved(_ translation: CGSize, image: CGImage, width: CGFloat) -> Self {
    let frame = rect(image, width: width)
    var next = self
    if frame.width > width + 0.01 { next.x = min(1, max(0, x - translation.width / (frame.width - width))) }
    if frame.height > width * 9 / 16 + 0.01 {
      next.y = min(1, max(0, y - translation.height / (frame.height - width * 9 / 16)))
    }
    return next
  }
}

struct CropSource: Identifiable {
  let id = UUID()
  let model: String
  let image: CGImage
  var replacing: String?
}

private struct CropEditor: View {
  let source: CropSource
  @Environment(\.dismiss) var dismiss
  @State private var crop = BackgroundCrop()
  @SwiftUI.GestureState private var drag = CGSize.zero
  @State private var saving = false
  @State private var error = ""

  var body: some View {
    VStack(spacing: 16) {
      HStack {
        Button("キャンセル") { dismiss() }
        Spacer()
        Text("切り抜き").font(.headline)
        Spacer()
        Button("保存") {
          saving = true
          let edit = crop
          let input = source
          Task {
            do {
              let result = try await Task.detached(priority: .userInitiated) {
                try CameraBackground.prepare(input.image, crop: edit)
              }.value
              Studio.shared.editBackdrops(input.model) { set, store in
                if let old = input.replacing, !set.images.contains(old) {
                  throw Failure("背景画像が変更されました。もう一度選択してください")
                }
                set.select(try store.save(result), replacing: input.replacing)
              }
              dismiss()
            } catch { self.error = error.localizedDescription; saving = false }
          }
        }.buttonStyle(.borderedProminent)
      }
      ScrollView {
        VStack(spacing: 16) {
          Color.black.aspectRatio(16 / 9, contentMode: .fit).overlay {
            GeometryReader { proxy in
              let width = proxy.size.width
              let frame = crop.moved(drag, image: source.image, width: width).rect(source.image, width: width)
              Image(decorative: source.image, scale: 1).resizable()
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .frame(width: width, height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                  .updating($drag) { value, state, _ in state = value.translation }
                  .onEnded { crop = crop.moved($0.translation, image: source.image, width: width) })
            }
          }.clipped().clipShape(.rect(cornerRadius: 10))
          Text("画像をドラッグして、配信に映す範囲を調整します。").font(.callout).foregroundStyle(.secondary)
          HStack {
            Image(systemName: "minus.magnifyingglass")
            Slider(value: $crop.zoom, in: 1...5).accessibilityLabel("拡大率")
            Image(systemName: "plus.magnifyingglass")
            Button("リセット") { crop = BackgroundCrop() }
          }
          if !error.isEmpty { Text(error).foregroundStyle(.red) }
        }
      }
    }.padding().disabled(saving).interactiveDismissDisabled(saving)
    #if os(macOS)
    .frame(width: 540, height: 470)
    #endif
  }
}

private struct BackdropThumb: View {
  let id: String?
  let selected: Bool
  let update: Int
  @State private var thumb: CGImage?
  var body: some View {
    Color(red: 0.12, green: 0.18, blue: 0.26).aspectRatio(16 / 9, contentMode: .fit)
      .overlay {
        if let thumb { Image(decorative: thumb, scale: 1).resizable() }
        else if id == nil { Text("背景なし").font(.caption).foregroundStyle(.white) }
        else { Image(systemName: "icloud.and.arrow.down").foregroundStyle(.white) }
      }.clipShape(.rect(cornerRadius: 8))
      .overlay(alignment: .bottomTrailing) {
        if selected {
          Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.accentColor).padding(5)
        }
      }.overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: selected ? 3 : 0) }
      .task(id: update) {
        guard thumb == nil, let id, BackdropStore.validID(id) else { return }
        thumb = await Task.detached(priority: .utility) {
          let url = BackdropStore.directory.appending(path: id + ".jpg")
          guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil as CGImage? }
          return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 360
          ] as CFDictionary)
        }.value
      }
  }
}

struct BackgroundButton: View {
  @ObservedObject private var studio = Studio.shared
  var floating = false
  var body: some View {
    Button {
      #if os(macOS)
      if floating { WorkspaceWindow.shared.open(.settings) }
      #endif
      studio.showingBackgrounds = true
    } label: {
      if floating {
        Label("背景画像", systemImage: "photo.on.rectangle")
        #if os(iOS)
          .frame(width: 44, height: 44)
        #endif
      } else {
        HStack {
          Label("背景画像", systemImage: "photo.on.rectangle")
          Spacer()
          Text("\(studio.galleries[studio.selection.model]?.images.count ?? 0)枚").foregroundStyle(.secondary)
          if let image = studio.background {
            Image(decorative: image, scale: 1).resizable().frame(width: 64, height: 36)
              .clipShape(.rect(cornerRadius: 5))
          }
          Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }
    }.help("背景画像").disabled(studio.selected == nil)
  }
}

struct BackgroundGallery: View {
  @ObservedObject private var studio = Studio.shared
  @Environment(\.dismiss) private var dismiss
  @State private var picking = false
  @State private var reference = false
  @State private var removing: String?
  @State private var target = ""
  #if os(iOS)
  @State private var photo: PhotosPickerItem?
  #endif
  private var model: String { studio.selection.model }
  private var set: BackdropSet { studio.galleries[model] ?? BackdropSet() }
  private var others: [ModelFile] {
    studio.models.filter { $0.id != model && studio.galleries[$0.id]?.images.isEmpty == false }
  }
  private func tiles(_ ids: [String], own: Bool) -> some View {
    let current = model
    return LazyVGrid(columns: [GridItem(.adaptive(minimum: 126), spacing: 10)], spacing: 10) {
      if own {
        Button {
          studio.editBackdrops(current) { set, _ in set.select(nil) }
        } label: { BackdropThumb(id: nil, selected: set.selected == nil, update: 0) }
      }
      ForEach(ids, id: \.self) { id in
        Button {
          studio.editBackdrops(current) { set, store in
            guard store.load(id) != nil else { throw Failure("背景画像の同期が終わってから選択してください") }
            set.select(id)
          }
          reference = false
        } label: {
          BackdropThumb(id: id, selected: own ? set.selected == id : set.images.contains(id), update: studio.galleryUpdate)
        }.accessibilityLabel("背景画像 \((ids.firstIndex(of: id) ?? 0) + 1)")
          .accessibilityAddTraits(set.selected == id ? .isSelected : [])
      }
    }.buttonStyle(.plain)
  }
  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text("背景画像").font(.title2.bold())
        Spacer()
        Button("閉じる") { dismiss() }
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text(studio.selected?.name ?? "配信モデル").font(.headline)
          tiles(set.images, own: true)
          if let id = set.selected {
            HStack {
              Button("切り抜き", systemImage: "crop") {
                if let image = studio.background {
                  studio.droppedBackground = CropSource(model: model, image: image, replacing: id)
                }
              }.disabled(studio.background == nil)
              Spacer()
              Button("削除", systemImage: "trash", role: .destructive) { removing = id }
            }
          }
          Divider()
          Text("このモデルに追加").font(.headline)
          #if os(iOS)
          PhotosPicker(selection: $photo, matching: .images) {
            Label("写真から選択", systemImage: "photo")
          }.onChange(of: photo) { _, item in
            guard let item else { return }
            let destination = model
            Task {
              defer { photo = nil }
              do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                  throw Failure("写真を読み込めませんでした")
                }
                studio.setBackground(data: data, model: destination)
              } catch { studio.issue = error.localizedDescription }
            }
          }
          #endif
          Button("ファイルから選択", systemImage: "folder") { target = model; picking = true }
          if !others.isEmpty {
            DisclosureGroup("ほかのモデルから追加", isExpanded: $reference) {
              ForEach(others) { file in
                Text(file.name).font(.subheadline.bold()).frame(maxWidth: .infinity, alignment: .leading)
                tiles(studio.galleries[file.id]?.images ?? [], own: false)
              }
            }
          }
          if studio.backgroundBusy { ProgressView() }
          Text("選んだ背景はモデルごとに記憶し、接続先のMacと同期します。ほかのモデルから追加した背景を編集・削除しても、元のモデルには影響しません。")
            .font(.caption).foregroundStyle(.secondary)
        }.buttonStyle(.borderless).disabled(studio.backgroundBusy)
      }
    }.padding()
    #if os(macOS)
    .frame(width: 520, height: 490)
    #endif
    .fileImporter(isPresented: $picking, allowedContentTypes: [.image]) { result in
      do { studio.setBackground(url: try result.get(), model: target) }
      catch { studio.issue = error.localizedDescription }
    }
    .sheet(item: $studio.droppedBackground) { CropEditor(source: $0) }
    .onChange(of: model) { removing = nil; reference = false }
    .confirmationDialog("このモデルから背景画像を削除しますか？",
      isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      titleVisibility: .visible, presenting: removing) { id in
        Button("削除", role: .destructive) { studio.editBackdrops(model) { set, _ in set.remove(id) } }
        Button("キャンセル", role: .cancel) {}
    }.modifier(StudioAlert())
  }
}

extension Studio {
  @MainActor func setBackground(url: URL? = nil, data: Data? = nil, model: String? = nil) {
    guard !backgroundBusy else { return }
    let target = model ?? selection.model
    backgroundBusy = true
    Task {
      defer { backgroundBusy = false }
      do {
        let image = try await Task.detached(priority: .userInitiated) {
          let access = url?.startAccessingSecurityScopedResource() == true
          defer { if access { url?.stopAccessingSecurityScopedResource() } }
          let bytes = try url.map { try Data(contentsOf: $0, options: .mappedIfSafe) } ?? data
          guard let bytes else { throw Failure("画像を読み込めませんでした") }
          return try CameraBackground.source(bytes)
        }.value
        guard target == selection.model else { throw Failure("モデルが変更されました。もう一度画像を選んでください") }
        #if os(macOS)
        if !showingBackgrounds { WorkspaceWindow.shared.open(.settings) }
        #endif
        showingBackgrounds = true
        droppedBackground = CropSource(model: target, image: image)
      } catch { issue = error.localizedDescription }
    }
  }
}
