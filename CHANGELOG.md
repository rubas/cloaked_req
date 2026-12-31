# Changelog

All notable changes to this project will be documented in this file.

The format is based on Keep a Changelog and this project follows Semantic Versioning.

## [Unreleased]

## [0.9.2] - 31.12.2026

### Security

- A request now reaches the host that `URI.parse/1` reads from its URL or none at all. Before, the NIF could read another host from an invalid URL, for example one with a backslash in the host. A check of `request.url.host` then didn't cover the server that got the request. The adapter now returns `invalid_request` when the two hosts differ. International hosts such as `bücher.example` still work.

## [0.9.1] - 23.12.2026

### Fixed

- With Req 0.8, every request failed with `function CloakedReq.stream/4 is undefined or private`. The adapter now works with both Req 0.7 and 0.8, including `Req.stream/4` on 0.8. The Req requirement is now `~> 0.7.0 or ~> 0.8.0` (was `~> 0.7`).

## [0.9.0] - 23.12.2026

### Added

- Response streaming with Req's `:into` option: a 2-arity function, a collectable or `:self`, with the rules of Req's Finch adapter. Before, the adapter returned `invalid_request` for each of them. A slow consumer slows the server down, so the body doesn't pile up in memory. `:max_body_size` limits a stream only when you set it. The chunks are decompressed. The README has the details.

### Changed

- A gzip body over HTTP/2 decodes about four times as fast. A local 200 MB body took 4.9 s and now takes 1.2 s.
- For a `br`, `zstd` or `deflate` body, `:receive_timeout` now restarts with each decoded chunk. Before, it restarted with each network read.
- The NIF now decodes a gzip body whose `Content-Encoding` isn't lowercase, such as `GZip`.

## [0.8.4] - 23.12.2026

### Fixed

- A gzip response body of several members, such as a concatenated log file, returned HTTP 200 with only the first member when they arrived in one read, and a transport error otherwise. The NIF now decodes every member. Like Chrome, it ignores bytes after the last member.
- A response body that arrived in many small pieces took many times its size in memory, for example 153 MB for a 4 MB body in pieces of 100 bytes. `:max_body_size` didn't stop it. The NIF now copies the body into one buffer.
- With Req's `legacy_headers_as_lists` option, every request with a header raised `Protocol.UndefinedError`.
- A string method such as `method: "PROPFIND"` raised `ArgumentError`. It now reaches the server.
- A `%URI{}` with a relative path such as `"items"` and a packed `:local_address` such as `<<192, 168, 1, 1>>` raised an error. Both now return `invalid_request`.
- An unknown `:impersonate` profile on a request through a pool was ignored. It now returns `invalid_request`, as the README says.
- The first request blocked a BEAM scheduler for up to 10 ms while the NIF started its worker threads. They now start when the NIF loads.
- The README said that `raw: true` has no effect. It turns off Req's decoding, so a JSON body stays a string.

### Changed

- The optional `rustler` dependency is now `>= 0.37.0` (was `~> 0.38.0`), so `cloaked_req` installs next to a package that needs another rustler version.

## [0.8.3] - 23.12.2026

### Changed

- The NIF uses rustler 0.39, which catches a panic in a resource callback, so it can no longer crash the BEAM.
- CI uses OTP 29.2 (was 29.1.3), which fixes GHSA-c27v-55x7-wfvf in `public_key` and six other OTP advisories.

## [0.8.2] - 25.11.2026

### Security

- The NIF now builds with async-compression 0.4.54 and compression-codecs 0.4.49, which fix GHSA-2cpr-3jh5-wvp8. Before, a server could answer with a large-window `br` body of under 1 KiB and make the NIF allocate about 1 GiB for that response. `:max_body_size` didn't stop it, because the decoder allocated its buffer before it wrote a byte.
- `url` 2.5.9 for RUSTSEC-2026-0592 and `cookie` 0.18.3 for RUSTSEC-2026-0594. The NIF never called the affected functions.

### Changed

- CI uses OTP 29.1.3 (was 29.1.2), which fixes GHSA-9p2q-5p4x-rhpq in `snmp` and GHSA-7fjc-wcvc-vp96 in `inets`.

