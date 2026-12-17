import SwiftUI

/// The block-level entry point used by the chat transcript.
///
/// - Blocks written by the pre-port `ask_user` handler carry the legacy
///   `{"type":"question_card", …}` payload in `content`; they keep rendering
///   through the existing `QuestionCardView` so old history stays readable.
/// - Everything written by the official `user_ask` port (and any legacy
///   `ask_user` call answered from now on) renders through the official
///   `UserAskCardView` (pending / resolved live / resolved stored / not sent).
struct UserAskBlockCardView: View {
    @ObservedObject var block: AssistantBlock

    var body: some View {
        if UserAskCardModel.isLegacyPayload(block.content) {
            QuestionCardView(block: block)
        } else {
            UserAskCardView(block: block)
        }
    }
}
