// Only the stand-ins of the tests need unsafe code.
#![cfg_attr(not(test), forbid(unsafe_code))]

#[cfg(all(test, target_os = "linux"))]
mod enif_stubs;
mod error;
mod request;
mod response;

use std::any::Any;
use std::num::NonZeroUsize;
use std::panic::AssertUnwindSafe;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use async_compression::tokio::bufread::GzipDecoder;
use error::NativeError;
use futures_util::future::{AbortHandle, Abortable};
use futures_util::stream::{self, BoxStream};
use futures_util::{FutureExt, Stream, StreamExt, TryStreamExt};
use lru::LruCache;
use request::{NativePoolConfig, NativeProxyConfig, NativeRequest};
use response::{NativeResponseMeta, RawHeaderValue};
use rustler::env::SavedTerm;
use rustler::types::binary::{Binary, NewBinary};
use rustler::{Atom, Encoder, Env, LocalPid, Monitor, OwnedEnv, ResourceArc, Term};
use serde_json::{Value, json};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt};
use tokio::sync::Notify;
use tokio::time::timeout;
use tokio_util::bytes::{Bytes, BytesMut};
use tokio_util::io::StreamReader;
use wreq::cookie::Jar;
use wreq::header::{
    ACCEPT_ENCODING, CONTENT_ENCODING, CONTENT_LENGTH, HeaderMap, HeaderName, HeaderValue,
    OrigHeaderMap,
};
use wreq::{Client, Method, Proxy};
use wreq_util::Profile;

rustler::atoms! {
    ok,
    error,
    cloaked_req_response,
    head,
    data,
    done
}

static RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("tokio runtime must initialize")
});

/// Sent when neither the request nor the profile has an `accept-encoding`. wreq
/// would leave out gzip, because it is built without its gzip decoder.
const DEFAULT_ACCEPT_ENCODING: HeaderValue = HeaderValue::from_static("zstd,gzip,deflate,br");

/// Cache key for a built `Client`. Proxy and source IP are applied per request
/// (wreq's connection pool keys on both, so connections are never shared across
/// them), so they stay out of the key. What remains is bounded by an LRU because
/// `connect_timeout_ms` is caller-controlled.
type ClientKey = (Option<String>, bool, u64);

const CLIENT_CACHE_CAP: usize = 128;

static CLIENT_CACHE: LazyLock<Mutex<LruCache<ClientKey, Client>>> = LazyLock::new(|| {
    Mutex::new(LruCache::new(
        NonZeroUsize::new(CLIENT_CACHE_CAP).expect("client cache capacity is non-zero"),
    ))
});

/// Opaque cookie jar resource held by the BEAM.
///
/// Wraps wreq's `Jar` (RFC 6265-compliant cookie store). Its `cookies-psl`
/// feature drops a cookie whose `Domain` is a public suffix (e.g. "com",
/// "co.uk", "github.io"), unless the suffix is the request host, such as
/// `localhost`: RFC 6265 section 5.3 step 5 then makes the cookie host-only.
/// The jar is automatically dropped when the Elixir term is garbage collected.
struct CookieJarResource {
    store: Arc<Jar>,
}

impl rustler::Resource for CookieJarResource {}

/// Opaque HTTP client resource held by the BEAM.
///
/// Wraps a fully built wreq `Client` with its own connection pool. The client
/// is automatically dropped when the Elixir term is garbage collected.
struct ClientResource {
    client: Client,
}

impl rustler::Resource for ClientResource {}

/// Aborts the request task when the calling process dies.
struct RequestCancellationResource(AbortHandle);

impl rustler::Resource for RequestCancellationResource {
    const IMPLEMENTS_DOWN: bool = true;

    fn down<'a>(&'a self, _env: Env<'a>, _pid: LocalPid, _monitor: Monitor) {
        self.0.abort();
    }
}

/// Size at which a chunk of a streamed body goes to Elixir without looking for
/// more ready data. HTTP/2 frames hold 16 KB and the decoders of wreq return
/// 4 KB at a time, so one message for each read would cost more than the copy.
const CHUNK_SIZE: usize = 64 * 1024;

/// What Elixir and the task of a streamed response share.
struct StreamControl {
    /// Holds one permit at most: Elixir asks for one chunk at a time.
    demand: Notify,
    /// The lock keeps a message from leaving after `close` returned.
    task: Mutex<AbortHandle>,
}

impl StreamControl {
    fn close(&self) {
        self.task.lock().unwrap_or_else(|e| e.into_inner()).abort();
    }
}

/// The Elixir side of a streamed response.
///
/// The task holds no reference to this resource. So the stream also ends when
/// the BEAM garbage-collects a response that nobody reads.
struct StreamResource(Arc<StreamControl>);

impl rustler::Resource for StreamResource {
    const IMPLEMENTS_DOWN: bool = true;

    fn down<'a>(&'a self, _env: Env<'a>, _pid: LocalPid, _monitor: Monitor) {
        self.0.close();
    }
}

impl Drop for StreamResource {
    fn drop(&mut self) {
        self.0.close();
    }
}

/// Sends the messages of one streamed response to the caller.
struct StreamSender {
    caller: LocalPid,
    token_env: OwnedEnv,
    token: SavedTerm,
    message_env: OwnedEnv,
    control: Arc<StreamControl>,
}

impl StreamSender {
    fn send(&mut self, message: impl for<'a> FnOnce(Env<'a>) -> Term<'a>) {
        let task = self.control.task.lock().unwrap_or_else(|e| e.into_inner());
        if task.is_aborted() {
            return;
        }
        // It fails when the caller is dead, and then the monitor ends the task.
        let _ = self.message_env.send_and_clear(&self.caller, |env| {
            let token = self
                .token_env
                .run(|token_env| self.token.load(token_env).in_env(env));
            (token, message(env))
        });
    }
}

