import AVFoundation
import SwiftUI
import VisionKit

struct ServerQRScanner: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (PairingLink) -> Void
    @State private var ready = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Group {
                if ready {
                    ScannerCamera { value in
                        guard let link = PairingLink(qrCode: value) else {
                            message = "Scan a pairing QR code from your Operator server’s Add device dialog."
                            ready = false
                            return
                        }
                        onScan(link)
                        dismiss()
                    } onError: { error in
                        message = error
                        ready = false
                    }
                    .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView("Scan Operator QR code", systemImage: "qrcode.viewfinder", description: Text(message ?? "Opening camera…"))
                }
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .task {
            guard DataScannerViewController.isSupported else {
                message = "QR scanning needs an iPhone camera. You can also scan with the Camera app or enter the server address."
                return
            }
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted, DataScannerViewController.isAvailable else {
                message = "Allow camera access for Operator in iPhone Settings to scan a QR code."
                return
            }
            ready = true
        }
    }
}

private struct ScannerCamera: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerHost {
        ScannerHost(onScan: onScan, onError: onError)
    }
    func updateUIViewController(_ controller: ScannerHost, context: Context) {}

    final class ScannerHost: UIViewController, DataScannerViewControllerDelegate {
        private let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], recognizesMultipleItems: false, isGuidanceEnabled: true, isHighlightingEnabled: true)
        private let onScan: (String) -> Void
        private let onError: (String) -> Void
        private var handled = false

        init(onScan: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onScan = onScan
            self.onError = onError
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidLoad() {
            super.viewDidLoad()
            scanner.delegate = self
            addChild(scanner)
            view.addSubview(scanner.view)
            scanner.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scanner.view.topAnchor.constraint(equalTo: view.topAnchor),
                scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            scanner.didMove(toParent: self)
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            do { try scanner.startScanning() }
            catch { onError("The camera could not start. Try again or scan with the Camera app.") }
        }
        override func viewWillDisappear(_ animated: Bool) {
            scanner.stopScanning()
            super.viewWillDisappear(animated)
        }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !handled else { return }
            for case let .barcode(code) in addedItems {
                if let value = code.payloadStringValue {
                    handled = true
                    scanner.stopScanning()
                    onScan(value)
                    return
                }
            }
        }
        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            onError("The camera is unavailable. Try again or scan with the Camera app.")
        }
    }
}
