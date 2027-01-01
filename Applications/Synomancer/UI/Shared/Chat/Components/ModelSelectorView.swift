//
//  ModelSelectorView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.

import SwiftUI

struct ModelSelectorView: View {
    var modelsList: [LanguageModelSD]
    var selectedModel: LanguageModelSD?
    var onSelectModel: @MainActor (_ model: LanguageModelSD?) -> ()
    var showChevron = true
    var compact = false

    var body: some View {
        let summary = selectedModel.map { model in
            compact && model.provider == .kernstride
                ? model.displayName.split(separator: "/").last.map(String.init) ?? model.displayName : model.displayName
        }
        ChatModelMenu(models: modelsList, title: { $0.displayName }, summary: summary,
                      compact: compact, showChevron: showChevron) { model in
            withAnimation(.easeOut) { onSelectModel(model) }
        }
        .help(selectedModel?.displayName ?? String(appLocalized: "Choose a Model"))
    }
}

#Preview {
    ModelSelectorView(
        modelsList: LanguageModelSD.sample,
        selectedModel: LanguageModelSD.sample[0],
        onSelectModel: {_ in},
        showChevron: false
    )
}