fn get_or_build_client(
    emulation: Option<&str>,
    insecure_skip_verify: bool,
    connect_timeout_ms: u64,
) -> Result<Client, NativeError> {
    let key = (
        emulation.map(|s| s.to_string()),
        insecure_skip_verify,
        connect_timeout_ms,
    );

    {
        let mut cache = CLIENT_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(client) = cache.get(&key) {
            return Ok(client.clone());
        }
    }

    // Build with no lock held so a slow Client::build() never blocks other
    // cache users. A racing duplicate build is harmless: the loser is dropped.
    let client = build_client(emulation, insecure_skip_verify, connect_timeout_ms, None)?;

    let mut cache = CLIENT_CACHE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(existing) = cache.get(&key) {
        return Ok(existing.clone());
    }
    cache.put(key, client.clone());
    Ok(client)
}

fn parse_profile(name: &str) -> Result<Profile, NativeError> {
    serde_json::from_value(Value::String(name.to_string())).map_err(|reason| {
        NativeError::new(
            "invalid_request",
            "unknown emulation profile",
            json!({"reason": reason.to_string(), "value": name}),
        )
    })
}

fn build_client(
    emulation: Option<&str>,
    insecure_skip_verify: bool,
    connect_timeout_ms: u64,
    pool_idle_timeout_ms: Option<u64>,
) -> Result<Client, NativeError> {
    let mut builder = Client::builder()
        .pool_max_idle_per_host(20)
        .connect_timeout(Duration::from_millis(connect_timeout_ms));

    if let Some(ms) = pool_idle_timeout_ms {
        builder = builder.pool_idle_timeout(Some(Duration::from_millis(ms)));
    }

    if let Some(profile_name) = emulation {
        builder = builder.emulation(parse_profile(profile_name)?);
    } else {
        builder = builder.default_headers(HeaderMap::from_iter([(
            ACCEPT_ENCODING,
            DEFAULT_ACCEPT_ENCODING,
        )]));
    }

    if insecure_skip_verify {
        builder = builder.tls_cert_verification(false);
    }

    builder.build().map_err(|reason| {
        NativeError::new(
            "transport_error",
            "failed to build HTTP client",
            json!({"reason": reason.to_string(), "debug": format!("{reason:?}")}),
        )
    })
}

fn build_proxy(proxy_config: &NativeProxyConfig) -> Result<Proxy, NativeError> {
    let mut proxy = Proxy::all(proxy_config.url.as_str()).map_err(|reason| {
        NativeError::new(
            "invalid_request",
            "invalid proxy URL",
            json!({"reason": reason.to_string(), "url": &proxy_config.url}),
        )
    })?;

    if !proxy_config.headers.is_empty() {
        let mut headers = HeaderMap::new();

        for (name, value) in &proxy_config.headers {
            let header_name = HeaderName::from_bytes(name.as_bytes()).map_err(|reason| {
                NativeError::new(
                    "invalid_request",
                    "invalid proxy header name",
                    json!({"reason": reason.to_string(), "name": name}),
                )
            })?;
            let header_value = HeaderValue::from_bytes(&value.0).map_err(|reason| {
                NativeError::new(
                    "invalid_request",
                    "invalid proxy header value",
                    json!({"reason": reason.to_string(), "name": name}),
                )
            })?;

            headers.append(header_name, header_value);
        }

        proxy = proxy.custom_http_headers(headers);
    }

    Ok(proxy)
}

/// Creates a new empty cookie jar.
#[rustler::nif]
fn nif_create_cookie_jar() -> ResourceArc<CookieJarResource> {
    ResourceArc::new(CookieJarResource {
        store: Arc::new(Jar::default()),
    })
}

/// Builds a dedicated HTTP client with its own connection pool.
#[rustler::nif(schedule = "DirtyCpu")]
fn nif_new_pool<'a>(env: Env<'a>, config: NativePoolConfig) -> Term<'a> {
    build_client(
        config.emulation.as_deref(),
        config.insecure_skip_verify,
        config.connect_timeout_ms,
        config.pool_idle_timeout_ms,
    )
    .map(|client| ResourceArc::new(ClientResource { client }))
    .encode(env)
}

#[rustler::nif]
fn nif_perform_request<'a>(
    env: Env<'a>,
    request: NativeRequest,
    body: Option<Binary>,
    token: Term<'a>,
    cookie_jar: Option<ResourceArc<CookieJarResource>>,
    pool: Option<ResourceArc<ClientResource>>,
) -> Term<'a> {
    let caller = env.pid();
    let mut token_env = OwnedEnv::new();
    let saved_token = token_env.save(token);
    // Save the body term rather than copying its bytes here: for a refcounted
    // binary `save` (enif_make_copy) only bumps the reference count, so the
    // scheduler thread does O(1) work regardless of body size. The actual copy
    // into an owned Vec happens on the Tokio thread below.
    let saved_body = body.map(|b| token_env.save(b));
    let (abort_handle, abort_registration) = AbortHandle::new_pair();
    let cancellation = ResourceArc::new(RequestCancellationResource(abort_handle));
    let monitor = env.monitor(&cancellation, &caller);

    // Every path replies except an abort, which only a dead caller triggers.
    // Panics are caught here, so the caller waits without a timeout.
    let task = async move {
        // A `&mut` borrow keeps the future Send: OwnedEnv is Send, not Sync.
        let body_env = &mut token_env;
        let result = AssertUnwindSafe(async move {
            let body = saved_body.map(|saved| copy_body(body_env, &saved));
            execute_request_async(request, body, cookie_jar, pool).await
        })
        .catch_unwind()
        .await
        .unwrap_or_else(|payload| Err(panic_error(&*payload)));

        if let Some(monitor) = monitor {
            token_env.demonitor(&cancellation, &monitor);
        }

        let mut reply = |result| {
            token_env.send_and_clear(&caller, |env| {
                let token = saved_token.load(env);
                (
                    cloaked_req_response(),
                    token,
                    encode_request_result(env, result),
                )
            })
        };

        // A panic while encoding, such as a failed allocation for a large body,
        // leaves the env uncleared, so the token still loads for a short reply.
        if let Err(payload) = std::panic::catch_unwind(AssertUnwindSafe(|| reply(result))) {
            let _ = reply(Err(panic_error(&*payload)));
        }
    };

    RUNTIME.spawn(Abortable::new(task, abort_registration));

    ok().encode(env)
}

