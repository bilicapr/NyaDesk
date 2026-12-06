use serde::Deserialize;

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
pub struct Permission {
    pub view: bool,
    pub control: bool,
}

impl Permission {
    pub const NONE: Self = Self {
        view: false,
        control: false,
    };
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RemoteState {
    Connecting,
    Authorizing,
    Connected,
    Closed,
    Failed,
    #[serde(other)]
    Unknown,
}

pub fn parse_id(value: &str) -> Option<u64> {
    let id = value.parse::<u64>().ok()?;
    (id != 0 && id.to_string() == value).then_some(id)
}

/// One authorized or pending incoming session at a time. Only an incoming
/// offer can create it. Other IPC events can only advance that same session.
pub struct Session {
    pub id: u64,
    allow_control: bool,
    accepted: bool,
    connected: bool,
    permission: Option<Permission>,
}

impl Session {
    pub fn new(id: u64, allow_control: bool) -> Self {
        Self {
            id,
            allow_control,
            accepted: false,
            connected: false,
            permission: None,
        }
    }

    pub fn accept_reply(&mut self, ok: bool) -> bool {
        self.accepted = ok;
        ok
    }

    /// Returns false for terminal states. Repeated or out-of-order progress
    /// notifications cannot reactivate or downgrade an established session.
    pub fn state(&mut self, state: RemoteState) -> bool {
        match state {
            RemoteState::Connected => self.connected = true,
            RemoteState::Closed | RemoteState::Failed => return false,
            _ => {}
        }
        true
    }

    pub fn update_permission(&mut self, permission: Permission) {
        self.permission = Some(permission);
    }

    pub fn ready(&self) -> bool {
        self.accepted && self.connected
    }

    pub fn effective(&self) -> Permission {
        if !self.ready() {
            return Permission::NONE;
        }
        let view = self.permission.is_none_or(|permission| permission.view);
        let control = view && self.allow_control && self.permission.is_some_and(|p| p.control);
        Permission { view, control }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accept_and_connect_gate_stream_and_input() {
        let mut s = Session::new(42, true);
        assert_eq!(s.effective(), Permission::NONE);
        // Go can broadcast state and permission before sending the RPC reply.
        assert!(s.state(RemoteState::Connected));
        assert_eq!(s.effective(), Permission::NONE);
        assert!(s.accept_reply(true));
        assert_eq!(
            s.effective(),
            Permission {
                view: true,
                control: false
            }
        );
        s.update_permission(Permission {
            view: true,
            control: true,
        });
        assert!(s.effective().control);
        assert!(s.state(RemoteState::Authorizing));
        assert!(s.effective().control);
        s.update_permission(Permission::NONE);
        assert_eq!(s.effective(), Permission::NONE);
        assert!(!s.state(RemoteState::Closed));
        assert!(!s.state(RemoteState::Failed));
    }

    #[test]
    fn local_view_policy_cannot_be_upgraded_and_rejections_disable_access() {
        let mut s = Session::new(42, false);
        s.update_permission(Permission {
            view: true,
            control: true,
        });
        assert!(s.accept_reply(true));
        assert!(s.state(RemoteState::Connected));
        assert_eq!(
            s.effective(),
            Permission {
                view: true,
                control: false
            }
        );
        assert!(!s.accept_reply(false));
        assert_eq!(s.effective(), Permission::NONE);
    }

    #[test]
    fn parses_canonical_nonzero_u64_ids() {
        assert_eq!(parse_id("18446744073709551615"), Some(u64::MAX));
        for value in ["0", "01", "+1", " 1", "1.0", "18446744073709551616", ""] {
            assert_eq!(parse_id(value), None);
        }
    }
}
