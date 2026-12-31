//! A kernel on a Jupyter server, somewhere else: REST for its life, one websocket for
//! its messages.
//!
//! The point of a kernel over there is that it outlives a closed laptop. So a lost
//! connection is picked up again (the server keeps the messages meanwhile), and leaving
//! the notebook leaves the kernel running: connecting again finds it.

use super::wire::Message;
use super::{Channel, Events, KernelEventKind};
use anyhow::{Context, Result, anyhow, bail};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::sync::{Arc, LazyLock};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio::task::AbortHandle;
use tokio::time::{Instant, sleep, timeout};
use tokio_rustls::rustls;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::{self, Bytes};
use url::Url;

/// How long a lost connection is tried again before the kernel counts as gone.
const GIVE_UP: Duration = Duration::from_secs(30 * 60);

trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Stream for T {}
type Socket = WebSocketStream<Box<dyn Stream>>;

/// A Jupyter server. The token stays in here: it is in no message, error or file.
#[derive(Clone)]
pub struct Server {
    base: Url,
    token: Option<String>,
}

/// The kernel to use there.
#[derive(Clone)]
pub enum Which {
    /// start one from this kernelspec
    New(String),
    /// one that runs already
    Running(String),
}

#[derive(Clone)]
pub struct Target {
    pub server: Server,
    pub which: Which,
    pub name: String,
    pub display_name: String,
    pub language: String,
    /// who uses it, for one that runs
    pub note: Option<String>,
}

impl Server {
    /// From the address in the browser or in `jupyter server`'s output.
    pub fn parse(address: &str) -> Result<Server> {
        let address = address.trim();
        let address = if address.contains("://") {
            address.to_string()
        } else {
            format!("http://{address}")
        };
        let mut base = Url::parse(&address).map_err(|_| anyhow!("that is not an address"))?;
        if !matches!(base.scheme(), "http" | "https") || base.host_str().is_none() {
            bail!("the address must start with http:// or https://");
        }
        let token = base.query_pairs().find(|(k, _)| k == "token");
        let token = token.map(|(_, v)| v.into_owned());
        // `/user/me/lab/tree/x.ipynb` → `/user/me/`
        let is_page = |part: &&str| matches!(*part, "lab" | "tree" | "notebooks" | "doc" | "api");
        let path: Vec<&str> = base.path().split('/').filter(|p| !p.is_empty()).collect();
        let end = path.iter().position(is_page).unwrap_or(path.len());
        let path: String = path[..end].iter().map(|p| format!("/{p}")).collect();
        base.set_path(&(path + "/"));
        base.set_query(None);
        base.set_fragment(None);
        Ok(Server { base, token })
    }

    pub fn host(&self) -> &str {
        self.base.host_str().unwrap_or("")
    }

    fn authorization(&self) -> Option<String> {
        self.token.as_ref().map(|t| format!("token {t}"))
    }

    async fn call(&self, method: &'static str, path: &str, body: Option<Value>) -> Result<Value> {
        let url = self.base.join(path)?.to_string();
        let auth = self.authorization();
        let host = self.host().to_string();
        tokio::task::spawn_blocking(move || {
            let mut request = tungstenite::http::Request::builder()
                .method(method)
                .uri(url);
            if let Some(auth) = auth {
                request = request.header("Authorization", auth);
            }
            let answer = match body {
                Some(body) => HTTP.run(
                    request
                        .header("Content-Type", "application/json")
                        .body(body.to_string())?,
                ),
                None => HTTP.run(request.body(())?),
            };
            let mut answer = answer.map_err(|e| anyhow!("could not reach {host}: {e}"))?;
            let text = answer.body_mut().read_to_string().unwrap_or_default();
            match answer.status().as_u16() {
                200..300 => Ok(serde_json::from_str(&text).unwrap_or(Value::Null)),
                401 | 403 => {
                    bail!("{host} wants a valid token: use the whole address, with ?token=…")
                }
                404 => bail!("not found on {host}"),
                status => {
                    let error: Value = serde_json::from_str(&text).unwrap_or_default();
                    let why = error["message"].as_str().unwrap_or("no reason given");
                    bail!("{host} answered with an error ({status}): {why}")
                }
            }
        })
        .await?
    }

