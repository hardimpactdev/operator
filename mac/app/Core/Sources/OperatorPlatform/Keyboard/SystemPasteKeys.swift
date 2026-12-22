import OperatorCore

/// The coordinator's ⌘V and Return, posted by `KeySender` from the app process.
@MainActor
public final class SystemPasteKeys: PasteKeySending {
    public init() {}

    public func sendPaste() throws {
        do { try KeySender.paste() } catch { throw HelperChannelError(error.message) }
    }

    public func sendReturn() throws {
        do { try KeySender.pressReturn() } catch { throw HelperChannelError(error.message) }
    }
}