/// Starts a request whose body goes to the caller in chunks.
///
/// The caller gets `{token, {:head, meta}}`. After that, each call of
/// `nif_next_chunk` brings one `{token, {:data, chunk}}` or the last message,
/// `{token, :done}`. `{token, {:error, error}}` can take the place of each.
#[rustler::nif]
fn nif_open_stream<'a>(
    env: Env<'a>,
    request: NativeRequest,
    body: Option<Binary>,
    token: Term<'a>,
    cookie_jar: Option<ResourceArc<CookieJarResource>>,
    pool: Option<ResourceArc<ClientResource>>,
) -> (Atom, ResourceArc<StreamResource>) {
    let caller = env.pid();
    let token_env = OwnedEnv::new();
    let token = token_env.save(token);
    // The first message clears this env, so the task doesn't hold the request
    // body for as long as the response streams.
    let message_env = OwnedEnv::new();
    let saved_body = body.map(|b| message_env.save(b));
    let (abort_handle, abort_registration) = AbortHandle::new_pair();
    let control = Arc::new(StreamControl {
        demand: Notify::new(),
        task: Mutex::new(abort_handle),
    });
    let stream = ResourceArc::new(StreamResource(control.clone()));
    env.monitor(&stream, &caller);

    let mut sender = StreamSender {
        caller,
        token_env,
        token,
        message_env,
        control,
    };
    let task = async move {
        let result = AssertUnwindSafe(async {
            let body = saved_body.map(|saved| copy_body(&sender.message_env, &saved));
            stream_response(request, body, cookie_jar, pool, &mut sender).await
        })
        .catch_unwind()
        .await
        .unwrap_or_else(|payload| Err(panic_error(&*payload)));

        sender.send(|env| match result {
            Ok(()) => done().to_term(env),
            Err(native_error) => (error(), native_error).encode(env),
        });
    };

    RUNTIME.spawn(Abortable::new(task, abort_registration));

    (ok(), stream)
}

/// Asks for the next chunk of a streamed body.
#[rustler::nif]
fn nif_next_chunk(stream: ResourceArc<StreamResource>) -> Atom {
    stream.0.demand.notify_one();
    ok()
}

/// Ends a stream. The caller gets no message of it after this returns.
#[rustler::nif]
fn nif_close_stream(stream: ResourceArc<StreamResource>) -> Atom {
    stream.0.close();
    ok()
}

/// Copies a saved request body out of its env.
fn copy_body(env: &OwnedEnv, saved: &SavedTerm) -> Vec<u8> {
    env.run(|env| {
        saved
            .load(env)
            .decode::<Binary>()
            .expect("request body was saved as a binary")
            .as_slice()
            .to_vec()
    })
}

fn panic_error(payload: &(dyn Any + Send)) -> NativeError {
    let reason = payload
        .downcast_ref::<&str>()
        .copied()
        .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
        .unwrap_or_default();
    NativeError::new(
        "nif_panic",
        "request task panicked",
        json!({"reason": reason}),
    )
}

fn encode_request_result<'a>(
    env: Env<'a>,
    result: Result<(NativeResponseMeta, Vec<u8>), NativeError>,
) -> Term<'a> {
    match result {
        Ok((meta, body)) => {
            let body: Term = NewBinary::from_slice(env, &body).into();
            (ok(), meta, body).encode(env)
        }
        Err(native_error) => (error(), native_error).encode(env),
    }
}

/// The decoded body of a response.
struct ResponseBody {
    chunks: BoxStream<'static, std::io::Result<Bytes>>,
    receive_timeout: Duration,
    limit: u64,
    size: u64,
}

impl ResponseBody {
    /// Waits for data and appends it to `buffer`. Returns `false` at the end of
    /// the body, and `true` also for data that decodes to nothing yet. The
    /// timeout starts here, so the time between two reads, in which the
    /// consumer of a stream works, doesn't count.
    ///
    /// The buffer gets a copy, because a kept chunk would hold the whole read
    /// buffer it came in. A body in small pieces would take many times its size.
    async fn read(&mut self, buffer: &mut Vec<u8>) -> Result<bool, NativeError> {
        let message = "failed to read response body";
        let chunk = timeout(self.receive_timeout, self.chunks.next())
            .await
            .map_err(|_| timeout_error(message))?;
        let Some(chunk) = chunk.transpose().map_err(body_error)? else {
            return Ok(false);
        };

        self.size += chunk.len() as u64;
        if self.size > self.limit {
            return Err(NativeError::new(
                "invalid_request",
                "response body exceeds max_body_size",
                json!({"limit": self.limit}),
            ));
        }
        buffer.extend_from_slice(&chunk);
        Ok(true)
    }
}

/// What `gunzip` reads next.
enum Gunzip<R> {
    Start(R),
    Member(GzipDecoder<R>),
    End(R),
}

/// Decodes every member of a gzip body. An empty chunk stands for input without
/// output, such as a gzip header, so that it restarts the receive timeout too.
fn gunzip<R>(reader: R) -> impl Stream<Item = std::io::Result<Bytes>>
where
    R: AsyncBufRead + Unpin,
{
    stream::try_unfold(Gunzip::Start(reader), |state| async move {
        let (chunk, next) = match state {
            Gunzip::Start(mut reader) => {
                if reader.fill_buf().await?.is_empty() {
                    return Ok(None);
                }
                (Bytes::new(), Gunzip::Member(GzipDecoder::new(reader)))
            }
            Gunzip::Member(mut decoder) => {
                let mut chunk = BytesMut::with_capacity(CHUNK_SIZE);
                let read = decoder.read_buf(&mut chunk).now_or_never();
                let next = match read.transpose()? {
                    Some(0) => Gunzip::End(decoder.into_inner()),
                    Some(_) => Gunzip::Member(decoder),
                    None => {
                        decoder.get_mut().fill_buf().await?;
                        Gunzip::Member(decoder)
                    }
                };
                (chunk.freeze(), next)
            }
            Gunzip::End(mut reader) => {
                // Like browsers, ignore bytes after a member that start no other one.
                if reader.fill_buf().await?.first() != Some(&0x1f) {
                    return Ok(None);
                }
                (Bytes::new(), Gunzip::Member(GzipDecoder::new(reader)))
            }
        };
        Ok(Some((chunk, next)))
    })
}

