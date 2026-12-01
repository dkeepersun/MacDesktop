import AppKit
import RemoteCore
import Testing

/// DKS-592: what `runModal()` answers decides whether the six confirmations act. Only the action, the second button,
/// goes ahead; 「取消」, which Return and Esc click too, is the first. UISnapshotTests presses the keys in each alert and
/// reads which button they click.
@Suite struct ConfirmationAlertResponseTests {
    @Test func onlyTheActionGoesAhead() {
        // 「取消」 clicked, or Return or Esc pressed: both click it.
        #expect(!ConfirmationAlert.confirms(.alertFirstButtonReturn))
        // The red action.
        #expect(ConfirmationAlert.confirms(.alertSecondButtonReturn))
    }

    /// A modal session that ends some other way, or a third button, which these alerts do not have, does nothing.
    @Test(arguments: [NSApplication.ModalResponse.alertThirdButtonReturn, .cancel, .OK, .stop, .abort, .continue])
    func anythingElseDoesNothing(response: NSApplication.ModalResponse) {
        #expect(!ConfirmationAlert.confirms(response))
    }
}
