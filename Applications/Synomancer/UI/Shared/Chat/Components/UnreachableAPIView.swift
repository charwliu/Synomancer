//
//  UnreachableAPIView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//

import SwiftUI

struct UnreachableAPIView: View {
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #else
    @State private var showSettings = false
    #endif
    
    var body: some View {
        HStack {
            VStack {
                Text("No chat model is available. Choose HF_HOME for KernStride or configure OpenAI in Settings.")
                    .lineLimit(nil)
                    .minimumScaleFactor(0.5)
                    .fontWeight(.medium)
                    .font(.system(size: 14))
            }
            
            Spacer()
            
            Image(systemName: "externaldrive")
                .padding(.horizontal)
            
            Button {
                #if os(macOS)
                openSettings()
                #else
                showSettings = true
                #endif
            } label: {
                Text("Settings")
                    .foregroundStyle(Color.white)
                    .fontWeight(.semibold)
            }
            .padding(8)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .buttonStyle(GrowingButton())
        }
        .padding()
        .background(Color(.pink).opacity(0.2))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding()
        #if !os(macOS)
        .sheet(isPresented: $showSettings) { Settings() }
        #endif
    }
}

#Preview {
    UnreachableAPIView()
}
