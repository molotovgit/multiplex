//! Opening an SSH connection, directly or through a jump host.

use std::borrow::Cow;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use russh::client::{self, Handle};
use russh::{ChannelMsg, Disconnect, SshId};

use super::agent::ForwardedAgent;
use super::auth::Authenticator;
use super::handler::ClientHandler;
use super::host_key::{HostKeyGuard, HostKeyProblem};
use crate::api::ssh_types::{ConnectError, ConnectOptions, Credentials, ExecOutput, SessionInfo};
use crate::engine::keys::KeyFactory;
use crate::engine::tunnel::remote::RemoteForwardRouter;

/// An open, logged-in SSH connection.
pub struct Connection {
    handle: Handle<ClientHandler>,
    /// The hop we went through, kept alive as long as the connection.
    jump: Option<Handle<ClientHandler>>,
    forwards: Arc<RemoteForwardRouter>,
    info: SessionInfo,
    forward_agent: bool,
}

impl Connection {
    /// Programs on the server may use our key (agent forwarding is on).
    pub fn forwards_agent(&self) -> bool {
        self.forward_agent
    }

    pub fn handle(&self) -> &Handle<ClientHandler> {
        &self.handle
    }

    pub fn forwards(&self) -> &Arc<RemoteForwardRouter> {
        &self.forwards
    }

    pub fn info(&self) -> &SessionInfo {
        &self.info
    }

    /// True once the server or the network closed the connection.
    pub fn is_closed(&self) -> bool {
        self.handle.is_closed() || self.jump.as_ref().is_some_and(|j| j.is_closed())
    }

    /// Asks the server for an answer and waits at most `limit`. False when
    /// none came: after a network change the connection can look open
    /// while nothing gets through any more.
    pub async fn check_alive(&self, limit: Duration) -> bool {
        if self.is_closed() {
            return false;
        }
        matches!(tokio::time::timeout(limit, self.handle.send_ping()).await, Ok(Ok(())))
    }

    pub async fn disconnect(&self) {
        let _ = self.handle.disconnect(Disconnect::ByApplication, "", "en").await;
        if let Some(jump) = &self.jump {
            let _ = jump.disconnect(Disconnect::ByApplication, "", "en").await;
        }
    }

    /// Runs one command without a terminal and collects its output, up to
    /// `max_bytes` per stream.
    pub async fn exec(&self, command: &str, max_bytes: usize) -> anyhow::Result<ExecOutput> {
        let mut channel = self.handle.channel_open_session().await?;
        channel.exec(true, command).await?;
        let mut out = ExecOutput { stdout: String::new(), stderr: String::new(), exit_code: None, truncated: false };
        let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
        while let Some(msg) = channel.wait().await {
            match msg {
                ChannelMsg::Data { data } => Self::append(&mut stdout, &data, max_bytes, &mut out.truncated),
                ChannelMsg::ExtendedData { data, .. } => Self::append(&mut stderr, &data, max_bytes, &mut out.truncated),
                ChannelMsg::ExitStatus { exit_status } => out.exit_code = Some(exit_status),
                ChannelMsg::Close => break,
                _ => {}
            }
        }
        out.stdout = String::from_utf8_lossy(&stdout).into_owned();
        out.stderr = String::from_utf8_lossy(&stderr).into_owned();
        Ok(out)
    }

    /// Like [`exec`](Self::exec), with `input` written to the command's
    /// standard input first.
    pub async fn exec_with_input(&self, command: &str, input: &[u8], max_bytes: usize) -> anyhow::Result<ExecOutput> {
        let mut channel = self.handle.channel_open_session().await?;
        channel.exec(true, command).await?;
        channel.data(input).await?;
        channel.eof().await?;
        let mut out = ExecOutput { stdout: String::new(), stderr: String::new(), exit_code: None, truncated: false };
        let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
        while let Some(msg) = channel.wait().await {
            match msg {
                ChannelMsg::Data { data } => Self::append(&mut stdout, &data, max_bytes, &mut out.truncated),
                ChannelMsg::ExtendedData { data, .. } => Self::append(&mut stderr, &data, max_bytes, &mut out.truncated),
                ChannelMsg::ExitStatus { exit_status } => out.exit_code = Some(exit_status),
                ChannelMsg::Close => break,
                _ => {}
            }
        }
        out.stdout = String::from_utf8_lossy(&stdout).into_owned();
        out.stderr = String::from_utf8_lossy(&stderr).into_owned();
        Ok(out)
    }

    fn append(buf: &mut Vec<u8>, data: &[u8], max: usize, truncated: &mut bool) {
        let room = max.saturating_sub(buf.len());
        if data.len() > room {
            *truncated = true;
        }
        buf.extend_from_slice(&data[..data.len().min(room)]);
    }
}

