import SwiftUI

@main struct Host: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil {
                Color.black.ignoresSafeArea()
            } else if let review = try? BookReview.load(), !review.frames.isEmpty {
                Viewer(review: review).statusBarHidden().persistentSystemOverlays(.hidden)
            } else {
                ContentUnavailableView("暂无书页", systemImage: "book",
                    description: Text("请先运行 testCaptureMatchedProse 或 testCaptureBookReview，再打开 FixedPageQA。"))
            }
        }
    }
}

private struct Viewer: View {
    let review: BookReview
    @State private var book = "English"
    @State private var scroll = false
    @State private var page = 0
    @State private var mode = "Metal"
    @State private var controls = true
    @State private var image: UIImage?
    @State private var failed = false
    private var matched: Bool { review.frames.first?.id.contains("-phase-") == true }
    private var count: Int { matched ? 2 : (scroll ? 4 : 3) }
    private var id: String { "\(book)-\(matched ? "phase" : (scroll ? "scroll" : "turn"))-\(page)" }

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if failed {
                Text("书页读取失败").foregroundStyle(.white)
            } else {
                ProgressView().tint(.white)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { controls.toggle() }
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            let delta = drag.translation
            let distance = abs(delta.width) > abs(delta.height) ? delta.width : delta.height
            move(distance < 0 ? 1 : -1)
        })
        .overlay(alignment: .top) {
            if controls {
                HStack(spacing: 16) {
                    Picker("书籍", selection: $book) {
                        Text("Effortless English").tag("English")
                        Text("财务自由之路").tag("Chinese")
                    }.frame(width: 300)
                    if matched {
                        Picker("相位", selection: $page) {
                            Text("精确").tag(0)
                            Text("4 × 1").tag(1)
                        }.frame(width: 150)
                    } else {
                        Picker("布局", selection: $scroll) {
                            Text("单页").tag(false)
                            Text("滚动采样").tag(true)
                        }.frame(width: 180)
                    }
                    Picker("绘制", selection: $mode) {
                        Text(matched ? "CT 系统" : "System").tag("System")
                        if matched { Text("HB 基准").tag("Reference") }
                        Text(matched ? "HB Metal" : "Metal").tag("Metal")
                        Text("差异图").tag("Diff")
                    }.frame(width: matched ? 360 : 260)
                }.pickerStyle(.segmented).padding(10).background(.regularMaterial, in: Capsule()).padding(.top, 14)
            }
        }
        .overlay(alignment: .bottom) {
            if controls {
                VStack(spacing: 8) {
                    if matched {
                        Text("冷启动 · 差异图对比同一 HB 排版的系统绘制和 Metal 绘制").font(.callout)
                    } else {
                        HStack(spacing: 22) {
                            Button("上一个", systemImage: "chevron.left") { move(-1) }.disabled(page == 0)
                            Text(scroll ? String(format: "滚动 %.2f pt", Double(page) * 370.25) : "章节第 \(page + 1) 页")
                            Text("\(page + 1) / \(count)")
                            Button("下一个", systemImage: "chevron.right") { move(1) }.disabled(page == count - 1)
                        }.buttonStyle(.bordered)
                    }
                    if let frame = review.frames.first(where: { $0.id == id }) { stats(frame) }
                    Text("轻触隐藏或显示面板 · 滑动切换位置").font(.caption).foregroundStyle(.secondary)
                }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22)).padding(.bottom, 16)
            }
        }
        .onChange(of: scroll) { page = 0 }
        .task(id: id + mode) {
            image = nil
            failed = false
            let path = review.file(id, mode).path
            let loaded = await Task.detached { UIImage(contentsOfFile: path)?.preparingForDisplay() }.value
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    private func move(_ step: Int) { page = min(count - 1, max(0, page + step)) }

    private func stats(_ f: BookReview.Frame) -> some View {
        let total = f.hits + f.misses
        let hits = total == 0 ? "—" : String(format: "%.1f%%", 100 * Double(f.hits) / Double(total))
        return VStack(spacing: 5) {
            Text(String(format: "渲染 FPS   System %.1f (%.2f ms)    Metal %.1f (%.2f ms)",
                        1000 / f.system, f.system, 1000 / f.metal, f.metal)).bold()
            Text(String(format: "准备 %.2f   GPU %.2f   等待 %.2f   读回 %.2f ms    图集命中 %@   提交 %d",
                        f.prepare, f.gpu, f.wait, f.readback, hits, f.submissions))
            Text(String(format: "像素平均误差 %.5f    超差 %.5f%%", f.mean, f.outliers))
            if mode == "Diff" { Text("黑色相同 · 黄色为最大通道差 ×8 · 红色为差值超过 32") }
        }.font(.callout).monospacedDigit()
    }
}