## [0.8.1] - 12.11.2026

### Security

- The NIF now builds with zstd 0.14.3 and zstd-safe 8.2.0, through `wreq-util` 0.2.1. The older versions carried RUSTSEC-2026-0391, RUSTSEC-2026-0398, and RUSTSEC-2026-0403. The NIF never called the affected functions.

### Changed

- `wreq` 0.16.3. The impersonation profiles and their TLS and HTTP/2 fingerprints are unchanged.

## [0.8.0] - 12.11.2026

### Added

- `:default_headers` request option, default `true`. With `false` the request keeps the profile's TLS and HTTP/2 fingerprint, but the profile's default headers are not sent, and the request's headers take their place. Before, a request header could replace a profile header but not remove it, so a `fetch()`-shaped request through a navigation profile still carried `sec-fetch-user` and `upgrade-insecure-requests`. The option applies to each request, also through a pool, so a navigation and a `fetch()` request share one connection. wreq still adds what the transport needs: `host`, `content-length`, `cookie` from the cookie jar, and `accept-encoding` when the request has none. Thanks to @someson for the report and the first version (#84).
- `:header_order` request option: header names in wire order. Req keeps request headers in a map, which loses their order, so the order travels separately. Headers not in the list follow it.

### Fixed

- A request header or proxy header value with bytes that are not UTF-8, such as the Latin-1 `<<"M", 0xFC, "ller">>`, returned `nif_panic: Could not decode field :headers`. The NIF now sends the raw bytes. A value with CR, LF, or NUL still returns `invalid_request`.

## [0.7.0] - 22.09.2026

### Fixed

- Req never retried a transport failure. The adapter returned `%CloakedReq.AdapterError{}` for every failure, and Req's `retry` step only retries `%Req.TransportError{}`. A timeout, a refused connection, or a closed connection now returns `%Req.TransportError{}` with the reason `:timeout`, `:econnrefused`, or `:closed`, so the default `retry: :safe_transient` retries it. Change a match on `%CloakedReq.AdapterError{error: %{type: :transport_error}}` for these cases to `%Req.TransportError{}`. Every other failure still returns `%CloakedReq.AdapterError{}`.
- A timeout or a closed connection while the response body streams in also returns `%Req.TransportError{}` now, the same as before the headers arrive.
- A request with an explicit `cookie` header and a cookie jar sent two `Cookie` headers. The explicit header now wins and the jar is skipped for that request, the rule wreq applies on its own cookie path.
- `:receive_timeout` was a total deadline for the whole request, so a download that took longer than 15 s failed with `:timeout` while data still arrived, and Req retried it. It now restarts after each body chunk. The README states the full rule.
- The jar did not send its cookies to a URL that `http::Uri` rejects but wreq accepts, such as a path with a raw space. The jar now uses wreq's own cookie path, which works on the URI that wreq sends.
- A cookie with a `Domain` equal to the request host was dropped when the host is itself a public suffix, such as `localhost` or a single-label intranet host. It is now kept as a host-only cookie, as RFC 6265 section 5.3 requires.
- Response header values with bytes that are not UTF-8, such as a Latin-1 file name, reached Elixir with U+FFFD in place of those bytes. They now arrive as the raw bytes, the same as with Finch.
- A `set-cookie` header with two `Domain` attributes passed the public suffix check on the first one, but the jar stored the last one. So `Domain=example.com; Domain=com` from `www.example.com` set a cookie that the jar sent to every `.com` host. The check now reads the cookie the same way the jar does.
- An invalid request header name or value returned `transport_error: request execution failed`. It now returns `invalid_request: invalid request`.
- The x86_64 Linux NIF of 0.6.0 needs glibc 2.38, so it does not load on Debian 12, Ubuntu 22.04, or RHEL 9. Both Linux NIFs now build on Ubuntu 22.04 and need glibc 2.34 or newer. Ubuntu 22.04 ships glibc 2.35, so a release check holds the floor: it fails when a NIF needs a glibc newer than 2.34.
- A manual release dispatch built `main` but published the files under the given tag. It now builds the tag, and it fails when the tag does not exist.
- HexDocs "View source" links point to the release tag, not to `main`.
- `:local_address` accepted strings such as `"127.1"` that the NIF then rejected. The adapter now sends the canonical form, for example `"127.0.0.1"`. An address with an IPv6 scope such as `"fe80::1%eth0"` is still rejected, because the bind would drop the scope.
- A proxy with an IPv6 host such as `{:http, "::1", 8080, []}` failed with `invalid proxy URL`. The adapter now brackets a bare IPv6 host and keeps a bracketed one such as `"[::1]"` as is.
- `CloakedReq.Pool.new/1` ignored unknown options, so a typo such as `impersonation:` built a pool without a profile. It now returns an `:invalid_request` error that names the unknown keys. A duplicated key keeps its last value, like Req, and a list that is not a keyword list returns an `:invalid_request` error.

