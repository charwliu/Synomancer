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
        Menu {
            ForEach(modelsList, id: \.self) { model in
                Button(action: {
                    withAnimation(.easeOut) {
                        onSelectModel(model)
                    }
                }) {
                    Text(model.displayName)
                        .font(.body)
                        .tag(model.name)
                }
            }
        } label: {
            HStack(alignment: .center) {
                if let selectedModel = selectedModel {
                    HStack(alignment: .bottom, spacing: 5) {
                        
                        #if os(macOS) || os(visionOS)
                        Text(compact && selectedModel.provider == .kernstride
                             ? (selectedModel.displayName.split(separator: "/").last.map(String.init) ?? selectedModel.displayName)
                             : selectedModel.displayName)
                            .font(compact ? .callout : .body)
                            .lineLimit(compact ? 1 : nil)
                            .help(selectedModel.displayName)
                        #elseif os(iOS)
                        Text(selectedModel.prettyName )
                            .font(.body)
                            .foregroundColor(Color.labelCustom)
                        
                        Text(selectedModel.prettyVersion)
                            .font(.subheadline)
                            .foregroundColor(Color.gray3Custom)
                        #endif
                    }
                } else if compact {
                    Text("Choose a Model").font(.callout).lineLimit(1)
                }
                
                Image(systemName: "chevron.down")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 10)
                    .foregroundColor(Color.labelCustom)
                    .showIf(showChevron)
            }
        }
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