async fn execute_request_async(
    request: NativeRequest,
    body: Option<Vec<u8>>,
    cookie_jar: Option<ResourceArc<CookieJarResource>>,
    pool: Option<ResourceArc<ClientResource>>,
) -> Result<(NativeResponseMeta, Vec<u8>), NativeError> {
    let (meta, mut body) = open_response(request, body, cookie_jar, pool).await?;
    let mut buffer = Vec::new();
    while body.read(&mut buffer).await? {}
    Ok((meta, buffer))
}

/// Sends the response to Elixir. It reads the body only on demand, so a slow
/// consumer slows the server down and nothing piles up here.
async fn stream_response(
    request: NativeRequest,
    body: Option<Vec<u8>>,
    cookie_jar: Option<ResourceArc<CookieJarResource>>,
    pool: Option<ResourceArc<ClientResource>>,
    sender: &mut StreamSender,
) -> Result<(), NativeError> {
    let (meta, mut body) = open_response(request, body, cookie_jar, pool).await?;
    sender.send(|env| (head(), meta).encode(env));

    sender.control.demand.notified().await;
    let mut more = Ok(true);
    while matches!(more, Ok(true)) {
        let mut chunk = Vec::new();
        more = body.read(&mut chunk).await;
        while matches!(more, Ok(true)) && chunk.len() < CHUNK_SIZE {
            let Some(ready) = body.read(&mut chunk).now_or_never() else {
                break;
            };
            more = ready;
        }

        if !chunk.is_empty() {
            sender.send(|env| {
                let chunk: Term = NewBinary::from_slice(env, &chunk).into();
                (data(), chunk).encode(env)
            });
            drop(chunk);
            sender.control.demand.notified().await;
        }
    }
    more.map(drop)
}

/// Sends the request and returns when the response headers are there.
async fn open_response(
    request: NativeRequest,
    body: Option<Vec<u8>>,
    cookie_jar: Option<ResourceArc<CookieJarResource>>,
    pool: Option<ResourceArc<ClientResource>>,
) -> Result<(NativeResponseMeta, ResponseBody), NativeError> {
    let client = match &pool {
        Some(p) => {
            if let Some(name) = &request.emulation {
                parse_profile(name)?;
            }
            p.client.clone()
        }
        None => get_or_build_client(
            request.emulation.as_deref(),
            request.insecure_skip_verify,
            request.connect_timeout_ms,
        )?,
    };

    let method = Method::from_bytes(request.method.as_bytes()).map_err(|reason| {
        NativeError::new(
            "invalid_request",
            "invalid HTTP method",
            json!({"reason": reason.to_string(), "value": request.method}),
        )
    })?;

    let mut builder = client.request(method, request.url.as_str());

    // Proxy and source IP are per-request: wreq's connection pool keys on both,
    // so the shared client never reuses a connection across proxies or source
    // IPs, and the client cache stays bounded under proxy/IP rotation.
    if let Some(ref proxy_config) = request.proxy {
        builder = builder.proxy(build_proxy(proxy_config)?);
    }

    if let Some(ref addr_str) = request.local_address {
        let addr: std::net::IpAddr = addr_str.parse().map_err(|_| {
            NativeError::new(
                "invalid_request",
                "invalid local_address",
                json!({"value": addr_str}),
            )
        })?;
        builder = builder.local_address(addr);
    }

    let needs_accept_encoding = !request.default_headers
        && !request
            .headers
            .iter()
            .any(|(name, _)| ACCEPT_ENCODING == name.as_str());
    for (name, value) in request.headers {
        builder = builder.header(name, value.0);
    }

    // The profile's default headers are the client's default headers. The
    // switch is per request, so a navigation and a fetch() share one client
    // and its connections, as they do in a browser.
    if !request.default_headers {
        builder = builder.default_headers(false);
    }
    if needs_accept_encoding {
        builder = builder.header(ACCEPT_ENCODING, DEFAULT_ACCEPT_ENCODING);
    }

    // wreq writes the listed headers first, in this order, and then the rest
    // in the order they had.
    if let Some(names) = request.header_order {
        let mut order = OrigHeaderMap::with_capacity(names.len());
        for name in names {
            order.insert(name);
        }
        builder = builder.orig_headers(order);
    }

    // wreq skips the jar when the caller set a Cookie header, and stores each
    // set-cookie against the URI it sent the request to.
    if let Some(jar) = cookie_jar {
        builder = builder.cookie_provider(jar.store.clone());
    }

    if let Some(body) = body {
        builder = builder.body(body);
    }

    let built = builder.build().map_err(|reason| {
        NativeError::new(
            "invalid_request",
            "invalid request",
            json!({"reason": reason.to_string()}),
        )
    })?;

    // wreq hands a URL that http::Uri rejects to the parser of browsers, which
    // can read another host from it than the one that the caller checked.
    let client_host = built.uri().host().unwrap_or_default();
    let client_host = client_host.trim_matches(['[', ']']);
    if !is_same_host(&request.host, client_host) {
        return Err(NativeError::new(
            "invalid_request",
            "the HTTP client reads another host from the url",
            json!({"url_host": request.host, "client_host": client_host}),
        ));
    }

    // Req's :receive_timeout. README.md states what it bounds.
    let receive_timeout = Duration::from_millis(request.receive_timeout_ms);
    let response = timeout(receive_timeout, client.execute(built))
        .await
        .map_err(|_| timeout_error("request execution failed"))?
        .map_err(|reason| transport_error("request execution failed", &reason))?;

    let status = response.status().as_u16();
    let limit = if status == 200 {
        request.max_body_size_bytes
    } else {
        request.max_other_body_size_bytes
    };
    let gzip = response
        .headers()
        .get(CONTENT_ENCODING)
        .is_some_and(|encoding| encoding.as_bytes().eq_ignore_ascii_case(b"gzip"));
    // Both describe the encoded body. wreq drops them for the encodings it decodes.
    let headers = response
        .headers()
        .iter()
        .filter(|(name, _)| !gzip || (*name != CONTENT_ENCODING && *name != CONTENT_LENGTH))
        .map(|(name, value)| (name.as_str().to_owned(), RawHeaderValue(value.clone())))
        .collect::<Vec<_>>();

    let chunks = response.bytes_stream().map_err(std::io::Error::other);
    let body = ResponseBody {
        chunks: if gzip {
            gunzip(StreamReader::new(chunks)).boxed()
        } else {
            chunks.boxed()
        },
        receive_timeout,
        limit: limit.unwrap_or(u64::MAX),
        size: 0,
    };
    Ok((NativeResponseMeta { status, headers }, body))
}