### Changed

- Update Mint to 1.10.1 in the lock file. Mint 1.9.3 has three advisories in its HTTP/1 chunked response parser (CVE-2026-82672, CVE-2026-82728, CVE-2026-82729). Mint comes from Req, so update it in your own lock file too.
- The Rust tests run once per CI run, in their own job. The fingerprint smoke test reaches thumbprint.me and now runs only with `task test:rust:external`.
- The NIF no longer repeats the RFC 6265 domain match before a cookie reaches the jar. wreq's jar applies the same rule. The public-suffix check stays in the NIF, because the jar has none.
- `release.yml` no longer writes and pushes `checksum-Elixir.CloakedReq.Native.exs`.
  `main` is protected. It needs signed commits and a pull request, thus the push
  always failed. The workflow now stops after the GitHub release. `RELEASE.md`
  gives the manual step, the same as the other NIF repositories.
- Over HTTP/2, the jar now sends one `cookie` field per cookie, not one joined field. RFC 9113 section 8.2.3 allows this, and wreq does it on its own cookie path. HTTP/1.1 requests still carry one `Cookie` header.
- The adapter no longer stops waiting for the native reply after `receive_timeout + connect_timeout + 5 s`. The native task now replies on every path, a panic included, so this backstop is gone. A `:nif_panic` error now carries the panic message in `details["reason"]`.
- `%CloakedReq.Pool{}` no longer has a `:connect_timeout` field. The pool's client still uses the `:connect_timeout` option.
- The `details` of a request body over `:max_body_size` now use string keys, `%{"size" => ..., "limit" => ...}`, the same as every other error. `CloakedReq.Error.type` is now typed as the closed set of error types.
- The response body is copied once into the BEAM binary, not twice.
- The NIF drops its direct `http` and `serde` dependencies.
- The release NIFs are stripped. The x86_64 download is about 9% smaller.
- The aarch64 Linux NIF builds natively on an arm runner instead of with a cross toolchain.
- CI now runs `cargo fmt --check`, clippy, `mix deps.audit`, and sobelow, and it compiles with `--warnings-as-errors`, the same as `task check`.
- README lists the precompiled targets and the steps to build the NIF from source.
- `RELEASE.md` uses git commands and a checksum step that always refreshes the new version.
- `connect_options: [proxy_headers: ...]` accepts only a list of `{name, value}` pairs, the same as Mint. A map is rejected.
- Responses no longer carry the private `:cloaked_req_url` key. wreq does not follow redirects, so it always held the request URL. Use `request.url` instead.
- A `%CloakedReq.AdapterError{}` can only be built from a `%CloakedReq.Error{}`, not from a string.
- README Limitations lists the Req options the adapter does not support.
- Tests only. The `local_address` test binds `127.0.0.2`, so it fails when the option is lost. The public-suffix cookie test goes through a proxy, so it reaches the check. The pool test checks the pool's user-agent on the wire. The redirect cookie test checks the redirect target.
- New test: a malformed response returns `%CloakedReq.AdapterError{}` and Req does not retry it.
- Duplicate tests, the unused `TestServer` host option, and a dead check in `bench/adapter_perf.exs` are removed.

## [0.6.0] - 28.08.2026

### Fixed

