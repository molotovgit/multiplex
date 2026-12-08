//! Which key exchange gets negotiated with a real OpenSSH server.
//!
//! Starts a user-space `sshd` on a free local port (skipped when
//! `/usr/bin/sshd` or `ssh-keygen` is missing), optionally limited with
//! `KexAlgorithms`, and checks what the session reports.

use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use multiplex_core::api::ssh_types::{ConnectOptions, Credentials, SessionInfo};
use multiplex_core::engine::ssh::Connector;

const SSHD: &str = "/usr/bin/sshd";

/// An sshd running for one test; killed when dropped.
struct Sshd {
    child: Child,
    port: u16,
    dir: tempfile::TempDir,
}

impl Drop for Sshd {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn keygen(path: &Path) {
    let ok = Command::new("ssh-keygen")
        .args(["-q", "-t", "ed25519", "-N", "", "-f"])
        .arg(path)
        .status()
        .expect("ssh-keygen runs")
        .success();
    assert!(ok, "ssh-keygen failed");
}

fn tools_available() -> bool {
    Path::new(SSHD).exists() && Command::new("ssh-keygen").arg("-?").stderr(Stdio::null()).status().is_ok()
}

impl Sshd {
    /// Starts sshd; `kex` becomes its `KexAlgorithms` line when given.
    async fn start(kex: Option<&str>) -> Option<Sshd> {
        if !tools_available() {
            eprintln!("kex tests skipped: {SSHD} or ssh-keygen missing");
            return None;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        keygen(&root.join("hostkey"));
        keygen(&root.join("client"));
        std::fs::copy(root.join("client.pub"), root.join("authorized_keys")).unwrap();
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let mut config = format!(
            "Port {port}\nListenAddress 127.0.0.1\nHostKey {r}/hostkey\nPidFile {r}/sshd.pid\n\
             AuthorizedKeysFile {r}/authorized_keys\nPasswordAuthentication no\n\
             KbdInteractiveAuthentication no\nUsePAM no\nStrictModes no\n",
            r = root.display()
        );
        if let Some(kex) = kex {
            config.push_str(&format!("KexAlgorithms {kex}\n"));
        }
        std::fs::write(root.join("sshd_config"), config).unwrap();
        let child = Command::new(SSHD)
            .arg("-D")
            .arg("-f")
            .arg(root.join("sshd_config"))
            .arg("-E")
            .arg(root.join("log"))
            .spawn()
            .expect("sshd starts");
        let server = Sshd { child, port, dir };
        for _ in 0..50 {
            if tokio::net::TcpStream::connect(("127.0.0.1", port)).await.is_ok() {
                return Some(server);
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("sshd did not start: {}", std::fs::read_to_string(root.join("log")).unwrap_or_default());
    }

    fn options(&self) -> ConnectOptions {
        let root = self.dir.path();
        let host_key = std::fs::read_to_string(root.join("hostkey.pub")).unwrap();
        ConnectOptions {
            host: "127.0.0.1".into(),
            port: self.port,
            username: std::env::var("USER").expect("USER is set"),
            credentials: Credentials {
                private_key: Some(std::fs::read_to_string(root.join("client")).unwrap()),
                ..Default::default()
            },
            trusted_host_keys: vec![host_key.trim().to_owned()],
            keepalive_secs: 0,
            connect_timeout_secs: 10,
            jump: None,
            forward_agent: false,
            via_tailscale: false,
        }
    }

    async fn connect(&self) -> SessionInfo {
        let conn = Connector::connect(self.options()).await.unwrap_or_else(|err| {
            let log = std::fs::read_to_string(self.dir.path().join("log")).unwrap_or_default();
            panic!("connect failed: {err:?}\nsshd log:\n{log}")
        });
        let info = conn.info().clone();
        conn.disconnect().await;
        info
    }
}

#[tokio::test]
async fn openssh_defaults_negotiate_mlkem768x25519() {
    let Some(server) = Sshd::start(None).await else { return };
    let info = server.connect().await;
    assert_eq!(info.kex, "mlkem768x25519-sha256");
    assert!(info.post_quantum);
}

#[tokio::test]
async fn a_classic_only_server_still_connects_and_says_so() {
    let Some(server) = Sshd::start(Some("curve25519-sha256")).await else { return };
    let info = server.connect().await;
    assert_eq!(info.kex, "curve25519-sha256");
    assert!(!info.post_quantum);
}

/// What OpenSSH 9.6 (Ubuntu 24.04) offers: its only post-quantum method is
/// sntrup761, which the client also offers (after mlkem768x25519), so the
/// session is still post-quantum rather than falling back to curve25519.
#[tokio::test]
async fn an_sntrup_only_post_quantum_server_negotiates_sntrup761x25519() {
    let Some(server) = Sshd::start(Some(
        "sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group14-sha256",
    ))
    .await
    else {
        return;
    };
    let info = server.connect().await;
    assert!(
        info.kex == "sntrup761x25519-sha512" || info.kex == "sntrup761x25519-sha512@openssh.com",
        "negotiated {}",
        info.kex
    );
    eprintln!("sntrup-only server negotiated {}", info.kex);
    assert!(info.post_quantum);
}

/// The client offers ML-KEM first, then sntrup761, then classic curve25519;
/// a feature lost from Cargo.toml would silently drop a post-quantum method.
#[test]
fn the_client_offers_mlkem_then_sntrup_then_curve25519() {
    let preferred = russh::Preferred::default();
    let offered: Vec<&str> = preferred.kex.iter().map(|name| name.as_ref()).collect();
    assert_eq!(
        offered[..4],
        ["mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com", "curve25519-sha256"],
        "offered {offered:?}"
    );
}

/// A post-quantum key made by the app (ML-DSA-44 with Ed25519) logs in to
/// OpenSSH 10, which accepts `ssh-mldsa44-ed25519` keys by default.
#[tokio::test]
async fn a_post_quantum_key_logs_in() {
    use multiplex_core::api::keys::KeyKind;
    use multiplex_core::engine::keys::KeyFactory;

    let Some(server) = Sshd::start(None).await else {
        return;
    };
    let accepts = Command::new("ssh")
        .args(["-Q", "key"])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).contains("ssh-mldsa44-ed25519"))
        .unwrap_or(false);
    if !accepts {
        eprintln!("post-quantum key test skipped: this OpenSSH has no ssh-mldsa44-ed25519");
        return;
    }
    let pair = KeyFactory::generate(KeyKind::MlDsa44Ed25519, "pq", None).unwrap();
    std::fs::write(server.dir.path().join("authorized_keys"), &pair.public_openssh).unwrap();
    let fingerprint = pair.fingerprint.clone();
    let mut options = server.options();
    options.credentials.private_key = Some(pair.private_pem);
    let conn = Connector::connect(options).await.unwrap_or_else(|err| {
        let log = std::fs::read_to_string(server.dir.path().join("log")).unwrap_or_default();
        panic!("post-quantum login failed: {err:?}\nsshd log:\n{log}")
    });
    conn.disconnect().await;
    let log = std::fs::read_to_string(server.dir.path().join("log")).unwrap_or_default();
    let accepted = log
        .lines()
        .find(|l| l.contains("Accepted publickey"))
        .unwrap_or_default();
    assert!(accepted.contains(&fingerprint), "not the post-quantum key:\n{log}");
}