/// True when the host of the caller's URL and the host that wreq reads from it
/// name the same server. wreq writes a label with other letters than ASCII, also
/// a percent-encoded one, in Punycode. A label that turns into other ASCII, such
/// as fullwidth digits, was another host for the caller. A backslash ends the
/// host for wreq only.
fn is_same_host(url_host: &str, client_host: &str) -> bool {
    url_host.split('.').count() == client_host.split('.').count()
        && url_host
            .split('.')
            .zip(client_host.split('.'))
            .all(|(url, client)| {
                url.eq_ignore_ascii_case(client)
                    || (client.starts_with("xn--") && !url.contains('\\'))
            })
}

#[cfg(test)]
fn execute_request(
    request: NativeRequest,
    body: Option<Vec<u8>>,
    cookie_jar: Option<ResourceArc<CookieJarResource>>,
    pool: Option<ResourceArc<ClientResource>>,
) -> Result<(NativeResponseMeta, Vec<u8>), NativeError> {
    RUNTIME.block_on(execute_request_async(request, body, cookie_jar, pool))
}

fn timeout_error(message: &'static str) -> NativeError {
    NativeError::new("transport_error", message, json!({"kind": "timeout"}))
}

fn body_error(reason: std::io::Error) -> NativeError {
    let message = "failed to read response body";
    match reason.downcast::<wreq::Error>() {
        Ok(reason) => transport_error(message, &reason),
        Err(reason) => transport_error(message, &reason),
    }
}