- Impersonated requests sent `user-agent: req/<version>`. The profile user-agent did not go on the wire. Req's `put_user_agent` step set the header, and a per-request header wins over the client defaults. Thus `req/<version>` went out next to the profile `sec-ch-ua`. A detector can find this pair. `attach/2` and `impersonate/2` now remove that default, and the profile sets the user-agent. An explicit `user-agent` header or `:user_agent` option still wins.
- Impersonated requests sent `accept-encoding: zstd,gzip,deflate,br`. This was not the profile value. The `wreq-util` build did not use the `emulation-compression` feature, so wreq set its own value and order. The feature is now on. Chrome now sends `gzip, deflate, br, zstd`, the same as the real browser, and the header is in the browser position. Responses still decode.

### Changed

- Require Req 0.7 (`~> 0.7`, was `~> 0.5 or ~> 0.6`). Req 0.7 makes function adapters obsolete. `attach/2` and `impersonate/2` now set `adapter: CloakedReq`. Change a check of `is_function(req.adapter, 1)` to `req.adapter == CloakedReq`. Req 0.5 and Req 0.6 cannot call a module adapter, thus they are not supported.
- Move the Rust NIF to the stable `wreq` line: `wreq` 6.0.0-rc.29 to 0.16.1, and `wreq-util` 3.0.0-rc.14 to 0.2.0. Upstream reset the version numbers on 2026-08-22. It is the same project with new numbers, but the jump also includes rc.30, rc.31 and the two 0.16 releases. The bullets below give the changes that you can see.
- Impersonation headers are different for each profile. There are still 133 profiles, and no profile was added or removed. The header set and the header order changed. Chrome now also sends `upgrade-insecure-requests: 1` and `sec-fetch-user: ?1`, and its `sec-fetch-*` block is now after `accept`. Firefox carries `te: trailers` on the profile. Opera has the `sec-fetch-*` group, and its `accept` changes `signed-exchange;v=b3` from `q=0.9` to `q=0.7`. Test again each profile that you tuned for a detector.
- Cookies: a host-only cookie no longer goes to subdomains. A host-only cookie has no `Domain` attribute. The old jar matched the suffix, thus a cookie for `example.com` also went to `sub.example.com`. A session that needs this now fails, and there is no error message.
- Cookies: `Max-Age` now expires a cookie. The old jar read only `Expires`, thus a live `Max-Age` cookie stayed forever.
- Cookies: the `cookie` header now has a stable order: longest path first, then creation order. The old jar used a hash map, thus the order changed between requests.
- Cookies: an `http://` origin can no longer set a `Secure` cookie or replace one. The old jar stored these cookies and filtered them only at send time.
- Range requests: a request with a `Range` header now sends `accept-encoding: identity`. This replaces your value.
- Errors: a DNS failure now gives `dns resolution error: ...` in the `:reason` field of `CloakedReq.AdapterError`. No Elixir code matches this text.
- The crate `rust-version` is now 1.98, because `wreq` 0.16 and `wreq-util` 0.2.0 need it. This applies only if you build the NIF from source with `CLOAKED_REQ_BUILD`. The precompiled NIFs do not change.
- Update the other Rust dependencies: `http` 1.4.2 to 1.5.0, `psl` 2.1.219 to 2.1.226, `lru` 0.18.1 to 0.18.3, `flate2` 1.1.9 to 1.1.10, and transitive patch releases. Update the Elixir dev tools: `styler`, `sobelow`, `ex_slop`.

## [0.5.1] - 27.06.2026

### Added

- `:chrome_149` impersonation profile, picked up from the `wreq-util` 3.0.0-rc.13 update.

### Changed

- Update the Rust NIF dependencies (`wreq-util` to 3.0.0-rc.13, plus `http` and `psl` patch releases) and refresh Elixir dependencies (`req` to 0.6.2 and the dev tooling) to latest. The `wreq-util` bump is additive: it adds the Chrome 149 profile and changes nothing for existing profiles.

## [0.5.0] - 27.06.2026

### Added

