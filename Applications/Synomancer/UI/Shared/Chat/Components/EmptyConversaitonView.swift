//
//  EmptyConversaitonView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//


import SwiftUI

extension EnvironmentValues {
    @Entry var promptSession: UUID? = nil
}

struct EmptyConversaitonView: View, KeyboardReadable {
    @State private var prompts = Array(SamplePrompts.samples.shuffled().prefix(4))
    var sendPrompt: (String) -> ()
    var compact = false
    var model: LanguageModelSD? = nil
    var reading = false
    @Environment(\.promptSession) private var session
    @Environment(\.locale) private var locale
    @State private var completed: Request?

    private struct Request: Equatable {
        let session: UUID?
        let model: String?
        let language: String
        let reading: Bool
    }

    private var request: Request {
        Request(session: session, model: model?.isAvailable == true ? model?.name : nil,
                language: locale.identifier, reading: reading)
    }

    private func suggest(_ key: Request) async {
        guard key != completed, let model, key.model == model.name else { return }
        do {
            try await Task.sleep(for: .milliseconds(350))
            guard request == key else { return }
            // This background request must never inherit the conversation or reader context.
            let instruction = SamplePrompts.instruction(chinese: key.language.hasPrefix("zh"), reading: key.reading)
            let messages = [LocalChatMessage(role: "user", content: instruction)]
            let result: LocalChatResult
            switch model.provider {
            case .openai:
                let configuration = try OpenAIConfiguration.load(serviceID: model.openAIServiceID)
                result = try await OpenAIChatService.shared.generate(modelID: model.requestModelID,
                    messages: messages, configuration: configuration, temperature: 0.9,
                    outputLimit: 512, onUpdate: { _, _ in })
            case .kernstride:
                let cache = SpeechCacheAccess.configuration()
                result = try await LocalChatService.shared.generate(modelID: model.requestModelID,
                    messages: messages, cache: cache, temperature: 0.9, maxTokens: 384,
                    reusePromptCache: false, backgroundResearch: true, onUpdate: { _, _ in })
            case .gemini, .ollama:
                return
            }
            try Task.checkCancellation()
            guard request == key else { return }
            let generated = SamplePrompts.parse(AssistantMessageContent(result.text).answer)
            if !generated.isEmpty {
                let fallback = SamplePrompts.samples.shuffled().filter { !generated.contains($0) }
                prompts = Array((generated + fallback).prefix(4))
            }
            completed = key
        } catch {
            // Keep the four immediately usable cards offline or after cancellation.
            if !Task.isCancelled, request == key { completed = key }
        }
    }
#if os(iOS)
    @State var isKeyboardVisible = false
#endif
    
#if os(macOS)
    var columns = Array.init(repeating: GridItem(.flexible(), spacing: 15), count: 4)
#else
    var columns = [GridItem(.flexible()), GridItem(.flexible())]
#endif
    @State var visibleItems = Set<Int>()
    
    var body: some View {
        VStack {
            Spacer()
            
            VStack(spacing: 25) {
                Text("Synomancer")
                    .font(Font.system(size: compact ? 34 : 46, weight: .thin))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(hex: "4285f4"), Color(hex: "9b72cb"), Color(hex: "d96570"), Color(hex: "#d96570")],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                
                Text("How can I help you today?")
                    .font(.title2)
                    .fontWeight(.light)
                #if !os(visionOS)
                    .foregroundStyle(Color(.systemGray))
                #endif
                
                LazyVGrid(columns: compact ? [GridItem(.adaptive(minimum: 140), spacing: 10)] : columns,
                          alignment: .leading, spacing: 10) {
                    ForEach(0..<prompts.prefix(4).count, id: \.self) { index in
                        Button(action: {
                            withAnimation {
                                sendPrompt(prompts[index].prompt)
                            }
                        }) {
                            VStack(alignment: .leading) {
                                Text(prompts[index].prompt)
                                    .font(.system(size: 15))
                                    .lineLimit(compact ? 3 : nil)
                                Spacer()
                                
                                HStack {
                                    Spacer()
                                    Image(systemName: prompts[index].type.icon)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(15)
                            .background(Color.gray5Custom)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            
                        }
                        .opacity(visibleItems.contains(index) ? 1 : 0)
                        .animation(.easeIn(duration: 0.3).delay(0.2 * Double(index)), value: visibleItems)
                        .transition(.slide)
                        .buttonStyle(.plain)
                    }
                }
                .onAppear {
                    for index in 0..<4 {
                        DispatchQueue.main.async {
                            visibleItems.insert(index)
                        }
                    }
                }
                .frame(maxWidth: 700)
                .padding()
                .transition(AnyTransition(.opacity).combined(with: .slide))
#if os(iOS)
                .showIf(!isKeyboardVisible)
#endif
            }
            Spacer()
        }
        .task(id: request) { [request] in await suggest(request) }
#if os(iOS)
        .onReceive(keyboardPublisher) { newIsKeyboardVisible in
            DispatchQueue.main.async {
                withAnimation {
                    isKeyboardVisible = newIsKeyboardVisible
                }
            }
        }
#endif
        
    }
}

#Preview(traits: .fixedLayout(width: 1000, height: 1000)) {
    EmptyConversaitonView(sendPrompt: {_ in})
}
