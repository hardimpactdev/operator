import AppKit
import SwiftUI
import DesignKit
import OperatorCore

/// The sign-in pop-up (DESIGN "Pop-up windows", after Vault's `ChromeFillView`): a frosted window
/// that sizes to its content. Closing it cancels the sign-in.
@MainActor
final class SignInWindowController: NSObject, NSWindowDelegate {
    private unowned let account: ServerAccountModel
    private var window: NSWindow?

    init(account: ServerAccountModel) { self.account = account }

    func show() {
        if window == nil {
            let host = NSHostingView(rootView: SignInView(account: account))
            // The window takes the view's height, and follows it as the content changes.
            host.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
            // The view reaches under the transparent title bar; its own padding clears the close button.
            host.safeAreaRegions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.title = "Sign in to Operator"
            window.isRestorable = false
            window.isReleasedWhenClosed = false
            window.isMovableByWindowBackground = true
            window.delegate = self
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.contentView = host
            window.setContentSize(host.fittingSize)
            window.center()
            self.window = window
        }
        #if DEBUG
        if MacDemo.snapshotting { return }
        #endif
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        account.cancelSignIn()
        return false
    }
}

/// A centred header with the Operator mark, the code in one rounded group, an error under it, and
/// Cancel and Open browser at the foot.
struct SignInView: View {
    @Bindable var account: ServerAccountModel

    static let width: CGFloat = 420

    var body: some View {
        let signIn = account.signIn
        VStack(spacing: 0) {
            header(signIn)
            if signIn?.error == nil { content(signIn).padding(.top, 20) }
            if let error = signIn?.error {
                Text(verbatim: error).font(.kitDetail).foregroundStyle(.red)
                    .multilineTextAlignment(.center).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            footer(signIn).padding(.top, 20)
        }
        .padding(.horizontal, 24)
        .padding(.top, 32)
        .padding(.bottom, 20)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .kitFrosted(state: .active)
    }

    private func header(_ signIn: ServerAccountModel.SignIn?) -> some View {
        VStack(spacing: 0) {
            OperatorMark(height: 34).padding(.bottom, 12)
            Text("Sign in to Operator").font(.kitHeading)
            if let signIn {
                Text(verbatim: signIn.host).font(.kitDetail).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func content(_ signIn: ServerAccountModel.SignIn?) -> some View {
        let shape = RoundedRectangle(cornerRadius: Kit.Radius.row + 4, style: .continuous)
        VStack(spacing: 0) {
            if let code = signIn?.code {
                VStack(spacing: 6) {
                    Text(verbatim: code.userCode)
                        .font(.system(size: 26, weight: .semibold, design: .monospaced))
                        .tracking(2)
                        .textSelection(.enabled)
                        .accessibilityLabel("Code \(code.userCode)")
                    Text("Check that the page in your browser shows this code, then approve this Mac.")
                        .font(.kitDetail).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Kit.rowInset)
                .padding(.vertical, 16)
                // Full width: the hairline touches the group's sides.
                Rectangle().fill(Color.kitSeparator).frame(height: 0.5).padding(.horizontal, -4)
                status("Waiting for approval…")
            } else {
                status("Asking the platform for a code…")
            }
        }
        .padding(4)
        .background(Color.kitSurface, in: shape)
        .overlay(shape.strokeBorder(Color.kitSeparator, lineWidth: 0.5))
    }

    private func status(_ text: String) -> some View {
        HStack(spacing: 10) {
            KitStatusIcon(.working, size: 16, label: "Waiting")
            Text(text).font(.kitLabel).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Kit.rowInset)
        .frame(height: Kit.rowHeight)
    }

    private func footer(_ signIn: ServerAccountModel.SignIn?) -> some View {
        HStack(spacing: 8) {
            Button("Cancel") { account.cancelSignIn() }
                .buttonStyle(.kitSecondary)
                .keyboardShortcut(.cancelAction)
            if signIn?.error != nil {
                Button("Try again") { account.retrySignIn() }
                    .buttonStyle(.kitPrimary)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Open browser") { account.openBrowser() }
                    .buttonStyle(.kitPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(signIn?.code == nil)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
