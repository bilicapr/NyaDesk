use std::future::{Future, pending};
use std::io;
use std::pin::Pin;
use std::time::Duration;

use anyhow::Result;
use serde_json::json;
use tokio::io::AsyncWrite;

use crate::input::Event;
use crate::ipc;
use crate::unix_desktop::Desktop;

use super::Host;

pub(super) type Preparation = Pin<Box<dyn Future<Output = Result<(Desktop, bool)>>>>;

pub(super) async fn wait_preparation(state: &mut Option<Preparation>) -> Result<(Desktop, bool)> {
    match state {
        Some(future) => future.as_mut().await,
        None => pending().await,
    }
}

impl Host<'_> {
    pub(super) fn prepare_desktop(&mut self, control: bool) {
        self.preparation = Some(Box::pin(async move {
            let desktop = Desktop::open(control).await?;
            let granted = control && desktop.access.control_allowed();
            Ok((desktop, granted))
        }));
    }

    pub(super) async fn finish_desktop_preparation(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        result: Result<(Desktop, bool)>,
    ) -> Result<()> {
        self.preparation = None;
        let Some(session) = &mut self.session else {
            return Ok(());
        };
        let id = session.state.id;
        let result = result.and_then(|(desktop, control)| {
            anyhow::ensure!(
                desktop.access.sharing_active(),
                "local desktop sharing permission ended"
            );
            let control = control && desktop.access.control_allowed();
            Ok((desktop, control))
        });
        let (desktop, control) = match result {
            Ok(grant) => grant,
            Err(error) => {
                tracing::warn!(session_id = id, %error, "desktop sharing unavailable");
                self.teardown().await;
                let reason: String = format!("{error:#}").chars().take(120).collect();
                return ipc::send_json(
                    writer,
                    json!({
                        "id": format!("reject-{id}"),
                        "method": "session.reject",
                        "params": {"session_id": id.to_string(), "reason": reason},
                    }),
                )
                .await;
            }
        };
        if !control {
            session.state.revoke_control();
        }
        self.desktop = Some(desktop);
        self.accept_session(writer, id, control).await
    }

    pub(super) async fn check_desktop_permissions(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
    ) -> Result<()> {
        let Some(desktop) = &self.desktop else {
            return Ok(());
        };
        let expects_input = self
            .session
            .as_ref()
            .is_some_and(|s| s.state.allows_control());
        if !desktop.access.sharing_active() {
            tracing::info!("local desktop sharing permission ended");
            return self.close_session(writer).await;
        }
        if expects_input && !desktop.access.control_allowed() {
            self.revoke_desktop_control(writer).await?;
        } else if !expects_input && desktop.access.control_allowed() {
            // If macOS restored permission, retry release events only.
            self.release_inputs().await;
        }
        Ok(())
    }

    pub(super) async fn desktop_input_failed(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
    ) -> Result<()> {
        // A Wayland call may have been delivered before timing out. Closing
        // the portal session discards the compositor's virtual device state.
        #[cfg(target_os = "linux")]
        return self.close_session(writer).await;

        #[cfg(target_os = "macos")]
        if self
            .desktop
            .as_ref()
            .is_some_and(|d| d.access.sharing_active())
        {
            self.revoke_desktop_control(writer).await
        } else {
            self.close_session(writer).await
        }
    }

    async fn revoke_desktop_control(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
    ) -> Result<()> {
        let Some(session) = self.session.as_mut() else {
            return Ok(());
        };
        let permission = session.state.effective();
        if !permission.view {
            // The link cannot communicate a downgrade until authorized.
            return self.close_session(writer).await;
        }
        let id = session.state.id;
        session.state.revoke_control();
        self.apply_permission().await;
        if permission.control {
            tracing::info!(
                session_id = id,
                "local input permission ended; switching to view only"
            );
            ipc::send_json(
                writer,
                json!({
                    "id": format!("restrict-{id}"),
                    "method": "session.control",
                    "params": {"session_id": id.to_string(), "action": "control_revoked"},
                }),
            )
            .await?;
        }
        Ok(())
    }

    pub(super) async fn apply_input_event(&mut self, event: Event) -> bool {
        let Some(desktop) = &mut self.desktop else {
            return true;
        };
        if !desktop.video_ready() {
            return true;
        }
        if !desktop.access.sharing_active() || !desktop.access.control_allowed() {
            return false;
        }
        let event = match self.inputs.prepare(event) {
            Ok(Some(event)) => event,
            Ok(None) => return true,
            Err(error) => {
                tracing::debug!(%error, "discarding input event");
                return true;
            }
        };
        if self.cli.dry_run_input {
            tracing::info!(?event, "input event (dry run)");
            self.inputs.record(event);
            return true;
        }
        match desktop.access.inject(event.clone()).await {
            Ok(()) => self.inputs.record(event),
            Err(error) if error.kind() == io::ErrorKind::InvalidInput => {
                tracing::debug!(%error, "unsupported native input event");
            }
            Err(error) => {
                tracing::warn!(%error, "desktop rejected input");
                return false;
            }
        }
        true
    }

    pub(super) async fn release_inputs(&mut self) {
        let releases = self.inputs.pending_releases();
        let Some(desktop) = &mut self.desktop else {
            return;
        };
        if self.cli.dry_run_input {
            self.inputs = Default::default();
            return;
        }
        let result = tokio::time::timeout(Duration::from_millis(800), async {
            for event in releases {
                match desktop.access.inject(event.clone()).await {
                    Ok(()) => self.inputs.record(event),
                    Err(error) => tracing::debug!(%error, "native desktop could not release input"),
                }
            }
        })
        .await;
        if result.is_err() {
            tracing::debug!("native input release timed out");
        }
    }
}
