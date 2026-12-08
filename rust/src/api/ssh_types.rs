//! Plain data for opening SSH connections and the errors that can happen.

/// How to reach and log in to a server.
#[derive(Debug, Clone, PartialEq)]
pub struct ConnectOptions {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub credentials: Credentials,
    /// Host keys the user already accepted for this server, as OpenSSH
    /// public key lines. Empty on the first connection.
    pub trusted_host_keys: Vec<String>,
    /// Send a keep-alive after this many quiet seconds (0 = never).
    pub keepalive_secs: u32,
    /// Give up if the server does not answer within this many seconds.
    pub connect_timeout_secs: u32,
    /// Optional server to hop through first (like `ssh -J`).
    pub jump: Option<JumpHost>,
    /// Let programs on the server use this connection's private key
    /// (like `ssh -A`). Only the target server, never the jump host.
    pub forward_agent: bool,
    /// Reach the server over Tailscale (the node built into the app):
    /// `host` is then a tailnet device name or 100.x address.
    pub via_tailscale: bool,
}

/// What Multiplex may try when logging in. Everything that is set is
/// tried in order: key, password, then keyboard-interactive (answered with
/// the password, or with the one-time code when the server asks for a
/// verification code).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Credentials {
    pub password: Option<String>,
    /// Private key in OpenSSH or PEM text format.
    pub private_key: Option<String>,
    pub key_passphrase: Option<String>,
    /// A one-time code (for example from an authenticator app), for
    /// servers that ask for one after the password or key.
    pub one_time_code: Option<String>,
}

/// The server to hop through on the way to the real target.
#[derive(Debug, Clone, PartialEq)]
pub struct JumpHost {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub credentials: Credentials,
    pub trusted_host_keys: Vec<String>,
}

/// A server's identity key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostKeyInfo {
    /// Key type, for example `ssh-ed25519`.
    pub algorithm: String,
    /// SHA256 fingerprint, as OpenSSH shows it.
    pub fingerprint: String,
    /// The full public key line, to store once the user trusts it.
    pub public_key: String,
}

/// Why a connection failed, in terms the app can act on.
#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum ConnectError {
    /// First visit: the user must check and accept the server's key.
    #[error("{host}:{port} is not known yet")]
    HostKeyUnknown { host: String, port: u16, key: HostKeyInfo },
    /// The server's key is different from the one accepted before. This can
    /// mean someone is intercepting the connection.
    #[error("the identity of {host}:{port} changed")]
    HostKeyChanged { host: String, port: u16, key: HostKeyInfo },
    #[error("login to {host} was refused")]
    AuthFailed {
        host: String,
        /// Methods Multiplex tried, such as "publickey" or "password".
        tried: Vec<String>,
        /// Methods the server said it accepts.
        server_accepts: Vec<String>,
    },
    /// The server asks for a one-time code (two-factor login) and none was
    /// given. `prompt` is the server's own question.
    #[error("{host} asks for a verification code")]
    CodeNeeded { host: String, prompt: String },
    #[error("the private key needs its passphrase")]
    KeyNeedsPassphrase,
    #[error("the passphrase of the private key is wrong")]
    KeyWrongPassphrase,
    #[error("the private key could not be read: {reason}")]
    KeyUnreadable { reason: String },
    #[error("could not reach {host}:{port}: {message}")]
    Network { host: String, port: u16, message: String },
    #[error("the server did not answer in time")]
    Timeout,
    #[error("SSH error: {message}")]
    Protocol { message: String },
}

/// Facts about an open session, for display.
#[derive(Debug, Clone, PartialEq)]
pub struct SessionInfo {
    pub host: String,
    pub port: u16,
    pub username: String,
    /// The jump host's name when the session goes through one.
    pub via: Option<String>,
    /// Text the server showed before login (often a legal notice).
    pub banner: Option<String>,
    pub host_key: HostKeyInfo,
    /// The key exchange algorithm in use, for example
    /// `mlkem768x25519-sha256` or `curve25519-sha256`.
    pub kex: String,
    /// True when `kex` resists a future quantum computer (ML-KEM or
    /// sntrup hybrids). False means a recording of this session could be
    /// decrypted later by one.
    pub post_quantum: bool,
}

/// Result of running one command without a terminal.
#[derive(Debug, Clone, PartialEq)]
pub struct ExecOutput {
    pub stdout: String,
    pub stderr: String,
    /// The command's exit code, if the server reported one.
    pub exit_code: Option<u32>,
    /// True when the output was cut at the size limit.
    pub truncated: bool,
}
