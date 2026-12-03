use std::env;
use std::error::Error;
use std::io;
use std::sync::Arc;

use futures_util::TryStreamExt;
use http::header::{CONNECTION, HOST, UPGRADE};
use http_body_util::{BodyExt, StreamBody};
use hyper::body::Frame;
use hyper_util::rt::TokioIo;
use libcfd::{
    Body, EdgeConnector, EdgeOptions, HttpOrigin, HttpResponder, NamedTunnel, Origin, Request,
    Response, Stream, StreamOrigin, Transport, Tunnel, WebSocketConnection, WebSocketResponder,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_util::compat::{FuturesAsyncReadCompatExt, TokioAsyncReadCompatExt};
use tokio_util::io::{ReaderStream, StreamReader};

const USAGE: &str = "\
libcfd - lightweight named Cloudflare Tunnel client

USAGE:
  libcfd --token-file <FILE> [--origin <HTTP-URL>]

OPTIONS:
  --token-file <FILE>   dashboard connector token text file (never pass token on command line)
  --origin <HTTP-URL>   local HTTP/WebSocket origin (default: http://127.0.0.1:8080)
  -h, --help            show this help

The CLI uses HTTP/2 to connect to Cloudflare, retries failed connections automatically,
and forwards HTTP and WebSocket traffic to the local origin. Press Ctrl-C to stop.
";

struct Arguments {
    token_file: String,
    origin: String,
}

fn parse_arguments() -> Result<Option<Arguments>, String> {
    let mut args = env::args().skip(1);
    let mut token_file = None;
    let mut origin = String::from("http://127.0.0.1:8080");
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => return Ok(None),
            "--token-file" => token_file = Some(next_value(&mut args, "--token-file")?),
            "--origin" => origin = next_value(&mut args, "--origin")?,
            _ => return Err(format!("unknown option: {arg}")),
        }
    }
    let token_file = token_file.ok_or("provide --token-file")?;
    validate_origin(&origin)?;
    Ok(Some(Arguments { token_file, origin }))
}

fn next_value(args: &mut impl Iterator<Item = String>, option: &str) -> Result<String, String> {
    args.next()
        .filter(|value| !value.starts_with('-'))
        .ok_or_else(|| format!("{option} requires a value"))
}

fn validate_origin(origin: &str) -> Result<(), String> {
    let uri: http::Uri = origin
        .parse()
        .map_err(|error| format!("invalid origin URL: {error}"))?;
    if uri.scheme_str() != Some("http") || uri.authority().is_none() {
        return Err("origin must be an http:// URL with a host".into());
    }
    Ok(())
}

struct HttpProxy {
    origin: Arc<str>,
}

impl HttpProxy {
    fn target_path(&self, request: &Request) -> String {
        let origin: http::Uri = self
            .origin
            .parse()
            .expect("origin URL validated at startup");
        let prefix = origin.path().trim_end_matches('/');
        let path = request
            .uri
            .path_and_query()
            .map_or("/", http::uri::PathAndQuery::as_str);
        format!("{prefix}{path}")
    }
}

impl HttpOrigin for HttpProxy {
    fn handle(&self, request: Request, respond: HttpResponder) {
        let origin = self.origin.clone();
        let target_path = self.target_path(&request);
        tokio::spawn(async move {
            let origin_uri: http::Uri = origin.parse().expect("origin URL validated at startup");
            let authority = origin_uri.authority().expect("validated origin has a host");
            let address = (authority.host(), authority.port_u16().unwrap_or(80));
            let socket = match TcpStream::connect(address).await {
                Ok(socket) => socket,
                Err(error) => {
                    return respond.fail(format!("connect to local HTTP origin: {error}"));
                }
            };
            let (mut sender, connection) =
                match hyper::client::conn::http1::handshake(TokioIo::new(socket)).await {
                    Ok(connection) => connection,
                    Err(error) => {
                        return respond.fail(format!("start local HTTP connection: {error}"));
                    }
                };
            tokio::spawn(async move {
                if let Err(error) = connection.await {
                    tracing::debug!("local HTTP origin connection ended: {error}");
                }
            });

            let stream = ReaderStream::new(request.body.compat()).map_ok(Frame::data);
            let body = StreamBody::new(stream);
            let mut builder = hyper::Request::builder()
                .method(request.method)
                .uri(target_path)
                .header(HOST, authority.as_str())
                .header(CONNECTION, "close");
            for (name, value) in &request.headers {
                if is_hop_by_hop(name) || *name == HOST {
                    continue;
                }
                builder = builder.header(name.clone(), value.clone());
            }
            let outgoing = match builder.body(body) {
                Ok(request) => request,
                Err(error) => {
                    return respond.fail(format!("invalid local HTTP origin request: {error}"));
                }
            };
            let upstream = match sender.send_request(outgoing).await {
                Ok(response) => response,
                Err(error) => {
                    return respond.fail(format!("local HTTP origin request failed: {error}"));
                }
            };
            let (parts, upstream_body) = upstream.into_parts();
            let mut headers = http::HeaderMap::new();
            for (name, value) in &parts.headers {
                if !is_hop_by_hop(name) {
                    headers.append(name.clone(), value.clone());
                }
            }
            let body = upstream_body.into_data_stream().map_err(io::Error::other);
            let body = StreamReader::new(body).compat();
            respond.send(Response::new(
                parts.status,
                headers,
                Body::from_reader(body),
            ));
        });
    }
}