/// One server to log in to, as the connector sees it.
struct Hop<'a> {
    host: &'a str,
    port: u16,
    username: &'a str,
    credentials: &'a Credentials,
    trusted: &'a [String],
    /// The agent this hop may use, if any.
    agent: Option<Arc<ForwardedAgent>>,
}

/// A logged-in hop plus what we learned while connecting.
struct OpenHop {
    handle: Handle<ClientHandler>,
    guard: Arc<HostKeyGuard>,
    banner: Option<String>,
    /// The negotiated key exchange algorithm.
    kex: String,
}

/// True for the hybrid key exchanges that stay safe against a future
/// quantum computer (ML-KEM and Streamlined NTRU Prime hybrids).
pub fn is_post_quantum_kex(name: &str) -> bool {
    name.starts_with("mlkem") || name.starts_with("sntrup")
}


/// Builds [`Connection`]s from [`ConnectOptions`].
pub struct Connector;

impl Connector {
    const CLIENT_ID: &'static str = concat!("SSH-2.0-Multiplex_", env!("CARGO_PKG_VERSION"));

    pub async fn connect(options: ConnectOptions) -> Result<Connection, ConnectError> {
        let limit = Duration::from_secs(u64::from(options.connect_timeout_secs.max(1)));
        tokio::time::timeout(limit, Self::connect_inner(options))
            .await
            .map_err(|_| ConnectError::Timeout)?
    }

    async fn connect_inner(options: ConnectOptions) -> Result<Connection, ConnectError> {
        let config = Arc::new(Self::config(options.keepalive_secs));
        let forwards = Arc::new(RemoteForwardRouter::default());
        let agent = Self::agent_for(&options).await?;
        let forward_agent = agent.is_some();
        let target = Hop {
            host: &options.host,
            port: options.port,
            username: &options.username,
            credentials: &options.credentials,
            trusted: &options.trusted_host_keys,
            agent,
        };

        let (opened, jump, via) = match &options.jump {
            None if options.via_tailscale => {
                (Self::open_tailscale(config, &target, forwards.clone(), options.connect_timeout_secs).await?, None, Some("Tailscale".to_owned()))
            }
            None => (Self::open_direct(config, &target, forwards.clone()).await?, None, None),
            Some(j) => {
                let jump_hop = Hop {
                    host: &j.host,
                    port: j.port,
                    username: &j.username,
                    credentials: &j.credentials,
                    trusted: &j.trusted_host_keys,
                    agent: None,
                        };
                // The jump host never forwards ports for us, so it gets its
                // own empty router.
                let jump_open = Self::open_direct(config.clone(), &jump_hop, Arc::default()).await?;
                let opened = Self::open_through(config, &target, &jump_open.handle, forwards.clone()).await?;
                (opened, Some(jump_open.handle), Some(j.host.clone()))
            }
        };

        let info = SessionInfo {
            host: options.host.clone(),
            port: options.port,
            username: options.username.clone(),
            via,
            banner: opened.banner,
            host_key: opened.guard.seen().unwrap_or_else(|| crate::api::ssh_types::HostKeyInfo {
                algorithm: String::new(),
                fingerprint: String::new(),
                public_key: String::new(),
            }),
            post_quantum: is_post_quantum_kex(&opened.kex),
            kex: opened.kex,
        };
        Ok(Connection { handle: opened.handle, jump, forwards, info, forward_agent })
    }

    /// The agent for the target, when forwarding is on and it logs in
    /// with a key. (A key that does not open fails the login anyway.)
    async fn agent_for(options: &ConnectOptions) -> Result<Option<Arc<ForwardedAgent>>, ConnectError> {
        let key_text = options.credentials.private_key.as_deref().filter(|k| !k.trim().is_empty());
        let (true, Some(text)) = (options.forward_agent, key_text) else { return Ok(None) };
        let Ok(key) = KeyFactory::decode_shared(text, options.credentials.key_passphrase.as_deref()) else { return Ok(None) };
        ForwardedAgent::start(&key)
            .await
            .map(Some)
            .map_err(|e| ConnectError::Protocol { message: format!("could not start the key agent: {e}") })
    }

    /// TCP connection straight to the server, then login.
    async fn open_direct(config: Arc<client::Config>, hop: &Hop<'_>, forwards: Arc<RemoteForwardRouter>) -> Result<OpenHop, ConnectError> {
        let guard = Arc::new(HostKeyGuard::new(hop.trusted));
        let banner = Arc::new(Mutex::new(None));
        let handler = ClientHandler::new(guard.clone(), forwards, banner.clone()).with_agent(hop.agent.clone());
        let kex = handler.kex_slot();
        let handle = client::connect(config, (hop.host, hop.port), handler)
            .await
            .map_err(|err| Self::classify(err, hop, &guard))?;
        Self::finish(handle, hop, guard, banner, kex).await
    }

