use std::ffi::OsString;
use std::net::SocketAddr;
use std::sync::Arc;

use rustls::crypto::aws_lc_rs;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, RootCertStore};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::TlsConnector;

use super::*;

/// The test CA, which issued the front's certificate.
const CA: &[u8] = include_bytes!("../../aws/tests/fixtures/ca.der");

fn args(list: &[&str]) -> Vec<OsString> {
    list.iter().map(OsString::from).collect()
}

/// A client that trusts the test CA only.
fn connector() -> TlsConnector {
    let mut roots = RootCertStore::empty();
    roots.add(CertificateDer::from(CA.to_vec())).unwrap();
    let config = ClientConfig::builder_with_provider(Arc::new(aws_lc_rs::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    TlsConnector::from(Arc::new(config))
}

fn loopback() -> ServerName<'static> {
    ServerName::try_from("127.0.0.1").unwrap().to_owned()
}

/// A plain backend that reads `ask` from one connection, answers `answer` and closes; it returns what it read.
async fn backend(
    ask: usize,
    answer: &'static [u8],
) -> (SocketAddr, tokio::task::JoinHandle<Vec<u8>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let task = tokio::spawn(async move {
        let (mut tcp, _) = listener.accept().await.unwrap();
        let mut got = vec![0u8; ask];
        tcp.read_exact(&mut got).await.unwrap();
        tcp.write_all(answer).await.unwrap();
        got
    });
    (addr, task)
}

/// A front on its own listener, serving on this test's runtime, and its address.
async fn front_to(backend: SocketAddr) -> SocketAddr {
    let (listener, addr) = bind().await.unwrap();
    tokio::spawn(serve(listener, acceptor().unwrap(), backend));
    addr
}

/// A loopback port nothing listens on: bound by the system, then let go.
async fn closed_port() -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    listener.local_addr().unwrap()
}

#[test]
fn the_arguments_name_one_loopback_backend_with_a_port_and_anything_else_is_refused() {
    assert_eq!(
        parse_args(args(&["--to", "127.0.0.1:8080"])),
        Ok("127.0.0.1:8080".parse().unwrap())
    );
    assert_eq!(
        parse_args(args(&["--to", "[::1]:8080"])),
        Ok("[::1]:8080".parse().unwrap())
    );
    for refused in [
        &[][..],
        &["--to"][..],
        &["127.0.0.1:8080"][..],
        &["--from", "127.0.0.1:8080"][..],
        &["--to", "127.0.0.1:8080", "--to", "127.0.0.1:8081"][..],
    ] {
        assert_eq!(
            parse_args(args(refused)),
            Err(FrontError::Usage),
            "{refused:?}"
        );
    }
    for value in [
        "192.0.2.1:8080",
        "127.0.0.1:0",
        "127.0.0.1",
        "localhost:8080",
        "",
    ] {
        assert_eq!(
            parse_args(args(&["--to", value])),
            Err(FrontError::NotLoopback(value.to_string())),
            "{value}"
        );
    }
}

#[test]
fn each_refusal_says_what_is_wrong_in_display_and_in_debug() {
    assert_eq!(
        FrontError::Usage.to_string(),
        "usage: tls_front --to 127.0.0.1:<port>"
    );
    let not_loopback = FrontError::NotLoopback("192.0.2.1:80".to_string());
    assert_eq!(
        not_loopback.to_string(),
        "--to \"192.0.2.1:80\": not a loopback address with a port"
    );
    assert_eq!(format!("{not_loopback:?}"), not_loopback.to_string());
    assert_eq!(
        FrontError::Certificate("bad key".to_string()).to_string(),
        "the test certificate: bad key"
    );
    assert_eq!(
        FrontError::Io {
            what: "listening on 127.0.0.1",
            detail: "denied".to_string()
        }
        .to_string(),
        "listening on 127.0.0.1: denied"
    );
}

#[tokio::test]
async fn a_client_that_trusts_the_test_ca_reaches_the_plain_backend_through_the_front() {
    let (backend_addr, backend_task) = backend(5, b"pong\n").await;
    let front = front_to(backend_addr).await;

    let tcp = TcpStream::connect(front).await.unwrap();
    let mut tls = connector().connect(loopback(), tcp).await.unwrap();
    tls.write_all(b"ping\n").await.unwrap();
    let mut answer = Vec::new();
    // The backend closes after its answer; the front then ends the TLS stream.
    let _ = tls.read_to_end(&mut answer).await;

    assert_eq!(answer, b"pong\n");
    assert_eq!(backend_task.await.unwrap(), b"ping\n");
}

#[tokio::test]
async fn a_failed_handshake_or_a_refused_backend_ends_that_connection_and_the_front_goes_on() {
    let (backend_addr, backend_task) = backend(5, b"pong\n").await;
    let front = front_to(backend_addr).await;

    // Not TLS: the handshake fails and the connection ends with nothing of the backend's.
    let mut plain = TcpStream::connect(front).await.unwrap();
    plain
        .write_all(b"GET / HTTP/1.1\r\nhost: x\r\n\r\n")
        .await
        .unwrap();
    let mut got = Vec::new();
    let _ = plain.read_to_end(&mut got).await;
    assert!(!got.windows(4).any(|w| w == b"pong"), "{got:?}");

    // A front whose backend is gone: the handshake finishes, then the connection ends with no bytes.
    let dead = front_to(closed_port().await).await;
    let tcp = TcpStream::connect(dead).await.unwrap();
    let mut tls = connector().connect(loopback(), tcp).await.unwrap();
    let mut nothing = Vec::new();
    let _ = tls.read_to_end(&mut nothing).await;
    assert!(nothing.is_empty(), "{nothing:?}");

    // The first front still serves.
    let tcp = TcpStream::connect(front).await.unwrap();
    let mut tls = connector().connect(loopback(), tcp).await.unwrap();
    tls.write_all(b"ping\n").await.unwrap();
    let mut answer = Vec::new();
    let _ = tls.read_to_end(&mut answer).await;
    assert_eq!(answer, b"pong\n");
    assert_eq!(backend_task.await.unwrap(), b"ping\n");
}

#[test]
fn the_executable_writes_its_address_and_ends_when_its_stdin_ends() {
    let mut out = Vec::new();
    // stdin is empty: it has ended before the front starts, so the front ends once it has said where it listens.
    main_with(args(&["--to", "127.0.0.1:9"]), std::io::empty(), &mut out).unwrap();
    let out = String::from_utf8(out).unwrap();
    let addr: SocketAddr = out
        .strip_suffix('\n')
        .unwrap_or_else(|| panic!("{out:?}"))
        .parse()
        .unwrap();
    assert!(addr.ip().is_loopback(), "{out}");
    assert_ne!(addr.port(), 0, "{out}");
}

#[test]
fn the_executable_refuses_bad_arguments_before_it_listens() {
    let mut out = Vec::new();
    assert_eq!(
        main_with(args(&["--to"]), std::io::empty(), &mut out),
        Err(FrontError::Usage)
    );
    assert!(out.is_empty());
}