fn transport_error(
    message: &'static str,
    reason: &(dyn std::error::Error + 'static),
) -> NativeError {
    let mut details = json!({"reason": reason.to_string(), "debug": format!("{reason:?}")});
    if let Some(kind) = transport_error_kind(reason) {
        details["kind"] = json!(kind);
    }
    NativeError::new("transport_error", message, details)
}

/// Names the failure classes Req retries under `retry: :safe_transient`:
/// `timeout`, `econnrefused` and `closed`, the reasons `Req.TransportError`
/// carries for the Finch adapter. Anything else stays unclassified.
fn transport_error_kind(error: &(dyn std::error::Error + 'static)) -> Option<&'static str> {
    use std::io::ErrorKind;

    if error
        .downcast_ref::<wreq::Error>()
        .is_some_and(wreq::Error::is_timeout)
    {
        return Some("timeout");
    }

    let mut source = Some(error);
    while let Some(err) = source {
        if let Some(proto) = err.downcast_ref::<wreq_proto::Error>()
            && (proto.is_incomplete_message() || proto.is_closed())
        {
            return Some("closed");
        }
        if let Some(io) = err.downcast_ref::<std::io::Error>() {
            match io.kind() {
                ErrorKind::ConnectionRefused => return Some("econnrefused"),
                ErrorKind::ConnectionReset
                | ErrorKind::ConnectionAborted
                | ErrorKind::BrokenPipe
                | ErrorKind::UnexpectedEof => return Some("closed"),
                _ => {}
            }
        }
        source = err.source();
    }

    None
}

fn on_load(env: Env, _info: Term) -> bool {
    // Starting one worker thread per core takes milliseconds, which the first
    // request would spend on a normal scheduler.
    LazyLock::force(&RUNTIME);

    env.register::<CookieJarResource>().is_ok()
        && env.register::<RequestCancellationResource>().is_ok()
        && env.register::<ClientResource>().is_ok()
        && env.register::<StreamResource>().is_ok()
}

rustler::init!("Elixir.CloakedReq.Native", load = on_load);

#[cfg(test)]
mod tests {
    use super::*;
    use crate::request::RawHeaderBytes;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::mpsc;
    use std::thread;
    use std::time::Duration as StdDuration;
    use wreq::Uri;
    use wreq::cookie::CookieStore;

    fn spawn_test_server(
        response_bytes: Vec<u8>,
        read_timeout_ms: u64,
    ) -> (String, mpsc::Receiver<Vec<u8>>, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("listener must bind");
        let addr = listener.local_addr().expect("local addr must be available");
        let (tx, rx) = mpsc::channel::<Vec<u8>>();

        let handle = thread::spawn(move || {
            let (mut stream, _) = listener
                .accept()
                .expect("server must accept one connection");
            stream
                .set_read_timeout(Some(StdDuration::from_millis(read_timeout_ms)))
                .expect("read timeout should be set");

            let mut request = Vec::new();
            let mut buffer = [0_u8; 2048];

            loop {
                match stream.read(&mut buffer) {
                    Ok(0) => break,
                    Ok(bytes) => request.extend_from_slice(&buffer[..bytes]),
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            || error.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(error) => panic!("server read failed: {error}"),
                }
            }

            tx.send(request).expect("request payload should be sent");
            stream
                .write_all(&response_bytes)
                .expect("response should be written");
            stream.flush().expect("response should flush");
        });

        (format!("http://{addr}/"), rx, handle)
    }

    fn base_request() -> NativeRequest {
        NativeRequest {
            method: "GET".to_string(),
            url: "http://127.0.0.1".to_string(),
            host: "127.0.0.1".to_string(),
            headers: vec![],
            header_order: None,
            receive_timeout_ms: 5_000,
            connect_timeout_ms: 30_000,
            proxy: None,
            emulation: None,
            default_headers: true,
            insecure_skip_verify: false,
            max_body_size_bytes: None,
            max_other_body_size_bytes: None,
            local_address: None,
        }
    }

    #[test]
    fn tells_a_respelled_host_from_another_one() {
        for (url_host, client_host) in [
            ("example.com", "example.com"),
            ("Example.COM", "example.com"),
            ("bücher.example", "xn--bcher-kva.example"),
            ("b%C3%BCcher.example", "xn--bcher-kva.example"),
            ("::1", "::1"),
        ] {
            assert!(is_same_host(url_host, client_host), "{url_host}");
        }

        for (url_host, client_host) in [
            ("127.0.0.1\\.shop.example", "127.0.0.1"),
            ("127.0.0.1\\", "127.0.0.1"),
            ("shop.xn--p1ai\\example", "shop.xn--p1ai"),
            ("%3127.0.0.1", "127.0.0.1"),
            ("１２７.0.0.1", "127.0.0.1"),
            ("127。0。0。1", "127.0.0.1"),
            ("ｌocalhost", "localhost"),
            ("", "example.com"),
        ] {
            assert!(!is_same_host(url_host, client_host), "{url_host}");
        }
    }

    #[test]
    fn rejects_unknown_emulation_profile() {
        let mut request = base_request();
        request.emulation = Some("unknown_browser".to_string());

        let result = execute_request(request, None, None, None);
        let err = result.expect_err("expected error");
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "unknown emulation profile");
    }

    #[test]
    fn rejects_invalid_http_method() {
        let mut request = base_request();
        request.method = "BAD METHOD".to_string();

        let result = execute_request(request, None, None, None);
        let err = result.expect_err("expected error");
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "invalid HTTP method");
    }

    #[test]
    fn rejects_invalid_header_value_as_invalid_request() {
        let mut request = base_request();
        request.headers = vec![("x-bad".to_string(), RawHeaderBytes(b"a\nb".to_vec()))];

        let err = execute_request(request, None, None, None).expect_err("expected error");
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "invalid request");
    }

    fn proxy_with_header_value(value: &[u8]) -> NativeProxyConfig {
        NativeProxyConfig {
            url: "http://127.0.0.1:8080".to_string(),
            headers: vec![("x-proxy".to_string(), RawHeaderBytes(value.to_vec()))],
        }
    }

    #[test]
    fn proxy_accepts_latin1_header_value() {
        assert!(build_proxy(&proxy_with_header_value(&[0xFC])).is_ok());
    }

    #[test]
    fn proxy_rejects_newline_in_header_value_as_invalid_request() {
        let Err(err) = build_proxy(&proxy_with_header_value(b"a\nb")) else {
            panic!("expected error");
        };
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "invalid proxy header value");
    }

    #[test]
    fn executes_local_http_request_successfully() {
        let response_body = "ok";
        let raw_response = format!(
            "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
            response_body.len(),
            response_body
        )
        .into_bytes();
        let (url, received_request, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;
        request.headers = vec![("x-demo".to_string(), RawHeaderBytes(b"1".to_vec()))];

        let (meta, body) =
            execute_request(request, None, None, None).expect("request should succeed");
        server.join().expect("server thread must join");

        assert_eq!(meta.status, 200);
        assert_eq!(body, b"ok");
        assert!(
            meta.headers
                .iter()
                .any(|(name, value)| name == "content-type" && value.0 == "text/plain")
        );

        let raw_request = received_request
            .recv_timeout(StdDuration::from_secs(1))
            .expect("must capture request");
        let request_text = String::from_utf8(raw_request).expect("request should be utf-8");
        assert!(request_text.starts_with("GET / HTTP/1.1"));
        assert!(request_text.contains("x-demo: 1"));
    }

    #[test]
    fn sends_body_to_local_http_server() {
        let response_body = "created";
        let raw_response = format!(
            "HTTP/1.1 201 Created\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
            response_body.len(),
            response_body
        )
        .into_bytes();
        let (url, received_request, server) = spawn_test_server(raw_response, 300);

        let mut request = base_request();
        request.method = "POST".to_string();
        request.url = url;

        let (meta, _body) = execute_request(request, Some(b"hello".to_vec()), None, None)
            .expect("request should succeed");
        server.join().expect("server thread must join");

        assert_eq!(meta.status, 201);
        let raw_request = received_request
            .recv_timeout(StdDuration::from_secs(1))
            .expect("must capture request");
        let request_text = String::from_utf8(raw_request).expect("request should be utf-8");
        assert!(request_text.starts_with("POST / HTTP/1.1"));
        assert!(request_text.contains("hello"));
    }

    #[test]
    fn returns_transport_error_on_receive_timeout() {
        let (url, _received_request, server) = {
            let listener = TcpListener::bind("127.0.0.1:0").expect("listener must bind");
            let addr = listener.local_addr().expect("local addr");
            let (tx, rx) = mpsc::channel::<Vec<u8>>();

            let handle = thread::spawn(move || {
                let (mut stream, _) = listener.accept().expect("server must accept");
                stream
                    .set_read_timeout(Some(StdDuration::from_millis(100)))
                    .expect("read timeout should be set");
                let mut request = Vec::new();
                let mut buffer = [0_u8; 1024];
                let _ = stream.read(&mut buffer).map(|bytes| {
                    request.extend_from_slice(&buffer[..bytes]);
                });
                tx.send(request).expect("request should be sent");
                thread::sleep(StdDuration::from_millis(350));
                let _ = stream.write_all(
                    b"HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok",
                );
                let _ = stream.flush();
            });

            (format!("http://{addr}/"), rx, handle)
        };

        let mut request = base_request();
        request.url = url;
        request.receive_timeout_ms = 50;

        let result = execute_request(request, None, None, None);
        server.join().expect("server thread must join");
        let error = result.expect_err("expected error");
        assert_eq!(error.type_name, "transport_error");
        assert_eq!(error.message, "request execution failed");
        assert_eq!(error.details["kind"], "timeout");
    }

    #[test]
    fn returns_econnrefused_kind_when_nothing_listens() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("listener must bind");
        let addr = listener.local_addr().expect("local addr");
        drop(listener);

        let mut request = base_request();
        request.url = format!("http://{addr}/");

        let error = execute_request(request, None, None, None).expect_err("expected error");
        assert_eq!(error.type_name, "transport_error");
        assert_eq!(error.details["kind"], "econnrefused");
    }

    #[test]
    fn returns_closed_kind_when_server_closes_before_responding() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("listener must bind");
        let addr = listener.local_addr().expect("local addr");
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("server must accept");
            let mut buffer = [0_u8; 1024];
            let _ = stream.read(&mut buffer);
        });

        let mut request = base_request();
        request.url = format!("http://{addr}/");

        let error = execute_request(request, None, None, None).expect_err("expected error");
        server.join().expect("server thread must join");
        assert_eq!(error.type_name, "transport_error");
        assert_eq!(error.details["kind"], "closed", "{:?}", error.details);
    }

    fn spawn_partial_body_server(hold_ms: u64) -> (String, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("listener must bind");
        let addr = listener.local_addr().expect("local addr");
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("server must accept");
            let mut buffer = [0_u8; 1024];
            let _ = stream.read(&mut buffer);
            let _ = stream.write_all(b"HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nok");
            let _ = stream.flush();
            thread::sleep(StdDuration::from_millis(hold_ms));
        });
        (format!("http://{addr}/"), server)
    }

    #[test]
    fn returns_timeout_kind_when_body_stalls_past_receive_timeout() {
        let (url, server) = spawn_partial_body_server(400);

        let mut request = base_request();
        request.url = url;
        request.receive_timeout_ms = 150;

        let error = execute_request(request, None, None, None).expect_err("expected error");
        server.join().expect("server thread must join");
        assert_eq!(error.message, "failed to read response body");
        assert_eq!(error.details["kind"], "timeout", "{:?}", error.details);
    }

    #[test]
    fn body_that_outlasts_receive_timeout_succeeds_while_chunks_keep_arriving() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("listener must bind");
        let addr = listener.local_addr().expect("local addr");
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("server must accept");
            let mut buffer = [0_u8; 1024];
            let _ = stream.read(&mut buffer);
            let _ = stream.write_all(b"HTTP/1.1 200 OK\r\ncontent-length: 60\r\n\r\n");
            for _ in 0..60 {
                thread::sleep(StdDuration::from_millis(20));
                let _ = stream.write_all(b"x");
                let _ = stream.flush();
            }
        });

        let mut request = base_request();
        request.url = format!("http://{addr}/");
        request.receive_timeout_ms = 1_000;

        let (meta, body) =
            execute_request(request, None, None, None).expect("request should succeed");
        server.join().expect("server thread must join");
        assert_eq!(meta.status, 200);
        assert_eq!(body, [b'x'; 60]);
    }

    #[test]
    fn returns_closed_kind_when_server_closes_mid_body() {
        let (url, server) = spawn_partial_body_server(0);

        let mut request = base_request();
        request.url = url;

        let error = execute_request(request, None, None, None).expect_err("expected error");
        server.join().expect("server thread must join");
        assert_eq!(error.message, "failed to read response body");
        assert_eq!(error.details["kind"], "closed", "{:?}", error.details);
    }

    #[test]
    #[ignore = "reaches thumbprint.me; run with task test:rust:external"]
    fn fingerprint_smoke_test_with_emulation() {
        let request = NativeRequest {
            method: "GET".to_string(),
            url: "https://thumbprint.me/api/v1/probe".to_string(),
            host: "thumbprint.me".to_string(),
            headers: vec![],
            header_order: None,
            receive_timeout_ms: 20_000,
            connect_timeout_ms: 30_000,
            proxy: None,
            emulation: Some("chrome_136".to_string()),
            default_headers: true,
            insecure_skip_verify: false,
            max_body_size_bytes: None,
            max_other_body_size_bytes: None,
            local_address: None,
        };

        let (meta, body) =
            execute_request(request, None, None, None).expect("fingerprint request should succeed");
        assert!(meta.status >= 200 && meta.status < 300);

        let payload: serde_json::Value =
            serde_json::from_slice(&body).expect("response body must be JSON");

        assert!(payload.get("ja4").and_then(|v| v.as_str()).is_some());
        assert!(payload.get("ja4_r").and_then(|v| v.as_str()).is_some());
    }

    #[test]
    fn rejects_response_body_exceeding_max_body_size() {
        let body = "x".repeat(200);
        let raw_response = format!(
            "HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
            body.len(),
            body
        )
        .into_bytes();
        let (url, _rx, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;
        request.max_body_size_bytes = Some(100);

        let result = execute_request(request, None, None, None);
        server.join().expect("server thread must join");

        let err = result.expect_err("expected error");
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "response body exceeds max_body_size");
    }

    #[test]
    fn accepts_response_body_within_max_body_size() {
        let body = "ok";
        let raw_response = format!(
            "HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
            body.len(),
            body
        )
        .into_bytes();
        let (url, _rx, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;
        request.max_body_size_bytes = Some(1024);

        let (meta, response_body) =
            execute_request(request, None, None, None).expect("request should succeed");
        server.join().expect("server thread must join");

        assert_eq!(meta.status, 200);
        assert_eq!(response_body, b"ok");
    }

    #[test]
    fn handles_empty_response_body() {
        let raw_response =
            b"HTTP/1.1 204 No Content\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".to_vec();
        let (url, _rx, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;

        let (meta, body) =
            execute_request(request, None, None, None).expect("request should succeed");
        server.join().expect("server thread must join");

        assert_eq!(meta.status, 204);
        assert!(body.is_empty());
    }

    #[test]
    fn accepts_body_at_exact_max_body_size_boundary() {
        let body = "x".repeat(100);
        let raw_response = format!(
            "HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
            body.len(),
            body
        )
        .into_bytes();
        let (url, _rx, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;
        request.max_body_size_bytes = Some(100);

        let (meta, response_body) = execute_request(request, None, None, None)
            .expect("request at exact limit should succeed");
        server.join().expect("server thread must join");

        assert_eq!(meta.status, 200);
        assert_eq!(response_body.len(), 100);
    }

    #[test]
    fn keeps_non_utf8_header_value_bytes() {
        let mut raw_response = Vec::new();
        raw_response.extend_from_slice(b"HTTP/1.1 200 OK\r\nx-binary: ");
        raw_response.extend_from_slice(&[0xff, 0xfe]);
        raw_response.extend_from_slice(b"\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok");
        let (url, _rx, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;

        let (meta, _body) =
            execute_request(request, None, None, None).expect("request should succeed");
        server.join().expect("server thread must join");

        let (_, value) = meta
            .headers
            .iter()
            .find(|(name, _)| name == "x-binary")
            .expect("x-binary header should exist");
        assert_eq!(value.0.as_bytes(), [0xff, 0xfe]);
    }

    // --- local_address tests ---

    #[test]
    fn rejects_invalid_local_address() {
        let mut request = base_request();
        request.local_address = Some("not-an-ip".to_string());

        let result = execute_request(request, None, None, None);
        let err = result.expect_err("expected error");
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "invalid local_address");
    }

    #[test]
    fn accepts_loopback_local_address() {
        let response_body = "ok";
        let raw_response = format!(
            "HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
            response_body.len(),
            response_body
        )
        .into_bytes();
        let (url, _rx, server) = spawn_test_server(raw_response, 200);

        let mut request = base_request();
        request.url = url;
        request.local_address = Some("127.0.0.1".to_string());

        let (meta, body) =
            execute_request(request, None, None, None).expect("request should succeed");
        server.join().expect("server thread must join");

        assert_eq!(meta.status, 200);
        assert_eq!(body, b"ok");
    }

    // --- Client cache tests ---

    #[test]
    fn client_cache_is_bounded_under_distinct_keys() {
        // connect_timeout_ms is caller-controlled and part of the key. Feed more
        // distinct values than the cap and confirm the LRU never grows past it,
        // so a malicious or accidental rotation cannot leak Clients forever.
        for i in 0..(CLIENT_CACHE_CAP + 50) {
            let _ = build_client(None, false, 900_000 + i as u64, None).map(|client| {
                let mut cache = CLIENT_CACHE.lock().unwrap_or_else(|e| e.into_inner());
                cache.put((None, false, 900_000 + i as u64), client);
            });
        }

        let len = CLIENT_CACHE.lock().unwrap_or_else(|e| e.into_inner()).len();
        assert!(
            len <= CLIENT_CACHE_CAP,
            "cache grew to {len}, expected at most {CLIENT_CACHE_CAP}"
        );
    }

    // --- Pool client tests ---
    //
    // The pool request path is proven in the Elixir e2e suite, which loads the
    // real NIF. ResourceArc::new::<ClientResource>() cannot be constructed under
    // cargo test (the resource type is only registered in on_load, which the
    // test harness never runs), so these tests stay on build_client and
    // nif_new_pool's error mapping.

    #[test]
    fn build_client_accepts_pool_idle_timeout() {
        let result = build_client(Some("chrome_136"), false, 30_000, Some(5_000));
        assert!(result.is_ok(), "pool client with idle timeout should build");
    }

    #[test]
    fn build_client_rejects_unknown_emulation_profile() {
        let result = build_client(Some("unknown_browser"), false, 30_000, None);
        let err = result.map(drop).expect_err("expected error");
        assert_eq!(err.type_name, "invalid_request");
        assert_eq!(err.message, "unknown emulation profile");
    }

    // --- Cookie domain safety tests ---

    /// Stores one `set-cookie` header from `uri` as a response does, and returns
    /// the `Domain` of each cookie the jar kept, `None` for a host-only cookie.
    fn jar_domains(header: &[u8], uri: &str) -> Vec<Option<String>> {
        let jar = Jar::default();
        let header = HeaderValue::from_bytes(header).expect("valid header value");
        let uri = uri.parse::<Uri>().expect("valid URI");
        jar.set_cookies(&mut std::iter::once(&header), &uri);
        jar.get_all()
            .map(|cookie| cookie.domain().map(str::to_owned))
            .collect()
    }

    #[test]
    fn psl_rejects_public_suffix_domain() {
        assert!(jar_domains(b"evil=1; Domain=com", "https://www.example.com/").is_empty());
        assert!(jar_domains(b"evil=1; Domain=CO.UK", "https://www.example.co.uk/").is_empty());
        assert!(jar_domains(b"evil=1; Domain=.github.io", "https://x.github.io/").is_empty());
    }

    #[test]
    fn psl_checks_the_last_domain_attribute_the_jar_stores() {
        let uri = "https://www.example.com/";
        assert!(jar_domains(b"evil=1; Domain=example.com; Domain=com", uri).is_empty());
    }

    #[test]
    fn psl_accepts_registrable_domain() {
        let domains = jar_domains(b"x=1; Domain=.Example.co.uk", "https://www.example.co.uk/");
        assert_eq!(domains, [Some("example.co.uk".to_owned())]);
        let domains = jar_domains(b"x=1; Domain=example.com", "https://www.example.com/");
        assert_eq!(domains, [Some("example.com".to_owned())]);
    }

    #[test]
    fn psl_keeps_public_suffix_domain_equal_to_host_as_host_only() {
        let domains = jar_domains(b"sid=1; Domain=localhost", "http://localhost/");
        assert_eq!(domains, [None]);
        let domains = jar_domains(b"sid=1; Domain=.Intranet", "http://intranet/");
        assert_eq!(domains, [None]);
        assert!(jar_domains(b"sid=1; Domain=localhost", "http://intranet/").is_empty());
    }

    #[test]
    fn psl_accepts_host_only_cookie() {
        assert_eq!(jar_domains(b"session=abc; Path=/", "https://com/"), [None]);
    }

    #[test]
    fn psl_rejects_non_utf8_header() {
        assert!(jar_domains(&[0xff, 0xfe], "https://example.com/").is_empty());
    }

    #[test]
    fn panic_error_keeps_the_panic_message() {
        let payload = std::panic::catch_unwind(|| panic!("boom")).expect_err("panics");
        assert_eq!(panic_error(&*payload).details["reason"], "boom");
        let payload = std::panic::catch_unwind(|| panic!("boom {}", 1)).expect_err("panics");
        assert_eq!(panic_error(&*payload).details["reason"], "boom 1");
    }
}
