import SwiftUI
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let form = ShareForm(context: extensionContext)
        let host = UIHostingController(rootView: form)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private struct ShareForm: View {
    let context: NSExtensionContext?
    @State private var text = ""
    @State private var note = ""
    @State private var ready = false
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                if ready {
                    Section("Preview") {
                        Text(text).textSelection(.enabled)
                    }
                    if SharedDraft.link(text) != nil {
                        Section {
                            TextField("Why save this link?", text: $note, axis: .vertical)
                                .lineLimit(2...6)
                        } footer: {
                            Text(SharedDraft.warning)
                        }
                    }
                    Section {
                        Text("Open PortOS within 24 hours to choose an instance and send this draft to Brain. Saving here keeps it on this device.")
                    }
                } else if message == nil {
                    ProgressView("Loading selection…")
                }
                if let message { Text(message).foregroundStyle(.red) }
            }
            .navigationTitle("Share to PortOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { context?.cancelRequest(withError: CocoaError(.userCancelled)) }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save draft") { Task { await save() } }.disabled(!ready || saving)
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let inputs = context?.inputItems as? [NSExtensionItem] ?? []
            let attachments = inputs.flatMap { $0.attachments ?? [] }
            guard attachments.count <= 1, inputs.count == 1 else { throw ShareError.url }
            let value: String
            if let provider = attachments.first, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
                guard let url = item as? URL, SharedDraft.link(url.absoluteString) != nil else { throw ShareError.url }
                value = url.absoluteString
            } else if let provider = attachments.first, provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
                guard let selection = item as? String else { throw ShareError.text }
                value = selection
            } else if attachments.isEmpty, let selection = inputs.first?.attributedContentText?.string {
                value = selection
            } else { throw ShareError.url }
            text = try SharedDraft(text: value).text
            ready = true
        } catch { message = error.localizedDescription }
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        do {
            let draft = try SharedDraft(text: text, note: note)
            try await SharedDraftStore.live.save(draft)
            context?.completeRequest(returningItems: nil)
        } catch {
            saving = false
            message = error.localizedDescription
        }
    }
}
