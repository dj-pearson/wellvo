import SwiftUI

/// "Check on them now" got to nobody: say so, and offer a call.
private struct UnreachedPromptAlert: ViewModifier {
    @Binding var prompt: UnreachedPrompt?
    /// Set when this device could not start a phone call (an iPad, for example).
    @State private var callFailed = false

    func body(content: Content) -> some View {
        content
            .alert(
                prompt?.title ?? "",
                isPresented: Binding(
                    get: { prompt != nil },
                    set: { if !$0 { prompt = nil } }
                ),
                presenting: prompt
            ) { shown in
                if let url = shown.callURL {
                    Button(String(localized: "Call \(shown.name)", comment: "Button that phones the person who was not reached")) {
                        UIApplication.shared.open(url) { success in
                            callFailed = !success
                        }
                    }
                }
                Button("OK", role: .cancel) {}
            } message: { shown in
                Text(shown.message)
            }
            .alert(
                String(localized: "This device can't make phone calls. Please use a phone.", comment: "Shown when a call could not be started"),
                isPresented: $callFailed
            ) {
                Button("OK", role: .cancel) {}
            }
    }
}

extension View {
    func unreachedPromptAlert(_ prompt: Binding<UnreachedPrompt?>) -> some View {
        modifier(UnreachedPromptAlert(prompt: prompt))
    }
}
