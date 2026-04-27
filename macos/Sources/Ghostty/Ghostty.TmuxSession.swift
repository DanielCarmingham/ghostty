import Foundation
import GhosttyKit

extension Ghostty {
    /// Opaque handle for a tmux -CC session registered with the App. Cheap
    /// to copy (just wraps a C pointer). Lifetime tracked by libghostty;
    /// callers must not retain past the next libghostty action callback.
    struct TmuxSession {
        let cValue: ghostty_tmux_session_t

        init(_ cValue: ghostty_tmux_session_t) {
            self.cValue = cValue
        }

        /// Look up by id on the given App. Returns nil if not registered.
        static func lookup(app: ghostty_app_t, sessionID: UInt32) -> TmuxSession? {
            guard let raw = ghostty_app_tmux_session_lookup(app, sessionID) else { return nil }
            return TmuxSession(raw)
        }
    }
}
