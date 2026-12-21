#if os(iOS)
import PDFKit
import VisionKit

/// Presents Apple's native document scanner (`VNDocumentCameraViewController`) and uploads a PDF to a Seafile library.
struct DocumentScannerSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showCamera = false
    @State private var scannedPDF: Data?
    @State private var fileName = "Scan \(DateFormatter.scanTimestamp.string(from: Date())).pdf"
    @State private var selectedAccount: AccountConfig?
    @State private var libraries: [Library] = []
    @State private var selectedLibrary: Library?
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                if let pdf = scannedPDF {
                    Section("Scanned Document") {
                        TextField("File name", text: $fileName)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(pdf.count), countStyle: .file))
                            .font(.caption)
                            .secondaryText()
                        Button("Rescan") { showCamera = true }
                    }
                    Section("Destination") {
                        Picker("Account", selection: Binding(
                            get: { selectedAccount?.id ?? "" },
                            set: { id in
                                selectedAccount = model.accounts.first { $0.id == id }
                                Task { await loadLibraries() }
                            }
                        )) {
                            ForEach(model.accounts.filter { !model.isSignedOut($0) }) { a in
                                Text(a.displayName).tag(a.id)
                            }
                        }
                        if libraries.isEmpty {
                            Text("No writable libraries available.").secondaryText()
                        } else {
                            Picker("Library", selection: Binding(
                                get: { selectedLibrary?.id.value ?? "" },
                                set: { id in selectedLibrary = libraries.first { $0.id.value == id } }
                            )) {
                                ForEach(libraries, id: \.id.value) { lib in
                                    Text(lib.name).tag(lib.id.value)
                                }
                            }
                        }
                    }
                } else {
                    Section {
                        VStack(spacing: 14) {
                            StatusIconBadge(symbol: "doc.viewfinder", tint: .active, size: 52)
                            Text("Scan to Seafile").font(.headline)
                            Text("Capture one or more pages as a crisp PDF and save straight to any library.")
                                .font(.callout)
                                .secondaryText()
                                .multilineTextAlignment(.center)
                            Button {
                                showCamera = true
                            } label: {
                                Label("Start Scanning", systemImage: "camera")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!VNDocumentCameraViewController.isSupported)
                            if !VNDocumentCameraViewController.isSupported {
                                Text("Document scanning requires a camera on a physical iPhone or iPad.")
                                    .font(.caption)
                                    .secondaryText()
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                }
                if let msg = message {
                    Section {
                        Text(msg).font(.callout)
                    }
                }
            }
            .navigationTitle("Scan Document")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if scannedPDF != nil, let account = selectedAccount, let lib = selectedLibrary {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            Task { await upload(account: account, library: lib) }
                        }
                        .disabled(saving || fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                DocumentCameraRepresentable { data in
                    scannedPDF = data
                    showCamera = false
                } onCancel: {
                    showCamera = false
                }
                .ignoresSafeArea()
            }
            .task {
                selectedAccount = model.accounts.first { !model.isSignedOut($0) }
                await loadLibraries()
            }
        }
    }

    private func loadLibraries() async {
        guard let account = selectedAccount else { libraries = []; selectedLibrary = nil; return }
        libraries = await model.libraries(for: account, writableOnly: true)
        selectedLibrary = libraries.first
    }

    private func upload(account: AccountConfig, library: Library) async {
        guard let data = scannedPDF else { return }
        saving = true
        defer { saving = false }
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.lowercased().hasSuffix(".pdf") ? trimmed : trimmed + ".pdf"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        do {
            try data.write(to: tempURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            guard let client = model.client(for: account.id) else {
                message = "Please sign in again."
                return
            }
            let src = try FileSource(url: tempURL)
            _ = try await client.upload(library.id, parentDir: "/", name: finalName, source: src, precondition: .mustNotExist)
            model.post(.refreshLibraries, to: account)
            dismiss()
        } catch {
            message = "Upload failed: \(Redact.code(error))"
        }
    }
}

private struct DocumentCameraRepresentable: UIViewControllerRepresentable {
    let onScan: (Data) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onScan: (Data) -> Void
        let onCancel: () -> Void
        init(onScan: @escaping (Data) -> Void, onCancel: @escaping () -> Void) {
            self.onScan = onScan; self.onCancel = onCancel
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let pdf = PDFDocument()
            for i in 0..<scan.pageCount {
                if let page = PDFPage(image: scan.imageOfPage(at: i)) {
                    pdf.insert(page, at: i)
                }
            }
            if let data = pdf.dataRepresentation() {
                onScan(data)
            } else {
                onCancel()
            }
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onCancel()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: any Error) {
            onCancel()
        }
    }
}

private extension DateFormatter {
    static let scanTimestamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm"
        return f
    }()
}
#endif