    /// Everything a notebook could use there: kernels that run, then ones to start.
    pub async fn targets(&self) -> Result<Vec<Target>> {
        let specs = self.call("GET", "api/kernelspecs", None).await?;
        let running = self.call("GET", "api/kernels", None).await?;
        let sessions = self.call("GET", "api/sessions", None).await?;
        let spec = |name: &str| &specs["kernelspecs"][name]["spec"];
        let field = |name: &str, key: &str, default: &str| {
            spec(name)[key].as_str().unwrap_or(default).to_string()
        };
        let target = |name: &str, which: Which| Target {
            server: self.clone(),
            which,
            name: name.to_string(),
            display_name: field(name, "display_name", name),
            language: field(name, "language", "python"),
            note: None,
        };
        let mut targets = Vec::new();
        for kernel in running.as_array().into_iter().flatten() {
            let (Some(id), Some(name)) = (kernel["id"].as_str(), kernel["name"].as_str()) else {
                continue;
            };
            let mut target = target(name, Which::Running(id.into()));
            let mut sessions = sessions.as_array().into_iter().flatten();
            let session = sessions.find(|s| s["kernel"]["id"] == id);
            let user = session
                .and_then(|s| s["name"].as_str())
                .filter(|n| !n.is_empty());
            let state = kernel["execution_state"].as_str().unwrap_or("running");
            target.note = Some(user.unwrap_or(state).to_string());
            targets.push(target);
        }
        let mut names: Vec<&String> = specs["kernelspecs"]
            .as_object()
            .map(|s| s.keys().collect())
            .unwrap_or_default();
        names.sort_by_key(|name| specs["default"] != **name);
        targets.extend(names.iter().map(|n| target(n, Which::New(n.to_string()))));
        Ok(targets)
    }
}

/// Certificates the system trusts, so a company's own servers work too.
static ROOTS: LazyLock<Vec<rustls::pki_types::CertificateDer<'static>>> =
    LazyLock::new(|| rustls_native_certs::load_native_certs().certs);

/// Deprecated for lack of post-quantum ciphers; the other provider, aws-lc, is a big C
/// library to build. (Nor may ureq bring it in: its "rustls" feature does.)
#[allow(deprecated)]
static CRYPTO: LazyLock<Arc<rustls::crypto::CryptoProvider>> =
    LazyLock::new(|| Arc::new(rustls::crypto::ring::default_provider()));

pub fn tls() -> ureq::tls::TlsConfig {
    use ureq::tls::{Certificate, RootCerts, TlsConfig};
    let roots = ROOTS.iter().map(|c| Certificate::from_der(c).to_owned());
    TlsConfig::builder()
        .unversioned_rustls_crypto_provider(CRYPTO.clone())
        .root_certs(RootCerts::Specific(Arc::new(roots.collect())))
        .build()
}

static HTTP: LazyLock<ureq::Agent> = LazyLock::new(|| {
    let config = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(20)))
        .http_status_as_error(false)
        .proxy(None) // the websocket can't use one either
        .tls_config(tls());
    config.build().into()
});

impl Target {
    /// What `connect` calls it.
    pub fn id(&self) -> &str {
        match &self.which {
            Which::New(name) => name,
            Which::Running(id) => id,
        }
    }

    async fn open_socket(&self, kernel: &str, session: &str) -> Result<Socket> {
        let base = &self.server.base;
        let mut url = base.join(&format!("api/kernels/{kernel}/channels"))?;
        url.query_pairs_mut().append_pair("session_id", session);
        let host = self.server.host();
        let port = url.port_or_known_default().unwrap_or(80);
        let secure = url.scheme() == "https";
        let _ = url.set_scheme(if secure { "wss" } else { "ws" });
        let mut request = url.as_str().into_client_request()?;
        if let Some(auth) = self.server.authorization() {
            request.headers_mut().insert("Authorization", auth.parse()?);
        }
        let tcp = TcpStream::connect((host.trim_matches(['[', ']']), port)).await?;
        tcp.set_nodelay(true)?;
        let stream: Box<dyn Stream> = if secure {
            let mut roots = rustls::RootCertStore::empty();
            roots.add_parsable_certificates(ROOTS.iter().cloned());
            let config = rustls::ClientConfig::builder_with_provider(CRYPTO.clone())
                .with_safe_default_protocol_versions()?
                .with_root_certificates(roots)
                .with_no_client_auth();
            let name = rustls::pki_types::ServerName::try_from(host.to_string())?;
            let tls = tokio_rustls::TlsConnector::from(Arc::new(config));
            Box::new(tls.connect(name, tcp).await?)
        } else {
            Box::new(tcp)
        };
        // one output can be a big picture
        let config = WebSocketConfig::default()
            .max_message_size(None)
            .max_frame_size(None);
        let (socket, _) =
            tokio_tungstenite::client_async_with_config(request, stream, Some(config)).await?;
        Ok(socket)
    }
}