- `CloakedReq.Pool` (`new/1`, `new!/1`) and a `:pool` attach option for a dedicated, isolated client and connection pool. By default requests share a bounded client cache; a pool gives one caller its own client whose connections, TLS session cache, and HTTP/2 multiplexing are never shared with another identity. The pool fixes the fingerprint at build time (per-request `:impersonate` and `:insecure_skip_verify` are ignored when a pool is set), and the BEAM garbage-collects the client when the pool struct is no longer referenced, so a crashing worker cannot leak it. Proposed by @notmyactual in #32, with a reference implementation on their fork that informed this design.

## [0.4.2] - 11.06.2026

### Added

- Support Req 0.6: the version constraint is relaxed to `~> 0.5 or ~> 0.6`. Req 0.6's changes are confined to its request/response step pipeline (multipart escaping, decoder defaults, opt-in decompression), none of which touch the adapter contract; the full suite passes against Req 0.6.1.

### Fixed

- A malicious `Content-Length` response header can no longer abort the BEAM VM. The response buffer is no longer pre-allocated from the raw header value, which was only reachable under `max_body_size: :unlimited`.
- A crafted `Set-Cookie` `Domain` attribute containing a multibyte character no longer fails cookie-jar requests; the attribute is now parsed on a character boundary.
- A native request that never delivers a reply now returns a `:transport_error` after a deadline instead of blocking the calling process indefinitely.

### Changed

- The native client cache no longer grows without bound under proxy, source-IP, or connect-timeout rotation. Proxy and source IP are applied per request (wreq's connection pool already isolates connections by both), the remaining cache is LRU-bounded, and clients are built outside the cache lock.
- Request bodies are copied on the Tokio worker thread instead of the calling BEAM scheduler, keeping scheduler work constant for any body size.
- Update the Rust NIF to rustler 0.38 (a clean drop-in: no source or API changes, no new warnings).

### Documentation

- Document that `max_body_size` caps both the request and the response body.
- Update the install snippet to `~> 0.4.0` and regenerate the impersonation-profile list against `wreq-util 3.0.0-rc.12`.

## [0.4.0] - 23.05.2026

### Changed

- Run native HTTP requests asynchronously on the shared Tokio runtime instead of blocking DirtyIo NIF calls, improving high-concurrency throughput.
- Abort in-flight native requests when the BEAM caller exits before the response is delivered.

### Fixed

- Respect Req `connect_options` for proxy configuration, proxy headers, and connect timeout in the native `wreq` adapter.
- Reject unsupported `connect_options` with clear adapter errors instead of silently ignoring them.

## [0.3.2] - 07.03.2026

### Added

- Ship `usage-rules.md` with the Hex package so consumers and LLM tooling can discover the canonical adapter usage and options.

### Changed

- Add a `HexDocs` package link in Hex metadata and a docs link near the top of the README.
- Update dev dependencies: `credo`, `styler`, and `usage_rules`.

## [0.3.1] - 07.03.2026

### Fixed

- Redirect cookies are now stored against the actual response host, so cookie jars behave correctly across host-changing redirects.
- CI again tests the minimum advertised Elixir version (`~> 1.19`).

### Changed

- Releases are now tagged automatically when a version bump lands on `main`, and the release flow is documented in `RELEASE.md`.

## [0.3.0] - 24.02.2026

### Added

- `:local_address` option for outbound source IP binding (IPv4/IPv6 tuples and strings).
- Local address is included in the client cache key to prevent IP leakage through connection pooling.

## [0.2.0] - 23.02.2026

### Changed

- Upgraded NIF version to 2.17.

### Fixed

- Release workflow now creates GitHub releases on `workflow_dispatch` runs.
- Release tarball naming aligned with rustler_precompiled expectations.

## [0.1.0] - 20.02.2026

### Added

- Req adapter with `CloakedReq.attach/2` and `CloakedReq.impersonate/2`.
- Browser emulation wiring and structured response/error mapping.
- Cookie jar support (`CloakedReq.CookieJar`) with PSL-based domain validation.
- Client pooling with TLS session resumption and HTTP keep-alive.
- Configurable `max_body_size` option (default 10 MB).
- Explicit `:insecure_skip_verify` option (default `false`) for constrained external test environments.
