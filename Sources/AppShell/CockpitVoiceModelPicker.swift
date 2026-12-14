import CockpitInboxFeature
import SwiftUI
import VoiceConversationAdapter

/// Which OpenAI live model the voice conversation uses: the models the stored key offered at its
/// last refresh, the default and the current choice. It changes only between conversations.
struct CockpitVoiceModelPicker: View {
    let conversationActive: Bool
    @AppStorage(OpenAILiveModelCatalog.selectionKey) private var model = OpenAILiveModelCatalog.defaultModel
    @State private var offered: [String] = []

    var body: some View {
        Picker(String(localized: "Sprachmodell", bundle: .main), selection: $model) {
            ForEach(models, id: \.self) { Text(verbatim: $0).tag($0) }
        }
        .fixedSize()
        .disabled(conversationActive)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { offered = OpenAILiveModelCatalog.cached() }
    }

    private var models: [String] {
        Array(Set(offered + [OpenAILiveModelCatalog.defaultModel, model]).subtracting([""])).sorted()
    }
}
