# libcfd

[![crates.io](https://img.shields.io/crates/v/libcfd.svg)](https://crates.io/crates/libcfd)
[![docs.rs](https://img.shields.io/docsrs/libcfd)](https://docs.rs/libcfd)
[![license](https://img.shields.io/crates/l/libcfd.svg)](LICENSE)

A Cloudflare Tunnel client library, with an optional lightweight CLI for Windows and Linux x64.

The library connects to the Cloudflare edge and serves tunnel traffic through handlers in your own process, so you don't need to run `cloudflared` alongside your application. The CLI is a minimal named-tunnel runner for forwarding HTTP and WebSocket traffic to a local HTTP origin over HTTP/2.

- Quick tunnels (`*.trycloudflare.com`) and named tunnels (credentials file or connector token)
- QUIC and HTTP/2 edge transports, with automatic fallback
- HTTP, WebSocket and TCP origins
- Reconnection with exponential backoff and graceful shutdown
- Optional [axum](https://crates.io/crates/axum) integration

## Installation

```toml
[dependencies]
libcfd = "0.3"
http = "1"
tokio = { version = "1", features = ["macros", "rt-multi-thread", "signal"] }
```

libcfd runs on [Tokio](https://tokio.rs). Your application must provide a Tokio runtime with I/O and time enabled. Request and response types come from the [`http`](https://crates.io/crates/http) crate.

## Quick start

Expose an HTTP handler on a temporary public URL:

```rust,no_run
use libcfd::{
    Body, HttpOrigin, HttpResponder, QuickTunnelOptions, Request, Response, RunOptions,
    create_quick_tunnel, run_quick_tunnel,
};

struct Hello;

impl HttpOrigin for Hello {
    fn handle(&self, _request: Request, respond: HttpResponder) {
        respond.send(Response::new(
            http::StatusCode::OK,
            http::HeaderMap::new(),
            Body::from_bytes(b"hello from libcfd".to_vec()),
        ));
    }
}

#[tokio::main]
async fn main() -> Result<(), libcfd::Error> {
    let tunnel = create_quick_tunnel(&QuickTunnelOptions::default()).await?;
    println!("listening on {}", tunnel.url());

    let shutdown = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    run_quick_tunnel(tunnel, Hello, shutdown, &RunOptions::default()).await
}
```

For named tunnels, WebSocket/TCP origins or transport selection, use `EdgeConnector`:

```rust,ignore
use libcfd::{EdgeConnector, EdgeOptions, NamedTunnel, Origin, Tunnel};

let tunnel = NamedTunnel::from_credentials_file("credentials.json")?;
let origin = Origin::http(MyHttp).with_websocket(MyWebSocket).with_tcp(MyTcp);

EdgeConnector::new(EdgeOptions::default())
    .run(Tunnel::named(tunnel), origin, shutdown)
    .await?;
```

More complete programs are in [`crates/libcfd/examples`](crates/libcfd/examples):

| Example | Description |
|---|---|
| `quick_tunnel` | Quick tunnel over QUIC |
| `h2_tunnel` | Quick tunnel over HTTP/2 |
| `origin_ws_tcp` | WebSocket and TCP echo origins |
| `axum_tunnel` | Serve an axum `Router` (requires `axum-origin`) |
| `named_tunnel` | Named tunnel from a credentials file or token |

```sh
cargo run -p libcfd --example quick_tunnel
```

## CLI

The lightweight CLI uses named tunnels and the HTTP/2 edge transport. It forwards HTTP requests and WebSocket upgrades to one local HTTP origin and reconnects automatically. Provide the dashboard connector token in a text file; it is never placed in shell history or process arguments.

```powershell
# Windows: download libcfd.exe from the libcfd-windows-x64 artifact in the Windows CLI workflow.
.\libcfd.exe --token-file .\tunnel-token.txt --origin http://127.0.0.1:8080
```

```bash
# Linux: download libcfd-linux-x64.tar.gz from the libcfd-linux-x64 artifact in the Linux CLI workflow.
tar -xzf libcfd-linux-x64.tar.gz
./libcfd --token-file ./tunnel-token.txt --origin http://127.0.0.1:8080
```

The connector maintains four independently retried edge connections (indices 0–3), so a single connection failure does not interrupt the others. Edge selection is best effort; network restrictions or edge availability may still cause a degraded tunnel.

The workflows build the Windows x64 executable and publish it as the `libcfd-windows-x64` artifact (retained for 14 days; it also contains `install-windows.ps1`), and the Linux x64 binary as the `libcfd-linux-x64` artifact (a gzipped tarball, also retained for 14 days). The CLI does not enable QUIC, quick tunnels, TCP origins, credentials JSON files, or axum integration. Use the Rust library for those features.

### Auto-start install script

`install-windows.ps1` is the counterpart of `cloudflared service install` (its interactive text is Simplified Chinese). Run it with **no parameters** from an elevated 64-bit PowerShell to open the management menu:

- `[1]` interactive install / upgrade — prompts for everything, accepts paths typed or **dragged into the window**, executable may have **any file name** (`libcfd.exe`, `cf_file_server.exe`, ...)
- `[2]` restart the connector — stops the scheduled task and any lingering processes, starts it again, and verifies it comes back up
- `[3]` uninstall — detects installed tasks automatically
- `[4]` exit

Installation stores the connector token in an ACL-restricted file (SYSTEM and Administrators only, never on a command line), registers a scheduled task that starts the connector at system boot as SYSTEM with automatic restart, writes an `install-manifest.json`, and starts it immediately:

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force

# interactive: management menu, then step-by-step prompts (drag & drop supported)
.\install-windows.ps1

# unattended: supplying -ExePath disables all prompts
.\install-windows.ps1 -ExePath 'C:\apps\cf_file_server.exe' -TokenFile 'C:\apps\my-token.txt' -Origin http://127.0.0.1:3000

# direct uninstall without the menu
.\install-windows.ps1 -Uninstall
```

Defaults: install directory = the executable's directory, task name = the executable's base name (or the existing matching task on re-install), origin = `http://127.0.0.1:8080`.

## Writing origins

Origin handlers are synchronous and must not block. Each request comes with a single-use responder. Either respond right away, or move the responder into a task you spawn and respond from there:

```rust,ignore
impl HttpOrigin for MyOrigin {
    fn handle(&self, request: Request, respond: HttpResponder) {
        tokio::spawn(async move {
            let response = build_response(request).await;
            respond.send(response);
        });
    }
}
```

If a responder is dropped without sending anything, the request fails with an error. The `AxumOrigin` adapter already does this scheduling for you, but it supports HTTP only, not WebSocket or TCP.

## Feature flags

| Feature | Default | Description |
|---|:---:|---|
| `quick-tunnel` | ✓ | Quick tunnels via trycloudflare.com |
| `named-tunnel` | ✓ | Named tunnels from credentials files or connector tokens |
| `quic-edge` | ✓ | QUIC transport using quinn (pure Rust) |
| `h2-edge` | ✓ | HTTP/2 transport |
| `quic-edge-quiche` | | QUIC transport using quiche (BoringSSL); replaces quinn when enabled |
| `axum-origin` | | `AxumOrigin` adapter for axum routers |

Automatic QUIC-to-HTTP/2 fallback (`Transport::Auto`) requires both transports. The quiche backend needs cmake and libclang to build BoringSSL.

## Shutdown

The run futures take a shutdown future. When it resolves, libcfd unregisters from the edge, drains in-flight requests within `grace_period`, and closes its connections. Dropping the run future instead closes connections immediately without draining. Tasks you spawned for origin work are not cancelled.

## Security

- `Debug` output of tunnel credentials redacts secrets. Serialized credentials and raw fields still contain them, so keep them out of logs.
- libcfd emits diagnostics through [`tracing`](https://crates.io/crates/tracing) and never installs a global subscriber.
- Edge connections trust the system CA bundle (on Linux and other Unix-like systems), the bundled Cloudflare origin roots, and an optional extra CA from `EdgeOptions::ca_cert_pem`. Quick-tunnel creation uses the bundled `webpki-roots`.

## Crates

| Crate | Description |
|---|---|
| [`libcfd`](https://crates.io/crates/libcfd) | Tunnel, edge and origin APIs |
| [`libcfd-rpc`](https://crates.io/crates/libcfd-rpc) | Cap'n Proto RPC used for tunnel registration. Most users don't need to depend on it directly. |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for build, test and live-test instructions.

## License

Licensed under the [Apache License, Version 2.0](LICENSE). libcfd is an independent implementation and is not affiliated with Cloudflare.
