//! A TLS front for the functions' end-to-end tests (`service/lambda/fn_*/e2e_test.zig`). A function calls an outside host
//! over HTTPS only; the test answers with one plain HTTP server on loopback. The executable `tls_front` stands between
//! the two: it listens on 127.0.0.1, port 0, with the test-only certificate for the IP address 127.0.0.1
//! (`service/lambda/aws/tests/fixtures/leaf.der`, issued by the test CA that a test hands its program as the system's
//! roots), and passes each connection's decrypted bytes to the test's server and that server's answer back.
//!
//! The command line is `tls_front --to 127.0.0.1:<port>`, the test's server. Once it accepts connections the front writes
//! the address it listens on, `127.0.0.1:<port>` and a newline, to stdout, and nothing else there. It ends when its stdin
//! ends: the test closes it, or the test is gone. A connection whose handshake fails, or whose backend does not take it,
//! is closed and named on stderr, and the front goes on with the next one.
//!
//! The TLS is rustls on AWS-LC (the workspace's `rustls`, as `mopm_aws`'s client), with rustls' safe defaults: TLS 1.3
//! and 1.2, no client certificate.

use std::ffi::OsString;
use std::fmt;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use rustls::crypto::aws_lc_rs;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::ServerConfig;
use thiserror::Error;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::oneshot;
use tokio_rustls::TlsAcceptor;

/// The front's certificate: 127.0.0.1 (an IP address SAN), issued by the test CA (`aws/tests/fixtures/ca.der`).
const LEAF: &[u8] = include_bytes!("../../aws/tests/fixtures/leaf.der");
/// Its PKCS#8 key. Test-only: nothing outside the tests trusts the CA.
const LEAF_KEY: &[u8] = include_bytes!("../../aws/tests/fixtures/leaf_key.der");

/// The one line of usage, also the message of [`FrontError::Usage`].
pub const USAGE: &str = "usage: tls_front --to 127.0.0.1:<port>";

/// Why the front did not start, or stopped. `Debug` is the message, so that the process's exit prints it as written.
#[derive(Error, PartialEq, Eq)]
pub enum FrontError {
    #[error("{USAGE}")]
    Usage,
    #[error("--to {0:?}: not a loopback address with a port")]
    NotLoopback(String),
    #[error("the test certificate: {0}")]
    Certificate(String),
    #[error("{what}: {detail}")]
    Io { what: &'static str, detail: String },
}

impl fmt::Debug for FrontError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

fn io_error(what: &'static str) -> impl FnOnce(std::io::Error) -> FrontError {
    move |e| FrontError::Io {
        what,
        detail: e.to_string(),
    }
}

/// The backend `args` name (the arguments after the program's name): exactly `--to <loopback address>:<port>`, the
/// port not 0.
pub fn parse_args<I: IntoIterator<Item = OsString>>(args: I) -> Result<SocketAddr, FrontError> {
    let args: Vec<OsString> = args.into_iter().collect();
    let [flag, value] = args.as_slice() else {
        return Err(FrontError::Usage);
    };
    if flag.to_str() != Some("--to") {
        return Err(FrontError::Usage);
    }
    let value = value.to_string_lossy().into_owned();
    match value.parse::<SocketAddr>() {
        Ok(addr) if addr.ip().is_loopback() && addr.port() != 0 => Ok(addr),
        _ => Err(FrontError::NotLoopback(value)),
    }
}

/// The acceptor with the test certificate.
pub fn acceptor() -> Result<TlsAcceptor, FrontError> {
    let certificate = |e: rustls::Error| FrontError::Certificate(e.to_string());
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(LEAF_KEY.to_vec()));
    let config = ServerConfig::builder_with_provider(Arc::new(aws_lc_rs::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(certificate)?
        .with_no_client_auth()
        .with_single_cert(vec![CertificateDer::from(LEAF.to_vec())], key)
        .map_err(certificate)?;
    Ok(TlsAcceptor::from(Arc::new(config)))
}

/// A listener on 127.0.0.1 with a port the system picks, and its address.
pub async fn bind() -> Result<(TcpListener, SocketAddr), FrontError> {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .await
        .map_err(io_error("listening on 127.0.0.1"))?;
    let addr = listener
        .local_addr()
        .map_err(io_error("reading the listener's address"))?;
    Ok((listener, addr))
}

/// One connection: the handshake, then the bytes both ways until either side closes. A failure is named on stderr.
async fn front(acceptor: TlsAcceptor, tcp: TcpStream, backend: SocketAddr) {
    let mut tls = match acceptor.accept(tcp).await {
        Ok(tls) => tls,
        Err(e) => return eprintln!("tls_front: a handshake failed: {e}"),
    };
    let mut plain = match TcpStream::connect(backend).await {
        Ok(plain) => plain,
        Err(e) => return eprintln!("tls_front: the backend {backend} refused: {e}"),
    };
    // Either side closing ends the copy; an error in it ends this connection only.
    let _ = tokio::io::copy_bidirectional(&mut tls, &mut plain).await;
}

/// Serves every connection `listener` accepts, each on a task of its own, until accepting fails.
pub async fn serve(
    listener: TcpListener,
    acceptor: TlsAcceptor,
    backend: SocketAddr,
) -> FrontError {
    loop {
        match listener.accept().await {
            Ok((tcp, _)) => {
                tokio::spawn(front(acceptor.clone(), tcp, backend));
            }
            Err(e) => return io_error("accepting a connection")(e),
        }
    }
}

/// Listens, writes the address to `out`, and serves until `stop` fires (or its sender is dropped).
pub async fn run(
    backend: SocketAddr,
    out: &mut impl Write,
    stop: oneshot::Receiver<()>,
) -> Result<(), FrontError> {
    let acceptor = acceptor()?;
    let (listener, addr) = bind().await?;
    writeln!(out, "{addr}")
        .and_then(|()| out.flush())
        .map_err(io_error("writing the address"))?;
    tokio::select! {
        err = serve(listener, acceptor, backend) => Err(err),
        _ = stop => Ok(()),
    }
}

/// The executable: the arguments after the program's name, its stdin (whose end stops the front) and its stdout.
pub fn main_with<I, R, W>(args: I, stdin: R, mut stdout: W) -> Result<(), FrontError>
where
    I: IntoIterator<Item = OsString>,
    R: Read + Send + 'static,
    W: Write,
{
    let backend = parse_args(args)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .build()
        .map_err(io_error("starting the runtime"))?;
    let (stop, stopped) = oneshot::channel();
    // Reading stdin blocks, so it has a thread of its own; its end (or an error) stops the front.
    std::thread::spawn(move || {
        let mut stdin = stdin;
        let _ = std::io::copy(&mut stdin, &mut std::io::sink());
        let _ = stop.send(());
    });
    runtime.block_on(run(backend, &mut stdout, stopped))
}

#[cfg(test)]
#[path = "tls_front_tests.rs"]
mod tests;