fn is_hop_by_hop(name: &http::header::HeaderName) -> bool {
    matches!(
        name.as_str(),
        "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "te"
            | "trailer"
            | "transfer-encoding"
            | "upgrade"
    )
}

struct WebSocketProxy {
    origin: Arc<str>,
}

impl StreamOrigin<WebSocketResponder> for WebSocketProxy {
    fn connect(&self, request: Request, respond: WebSocketResponder) {
        let origin = self.origin.clone();
        tokio::spawn(async move {
            match open_websocket(&origin, request).await {
                Ok(connection) => respond.upgrade(connection),
                Err(error) => respond.fail(error),
            }
        });
    }
}

async fn open_websocket(origin: &str, request: Request) -> Result<WebSocketConnection, String> {
    let uri: http::Uri = origin
        .parse()
        .map_err(|error| format!("invalid websocket origin: {error}"))?;
    let authority = uri.authority().ok_or("origin URL has no host")?;
    let host = authority.host();
    let port = authority.port_u16().unwrap_or(80);
    let address = (host, port);
    let mut socket = TcpStream::connect(address)
        .await
        .map_err(|error| format!("connect to websocket origin {host}:{port}: {error}"))?;
    let path = request
        .uri
        .path_and_query()
        .map_or("/", http::uri::PathAndQuery::as_str);
    let mut handshake = format!(
        "{} {path} HTTP/1.1\r\nHost: {authority}\r\n",
        request.method
    );
    for (name, value) in &request.headers {
        if *name == HOST || *name == CONNECTION || *name == UPGRADE {
            continue;
        }
        let value = value
            .to_str()
            .map_err(|_| format!("invalid websocket header value for {name}"))?;
        handshake.push_str(name.as_str());
        handshake.push_str(": ");
        handshake.push_str(value);
        handshake.push_str("\r\n");
    }
    handshake.push_str("Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n");
    socket
        .write_all(handshake.as_bytes())
        .await
        .map_err(|error| format!("write websocket handshake: {error}"))?;

    let mut response_bytes = Vec::with_capacity(1024);
    let mut byte = [0u8; 1];
    while response_bytes.len() < 64 * 1024 {
        if socket
            .read_exact(&mut byte)
            .await
            .map_err(|error| format!("read websocket handshake: {error}"))?
            != 1
        {
            return Err("websocket origin closed during handshake".into());
        }
        response_bytes.push(byte[0]);
        if response_bytes.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    if !response_bytes.ends_with(b"\r\n\r\n") {
        return Err("websocket origin response headers exceed 64 KiB".into());
    }
    let response_text = std::str::from_utf8(&response_bytes)
        .map_err(|error| format!("websocket origin returned invalid headers: {error}"))?;
    let mut lines = response_text[..response_text.len() - 4].split("\r\n");
    let status = lines
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .ok_or("malformed websocket origin status line")?
        .parse::<u16>()
        .map_err(|error| format!("invalid websocket origin status: {error}"))?;
    if status != 101 {
        return Err(format!(
            "websocket origin rejected upgrade with HTTP {status}"
        ));
    }
    let mut headers = http::HeaderMap::new();
    for line in lines {
        let (name, value) = line
            .split_once(':')
            .ok_or("malformed websocket origin response header")?;
        let name = http::header::HeaderName::from_bytes(name.trim().as_bytes())
            .map_err(|error| format!("invalid websocket response header name: {error}"))?;
        let value = http::header::HeaderValue::from_str(value.trim())
            .map_err(|error| format!("invalid websocket response header value: {error}"))?;
        headers.append(name, value);
    }
    Ok(WebSocketConnection {
        response: Response::new(
            http::StatusCode::SWITCHING_PROTOCOLS,
            headers,
            Body::empty(),
        ),
        origin: Stream::from_io(socket.compat()),
    })
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let arguments = match parse_arguments() {
        Ok(Some(arguments)) => arguments,
        Ok(None) => {
            println!("{USAGE}");
            return Ok(());
        }
        Err(error) => {
            eprintln!("error: {error}\n\n{USAGE}");
            std::process::exit(2);
        }
    };
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .init();

    let token = std::fs::read_to_string(&arguments.token_file)?;
    let tunnel = NamedTunnel::from_token(token.trim())?;
    let origin = Arc::<str>::from(arguments.origin);
    let proxy = HttpProxy {
        origin: origin.clone(),
    };
    let websocket = WebSocketProxy {
        origin: origin.clone(),
    };
    let local_origin = Origin::http(proxy).with_websocket(websocket);
    let configuration_json = serde_json::json!({
        "ingress": [{"hostname": "", "service": origin.as_ref()}],
        "warp-routing": {},
    })
    .to_string()
    .into_bytes();
    let connector = EdgeConnector::new(EdgeOptions {
        transport: Transport::H2,
        configuration_json,
        ..EdgeOptions::default()
    });

    eprintln!("Starting named tunnel over HTTP/2; local origin is configured.");
    eprintln!("Press Ctrl-C to disconnect.");
    connector
        .run(Tunnel::named(tunnel), local_origin, async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn origin_must_be_a_local_http_url() {
        assert!(validate_origin("http://127.0.0.1:8000").is_ok());
        assert!(validate_origin("https://127.0.0.1:8000").is_err());
        assert!(validate_origin("relative/path").is_err());
    }

    #[test]
    fn strips_hop_by_hop_headers_for_http_proxying() {
        assert!(is_hop_by_hop(&CONNECTION));
        assert!(is_hop_by_hop(&UPGRADE));
        assert!(!is_hop_by_hop(&http::header::CONTENT_TYPE));
    }
}