    /// SSH connection carried over the app's own Tailscale node.
    async fn open_tailscale(
        config: Arc<client::Config>,
        hop: &Hop<'_>,
        forwards: Arc<RemoteForwardRouter>,
        timeout_secs: u32,
    ) -> Result<OpenHop, ConnectError> {
        let stream = crate::engine::tailscale::connect(hop.host, hop.port, timeout_secs.max(1) * 1000)
            .await
            .map_err(|err| ConnectError::Network { host: hop.host.to_owned(), port: hop.port, message: err.to_string() })?;
        let guard = Arc::new(HostKeyGuard::new(hop.trusted));
        let banner = Arc::new(Mutex::new(None));
        let handler = ClientHandler::new(guard.clone(), forwards, banner.clone()).with_agent(hop.agent.clone());
        let kex = handler.kex_slot();
        let handle = client::connect_stream(config, stream, handler)
            .await
            .map_err(|err| Self::classify(err, hop, &guard))?;
        Self::finish(handle, hop, guard, banner, kex).await
    }

    /// SSH connection carried inside a channel of the jump host.
    async fn open_through(
        config: Arc<client::Config>,
        hop: &Hop<'_>,
        jump: &Handle<ClientHandler>,
        forwards: Arc<RemoteForwardRouter>,
    ) -> Result<OpenHop, ConnectError> {
        let channel = jump
            .channel_open_direct_tcpip(hop.host, u32::from(hop.port), "127.0.0.1", 0)
            .await
            .map_err(|err| ConnectError::Network {
                host: hop.host.to_owned(),
                port: hop.port,
                message: format!("the jump host could not reach it ({err})"),
            })?;
        let guard = Arc::new(HostKeyGuard::new(hop.trusted));
        let banner = Arc::new(Mutex::new(None));
        let handler = ClientHandler::new(guard.clone(), forwards, banner.clone()).with_agent(hop.agent.clone());
        let kex = handler.kex_slot();
        let handle = client::connect_stream(config, channel.into_stream(), handler)
            .await
            .map_err(|err| Self::classify(err, hop, &guard))?;
        Self::finish(handle, hop, guard, banner, kex).await
    }

    async fn finish(
        mut handle: Handle<ClientHandler>,
        hop: &Hop<'_>,
        guard: Arc<HostKeyGuard>,
        banner: Arc<Mutex<Option<String>>>,
        kex: Arc<Mutex<Option<String>>>,
    ) -> Result<OpenHop, ConnectError> {
        Authenticator::new(&mut handle, hop.host, hop.username)
            .login(hop.credentials)
            .await?;
        let banner = banner.lock().expect("banner lock").take();
        // `connect` only returns once the first key exchange finished, so
        // the name is always there by now.
        let kex = kex.lock().expect("kex lock").clone().unwrap_or_default();
        Ok(OpenHop { handle, guard, banner, kex })
    }

    /// Turns a low-level failure into something the user can act on.
    fn classify(err: russh::Error, hop: &Hop<'_>, guard: &HostKeyGuard) -> ConnectError {
        match guard.problem() {
            Some(HostKeyProblem::Unknown(key)) => {
                return ConnectError::HostKeyUnknown { host: hop.host.to_owned(), port: hop.port, key }
            }
            Some(HostKeyProblem::Changed(key)) => {
                return ConnectError::HostKeyChanged { host: hop.host.to_owned(), port: hop.port, key }
            }
            None => {}
        }
        match err {
            russh::Error::IO(io) => ConnectError::Network {
                host: hop.host.to_owned(),
                port: hop.port,
                message: io.to_string(),
            },
            russh::Error::ConnectionTimeout | russh::Error::InactivityTimeout => ConnectError::Timeout,
            other => ConnectError::Protocol { message: other.to_string() },
        }
    }

    /// Algorithm preferences stay russh's defaults on purpose: they offer
    /// `mlkem768x25519-sha256` (post-quantum) first and fall back to
    /// classic curve25519 for servers without it.
    fn config(keepalive_secs: u32) -> client::Config {
        client::Config {
            client_id: SshId::Standard(Cow::Borrowed(Self::CLIENT_ID)),
            keepalive_interval: (keepalive_secs > 0).then(|| Duration::from_secs(u64::from(keepalive_secs))),
            keepalive_max: 3,
            nodelay: true,
            // Room for a few keyframes in flight: the remote desktop's
            // video must never wait for the window to reopen, even
            // through a far-away jump host.
            window_size: 16 * 1024 * 1024,
            ..Default::default()
        }
    }
}
