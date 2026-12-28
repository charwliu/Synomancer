import SwiftUI

@main struct Host: App {
    var body: some SwiftUI.Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil {
                SwiftUI.Color.black.ignoresSafeArea()
                    .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
                    .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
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
    @Environment(\.scenePhase) private var scenePhase
    let review: BookReview
    @State private var book = "English"
    @State private var scroll = false
    @State private var page = 0
    @State private var mode = "Metal"
    @State private var controls = true
    @State private var image: UIImage?
    @State private var failed = false
    @State private var continuous = true
    @State private var systemRate: LiveProse.Sample?
    @State private var metalRate: LiveProse.Sample?
    @State private var measuringMetal = false
    @State private var runID = UUID()
    private var live: Bool { matched && continuous && (mode == "System" || mode == "Metal") }
    private var matched: Bool { review.frames.first?.id.contains("-phase-") == true }
    private var count: Int { matched ? 2 : (scroll ? 4 : 3) }
    private var id: String { "\(book)-\(matched ? "phase" : (scroll ? "scroll" : "turn"))-\(page)" }

    var body: some View {
        ZStack {
            SwiftUI.Color.black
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
                            Text("4 × 4").tag(1)
                        }.frame(width: 150)
                    } else {
                        Picker("布局", selection: $scroll) {
                            Text("单页").tag(false)
                            Text("滚动采样").tag(true)
                        }.frame(width: 180)
                    }
                    Picker("绘制", selection: $mode) {
                        Text(matched ? "HB Core Graphics" : "System").tag("System")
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
                        if mode == "System" || mode == "Metal" {
                            Button(continuous ? "暂停连续绘制" : "开始连续绘制") { continuous.toggle() }
                                .buttonStyle(.bordered)
                            if live {
                                HStack(spacing: 32) {
                                    rate("HB + Core Graphics", systemRate, active: !measuringMetal)
                                    rate("HB + Metal", metalRate, active: measuringMetal)
                                }.monospacedDigit()
                                Text("两条路径轮流绘制 · 蓝色表示正在计时 · 顶部选择预览画面").font(.caption)
                            }
                        } else {
                            Text("差异图对比同一 HB 排版的系统绘制和 Metal 绘制").font(.callout)
                        }
                    } else {
                        HStack(spacing: 22) {
                            Button("上一个", systemImage: "chevron.left") { move(-1) }.disabled(page == 0)
                            Text(scroll ? String(format: "滚动 %.2f pt", Double(page) * 370.25) : "章节第 \(page + 1) 页")
                            Text("\(page + 1) / \(count)")
                            Button("下一个", systemImage: "chevron.right") { move(1) }.disabled(page == count - 1)
                        }.buttonStyle(.bordered)
                    }
                    if !live, let frame = review.frames.first(where: { $0.id == id }) { stats(frame) }
                    Text("轻触隐藏或显示面板 · 滑动切换位置").font(.caption).foregroundStyle(.secondary)
                }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22)).padding(.bottom, 16)
            }
        }
        .onChange(of: scroll) { page = 0 }
        .task(id: id + mode + String(live) + String(scenePhase == .active)) {
            let token = UUID()
            runID = token
            guard scenePhase == .active else { return }
            if live {
                systemRate = nil
                metalRate = nil
                measuringMetal = false
                failed = false
                image = nil
                do {
                    try await LiveProse.run(book: book, quantize: page == 1, previewMetal: mode == "Metal") { frame in
                        guard runID == token else { return }
                        image = UIImage(cgImage: frame)
                    } report: { sample in
                        guard runID == token else { return }
                        if sample.metal { metalRate = sample } else { systemRate = sample }
                        measuringMetal = !sample.metal
                    }
                } catch {
                    guard !Task.isCancelled, runID == token else { return }
                    print("LiveProse failed: \(error)")
                    image = nil
                    failed = true
                }
                return
            }
            image = nil
            failed = false
            let path = review.file(id, mode).path
            let loaded = await Task.detached { UIImage(contentsOfFile: path)?.preparingForDisplay() }.value
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    private func rate(_ title: String, _ sample: LiveProse.Sample?, active: Bool) -> some View {
        VStack {
            Text(title).font(.headline)
            Text(sample.map { String(format: "%.1f FPS", $0.fps) } ?? "— FPS").font(.title2.bold())
            Text(sample.map { String(format: "%d 帧 / %.3f 秒", $0.frames, $0.elapsed) } ?? "等待采样").font(.caption)
        }.foregroundStyle(active ? SwiftUI.Color.blue : SwiftUI.Color.primary).frame(width: 205)
    }

    private func move(_ step: Int) { page = min(count - 1, max(0, page + step)) }

    private func stats(_ f: BookReview.Frame) -> some View {
        let total = f.hits + f.misses
        let hits = total == 0 ? "—" : String(format: "%.1f%%", 100 * Double(f.hits) / Double(total))
        return VStack(spacing: 5) {
            Text(String(format: "采集耗时   System %.2f ms    Metal %.2f ms",
                        f.system, f.metal)).bold()
            Text(String(format: "准备 %.2f   GPU %.2f   等待 %.2f   读回 %.2f ms    图集命中 %@   提交 %d",
                        f.prepare, f.gpu, f.wait, f.readback, hits, f.submissions))
            Text(String(format: "像素平均误差 %.5f    超差 %.5f%%", f.mean, f.outliers))
            if mode == "Diff" { Text("黑色相同 · 黄色为最大通道差 ×8 · 红色为差值超过 32") }
        }.font(.callout).monospacedDigit()
    }
}