pub struct Remote {
    server: Server,
    kernel: String,
    /// we started it, so it is ours to stop
    ours: bool,
    outgoing: mpsc::UnboundedSender<String>,
    connection: AbortHandle,
}

impl Drop for Remote {
    fn drop(&mut self) {
        self.connection.abort();
    }
}

/// Start or join the kernel, and wait until it answers. `restart` makes one that already
/// runs forget everything.
pub async fn launch(
    target: &Target,
    restart: bool,
    session: &str,
    events: Events,
) -> Result<(Remote, Value)> {
    let server = target.server.clone();
    let (kernel, ours) = match &target.which {
        Which::New(name) => {
            let made = server
                .call("POST", "api/kernels", Some(json!({ "name": name })))
                .await?;
            let id = made["id"]
                .as_str()
                .context("the server started no kernel")?;
            (id.to_string(), true)
        }
        Which::Running(id) => {
            if restart {
                let path = format!("api/kernels/{id}/restart");
                server.call("POST", &path, None).await?;
            }
            (id.clone(), false)
        }
    };
    let (outgoing, queue) = mpsc::unbounded_channel();
    let mut connection = Connection {
        target: target.clone(),
        kernel: kernel.clone(),
        session: session.to_string(),
        queue,
        unsent: None,
        events,
    };
    let socket = target.open_socket(&kernel, session).await?;
    let (socket, info) = timeout(Duration::from_secs(60), handshake(socket, session))
        .await
        .context("the kernel does not answer (is it busy?)")??;
    let connection = tokio::spawn(async move { connection.run(socket).await }).abort_handle();
    let remote = Remote {
        server,
        kernel,
        ours,
        outgoing,
        connection,
    };
    Ok((remote, info))
}

async fn handshake(mut socket: Socket, session: &str) -> Result<(Socket, Value)> {
    // A busy kernel answers on the control channel, an old one only on the shell.
    for channel in [Channel::Control, Channel::Shell] {
        let ask = Message::new(session, "kernel_info_request", json!({}), None);
        socket.send(encode(channel, &ask).into()).await?;
    }
    while let Some(frame) = socket.next().await {
        if let Some((_, msg)) = decode(frame?)
            && msg.msg_type() == "kernel_info_reply"
        {
            return Ok((socket, msg.content));
        }
    }
    bail!("the server closed the connection")
}

impl Remote {
    pub fn send(&self, channel: Channel, msg: &Message) -> Result<()> {
        self.outgoing
            .send(encode(channel, msg))
            .map_err(|_| anyhow!("the kernel is gone"))
    }

    /// `then` is sent when that is done.
    pub fn interrupt(&self, then: &Message) {
        let server = self.server.clone();
        let path = format!("api/kernels/{}/interrupt", self.kernel);
        let (outgoing, then) = (self.outgoing.clone(), encode(Channel::Shell, then));
        tokio::spawn(async move {
            let _ = server.call("POST", &path, None).await;
            let _ = outgoing.send(then);
        });
    }

    /// End a kernel we started; leave one we only joined.
    pub async fn stop(&self) {
        self.connection.abort();
        if self.ours {
            let path = format!("api/kernels/{}", self.kernel);
            let _ = self.server.call("DELETE", &path, None).await;
        }
    }
}

/// Keeps the websocket going.
struct Connection {
    target: Target,
    kernel: String,
    session: String,
    queue: mpsc::UnboundedReceiver<String>,
    /// taken from the queue, but the connection broke before it went out
    unsent: Option<String>,
    events: Events,
}

impl Connection {
    async fn run(&mut self, mut socket: Socket) {
        loop {
            self.forward(&mut socket).await;
            match self.reconnect().await {
                Ok(again) => socket = again,
                Err(why) => {
                    self.events.send(KernelEventKind::Died(format!("{why:#}")));
                    return;
                }
            }
        }
    }

    /// Pass messages both ways until the connection breaks.
    async fn forward(&mut self, socket: &mut Socket) {
        // a connection can die without a word: ask for a sign of life
        let mut ping = tokio::time::interval(Duration::from_secs(20));
        let mut last_seen = Instant::now();
        loop {
            if let Some(msg) = self.unsent.take()
                && socket.send(msg.clone().into()).await.is_err()
            {
                self.unsent = Some(msg);
                return;
            }
            tokio::select! {
                frame = socket.next() => {
                    let Some(Ok(frame)) = frame else { return };
                    last_seen = Instant::now();
                    if let Some((channel, msg)) = decode(frame) {
                        self.receive(channel, msg);
                    }
                }
                Some(msg) = self.queue.recv() => self.unsent = Some(msg),
                _ = ping.tick() => {
                    let silent = last_seen.elapsed() > Duration::from_secs(60);
                    if silent || socket.send(tungstenite::Message::Ping(Bytes::new())).await.is_err() {
                        return;
                    }
                }
            }
        }
    }

    fn receive(&self, channel: Channel, msg: Message) {
        // the server tells us when the kernel died; it starts it again by itself
        let state = msg.content["execution_state"].as_str().unwrap_or("");
        let gone = msg.msg_type() == "status" && matches!(state, "restarting" | "dead");
        self.events.send(if gone {
            KernelEventKind::Died(format!("died on {}", self.target.server.host()))
        } else {
            KernelEventKind::Msg(channel, msg)
        });
    }

    async fn reconnect(&self) -> Result<Socket> {
        let host = self.target.server.host();
        let lost = Instant::now();
        let mut pause = Duration::from_millis(500);
        let mut told = false;
        while lost.elapsed() < GIVE_UP {
            let path = format!("api/kernels/{}", self.kernel);
            match self.target.server.call("GET", &path, None).await {
                Ok(_) => {
                    if let Ok(socket) = self.target.open_socket(&self.kernel, &self.session).await {
                        if told {
                            self.notice(format!("Connected to {host} again."));
                        }
                        return Ok(socket);
                    }
                }
                Err(e) if e.to_string().starts_with("not found") => bail!("is gone from {host}"),
                Err(_) => {}
            }
            if !told && lost.elapsed() > Duration::from_secs(2) {
                told = true;
                self.notice(format!(
                    "Lost the connection to {host}. The kernel goes on there; trying again…"
                ));
            }
            sleep(pause).await;
            pause = (pause * 2).min(Duration::from_secs(15));
        }
        bail!("can't be reached any more: no connection to {host}")
    }

    fn notice(&self, text: String) {
        self.events.send(KernelEventKind::Notice(text));
    }
}

fn encode(channel: Channel, msg: &Message) -> String {
    let channel = match channel {
        Channel::Shell => "shell",
        Channel::IoPub => "iopub",
        Channel::Stdin => "stdin",
        Channel::Control => "control",
    };
    json!({
        "channel": channel, "header": msg.header, "parent_header": msg.parent_header,
        "metadata": {}, "content": msg.content, "buffers": [],
    })
    .to_string()
}

fn decode(frame: tungstenite::Message) -> Option<(Channel, Message)> {
    let mut v: Value = match &frame {
        tungstenite::Message::Text(text) => serde_json::from_str(text).ok()?,
        // with binary buffers: their number, where each part starts, the JSON, the rest
        tungstenite::Message::Binary(b) => {
            let number = |i: usize| {
                let bytes = b.get(4 * i..4 * i + 4)?.try_into().ok()?;
                Some(u32::from_be_bytes(bytes) as usize)
            };
            let parts = number(0)?;
            let end = if parts > 1 { number(2)? } else { b.len() };
            serde_json::from_slice(b.get(number(1)?..end)?).ok()?
        }
        _ => return None,
    };
    let channel = match v["channel"].as_str()? {
        "shell" => Channel::Shell,
        "iopub" => Channel::IoPub,
        "stdin" => Channel::Stdin,
        "control" => Channel::Control,
        _ => return None,
    };
    let msg = Message {
        header: v["header"].take(),
        parent_header: v["parent_header"].take(),
        content: v["content"].take(),
    };
    Some((channel, msg))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        let check = |address: &str, base: &str, token: Option<&str>| {
            let server = Server::parse(address).unwrap();
            assert_eq!(server.base.as_str(), base);
            assert_eq!(server.token.as_deref(), token);
        };
        check(
            "http://gpu:8888/?token=abc",
            "http://gpu:8888/",
            Some("abc"),
        );
        check("gpu:8888/lab?token=a%2Bb", "http://gpu:8888/", Some("a+b"));
        check(
            "https://hub.example.org/user/me/lab/tree/a%20b.ipynb",
            "https://hub.example.org/user/me/",
            None,
        );
        assert!(Server::parse("ftp://x").is_err());
        assert!(Server::parse("").is_err());
    }

    #[test]
    fn binary_frames() {
        let json = br#"{"channel": "iopub", "header": {"msg_type": "comm_open"}, "content": {}}"#;
        let mut frame = Vec::new();
        for n in [2, 12, 12 + json.len() as u32] {
            frame.extend(n.to_be_bytes());
        }
        frame.extend(json);
        frame.extend(b"picture");
        let (channel, msg) = decode(tungstenite::Message::Binary(frame.into())).unwrap();
        assert_eq!((channel, msg.msg_type()), (Channel::IoPub, "comm_open"));
    }
}
