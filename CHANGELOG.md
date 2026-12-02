## [Unreleased]

## [0.2.43] - 2026-12-02

### Fixed
- **An outgoing HTTP request's URL was sent with its whole query string, an API key in it included.** The Net::HTTP, Faraday and Typhoeus hooks recorded the URL as the app built it, so `https://api.example.com/v2/events.json?size=200&apikey=...` reached DeadBro with the key in plain text. The secrets of a query string are now sent as `[FILTERED]` (`?size=200&apikey=[FILTERED]`); its other values, which tell one call from another, are sent as they are. A value is a secret when its name says so: `apikey`, `api_key`, `key`, `access_token`, `client_secret`, `signature`, `sig`, `password` and the like, in snake_case, camelCase or with dashes, plus the names in the app's `config.filter_parameters`. Another service calls its key what it likes (`appid`, `k`), so a value is also hidden when it looks like a key: 32 or more hexadecimal digits, 32 or more mixed-case letters and digits in one run, or a JWT. Credentials in the URL (`https://user:password@host`) and its fragment are dropped. The path of an Elasticsearch request has its query string filtered the same way. A secret that is part of the path itself, as in some webhook URLs, is still sent.
- **SQL was sent with the secrets it wrote and looked up.** Only the first quoted value after `WHERE` was hidden, plus the values of columns named exactly `password`, `token`, `secret`, `key`, `ssn` or `credit_card` and written without quotes, which Rails never does. So the password hash and the API key of an `INSERT`, the token an `UPDATE` sets and the one a second `WHERE` condition compares were all sent. A statement has its values in its text whenever it doesn't use bind parameters: always with MySQL's adapters, with PostgreSQL when prepared statements are off (PgBouncer, or Rails' query log tags, which turn them off), and on every database for `where("token = ?", token)`, `insert_all` and hand-written SQL. A value is now replaced by `?` when its column is named like a secret, wherever it stands: compared, set, in an `IN` list, among the values of an `INSERT` (matched to the column list by position), looked up as a JSON key (`settings->>'api_key'`) or passed to `crypt()`. The names are DeadBro's own (`password`, `token`, `secret`, `api_key`, `otp`, `salt`, `signature`, `private_key`, `card_number`, `cvv` and the like as a whole part of a name, and anything with `crypt` in it) and the ones in the app's `config.filter_parameters`. A value is also replaced when it looks like a secret whatever its column is called: 32 or more hexadecimal digits, 32 or more mixed-case letters and digits in one run, a JWT, a password hash, a PEM block, a URL with credentials, or a JSON document that holds a value under a secret's name. Every other value is sent as it is, ids, names and dates included, so a statement still shows which record it touched: `UPDATE "users" SET "api_key" = ?, "sign_in_count" = 7 WHERE "users"."id" = 42`. The first quoted value after `WHERE` is no longer hidden for where it stands: a name or an e-mail address compared there is now sent, unless `filter_parameters` names its column (Rails 7.1+ apps list `:email` by default). A statement is read by MySQL's rules (backslash escapes, double-quoted strings) or by every other database's, depending on the adapter it ran on. In a slow query's `explain_plan`, a number that a secret's column is compared with (`Index Cond: (otp_code = 482913)`) is replaced as well, and the log entry of a failed EXPLAIN no longer quotes the statement's secrets.
- **The Redis password could be sent as a key.** redis-rb 4 sends `AUTH` through the same call as every command when it opens a connection, so a connection opened during a tracked request was recorded with the password as the event's `key`. `AUTH` is now recorded without what follows it.
- **Job arguments and the requests `ErrorMiddleware` reports now hide what the app's `config.filter_parameters` hide.** Controller payloads already arrived filtered by Rails (`request.filtered_parameters`), but job arguments and the params `ErrorMiddleware` reads from the Rack request only went through DeadBro's own list of sensitive keys. So what an app keeps out of its logs, such as phone numbers, email addresses and message bodies, reached DeadBro in plain text. With `:phone` in `filter_parameters`, `SmsReplyJob.perform_later(from_phone: "...")` now sends `from_phone: "[FILTERED]"`, in nested hashes too. `ErrorMiddleware` filters `rack.params` and the query strings in `rack.fullpath` and `rack.referer` with the request's filter (`action_dispatch.parameter_filter`, which Rails sets on every request), or else with the app's config. Outside Rails, only DeadBro's own list of sensitive keys applies.
- **A request's path could show what its params hid.** On Rails 6.1 and 7.0, the `process_action.action_controller` payload carries the raw `request.fullpath` (7.1+ carries `request.filtered_path`), and `ErrorMiddleware` sent `rack.fullpath` as it came in. On every Rails version, query strings also skipped DeadBro's own list of sensitive keys, which params go through. So `?token=...` could reach DeadBro in the path of a request whose params hid it, for example in an app whose `filter_parameters` is still Rails 6's `[:password]`. A request's `path` now comes from `request.filtered_path`; on Rails 6.0, which doesn't pass the request, the gem applies the app's `filter_parameters` itself. The query strings of `path`, `rack.fullpath` and `rack.referer` also go through DeadBro's own list. A query string with none of the list's words in it, as most are, costs a single match. If filtering fails, the path is sent empty rather than unfiltered.
- **Job arguments now hide the keys request params hide, at any depth.** Only four exact names (`password`, `token`, `secret`, `key`) were hidden, and only at the top level of a hash argument, so `access_token`, `api_key` or a `password` in a nested hash were sent. Hash arguments, including hashes inside array arguments, now go through the same check as request params, plus a bare `key` as before. A hidden value is sent as `"[FILTERED]"`; before, its key was left out.
- In an app without ActiveRecord, a job with an argument other than a String, Hash or Array (an Integer id, for example) was sent with no arguments at all.
- **The monitor thread collected stats once a minute in every process, even when they couldn't be sent.** Without an API key, or with the monitor off in the app's settings (the default), the client dropped the stats. Collecting them still queried the job backend (the SolidQueue, GoodJob and Delayed Job tables, Sidekiq's Redis) and saved network samples to Redis and `/tmp`, in development, in tests and in every rake task. With Rails 7.1+ and `eager_load` off, as in `assets:precompile`, the first SolidQueue query could load ActiveRecord before the app had finished booting. Rails then warned that `:active_record` and the hooks it runs were "loaded before application initialization". The monitor now collects only when the client would send the stats: with an API key, the gem enabled and the monitor on in the app's settings. The thread still starts in every process, so a key set later, or the monitor turned on in the dashboard, takes effect without a restart.

### Changed
- A job class that keeps its arguments out of the app's logs (`self.log_arguments = false`, or `config.active_job.log_arguments = false` for every job) now sends each argument as `"[FILTERED]"`, so only their number shows in DeadBro.

## [0.2.42] - 2026-12-01

### Fixed
- **An upload to DeadBro could spin forever at 100% CPU.** If the descriptor number of an upload's socket was closed and handed to another file while the upload waited for a response, Net::HTTP's read loop never ended: each wait for data returned at once, so `read_timeout`, which limits each wait rather than the whole response, never fired. The dispatcher thread then held a core and the GVL until the process restarted. Each upload now has an overall deadline of `open_timeout + read_timeout + 15` seconds. The deadline covers only the POST to DeadBro, so requests and jobs that take longer than that are tracked as before.
- **A stuck dispatcher worker is replaced.** A worker still on one job after 120 seconds is killed and a new one started, so uploads keep going even if a job outlives its deadline. `DeadBro::Dispatcher.instance.stuck_count` counts the replacements.

### Changed
- **No uploads near the open-file limit.** While the process has 90% or more of its open-file limit (`ulimit -n`) in use, DeadBro skips its uploads instead of opening sockets the app needs. The check runs at most every 5 seconds. Where the open descriptors or the limit can't be read, uploads go out as before.

## [0.2.41] - 2026-11-29

### Changed
- **BroHub pages are never tracked.** BroHub 0.3.0 merged its tools into one gem, and its controllers are now named `BroHub::*` (`BroHub::Apm::*` for the DeadBro section, plus `BroHub::Safe::*`, `BroHub::Env::*`, `BroHub::Cache::*` and the hub's own pages). The built-in exclusion only covered the old `DeadBroHub::*` names, so the hub's pages showed up as the app's endpoints. Every `BroHub::*` controller is now excluded built-in, ahead of the remote-managed `excluded_controllers` list, and `DeadBroHub::*` still is.

## [0.2.40] - 2026-11-23

### Added
- **Super samples.** DeadBro can ask for a number of super samples of a request type (a controller action or a job class), set per request type in the dashboard's Performance table and sent to the gem as the `super_samples_by_type` setting. While any are needed, each request and job is drawn with a 1% chance, and a drawn one whose type still needs a super sample is sent marked `super_sample: true`, with a hundred times the room: about 1 in 100 requests of that type. Every count and length DeadBro caps is a hundred times its usual limit (log entries, spans, cache, Redis, HTTP, Elasticsearch, view, `DeadBro.watch` and transaction events, SQL text, params, job arguments, cache and Redis keys, the user agent, error messages, backtraces and causes, `DeadBro.watch` labels and tags, `max_sql_queries_to_send` and `max_logs_to_send`), and it is sent whatever the sample rate. The one-hour tracking limit stays. A super sample over 4 MB of JSON is sent with the usual limits instead, marked `super_sample_capped: true`, so it still counts. Sensitive values are filtered as in every sample. DeadBro stores each one it receives and answers with the number still needed. Every process holds that number until its next response, so more than one process can send a super sample for the last one needed; DeadBro stores those as super samples too.

## [0.2.39] - 2026-11-15

### Changed
- **The `dead_bro_hub` pages are never tracked.** Every page of the DeadBro section in BroHub (`DeadBroHub::*` controllers) fetches its data from DeadBro, so tracking them would have counted those reads as the app's own traffic. They are excluded built-in rather than through `excluded_controllers`, which DeadBro replaces wholesale whenever settings arrive; the exclusion can't be edited or removed from the dashboard. Uncaught exceptions from those pages are still reported.

## [0.2.38] - 2026-10-26

### Added
- **Nested Request Trace.** Each request now sends its span tree as `spans`: the Rack middleware chain, the router, the controller action, view renders (layouts, templates, partials and collections), `DeadBro.watch` blocks, the block a `Rails.cache.fetch` miss runs, and SQL queries, each with an `id` and the id of the span it ran inside (`parent_id`). Repeated calls on the same path share one span with a `count`: a partial rendered 50 times from one template is one span, and the query it runs each time is one span under it. A span's `total_ms` is its calls' summed time with the spans nested in it included, and `start_ms` / `end_ms` are its first call's start and its last call's end. Cache, Redis, HTTP, Elasticsearch and transaction events carry the `parent_id` of the span they ran in, the cache event of a `Rails.cache.fetch` block and `DeadBro.watch` events the `span_id` of their span, and `sql_queries` entries the `id` their SQL spans refer to. DeadBro shows the tree with each span's total time and self time (total minus the spans nested in it). Up to 500 spans are kept per request; `spans_dropped` counts the ones left out. Background jobs don't send `spans`. An action that uses `ActionController::Live` runs on a thread of its own; its spans are recorded there, without the middleware chain.
- **Middleware timing.** Each middleware of the app's Rails middleware stack and the router it ends in are timed as spans, so the trace shows the time each one spends before and after the app. The dashboard's middleware spans setting turns their recording off and on without a restart, and `config.middleware_spans_enabled = false` in an initializer leaves the middleware stack as Rails builds it, without the probes. Either way, the trace then starts at the controller action.

### Changed
- A request's payload is sent once the outermost middleware has returned instead of when the controller action finishes, so that the middleware spans are complete. If that middleware never returns through DeadBro's probe, for example when a timeout outside the Rails middleware stack raises into the thread at that moment, the payload is sent when the thread's next request comes in, and the next request's spans start afresh.

### Fixed
- **An HTTP request made through Faraday was recorded twice:** once by DeadBro's Faraday middleware and once by its `Net::HTTP` or Typhoeus hook underneath, so its time was counted twice. It is now recorded once, by the Faraday middleware, which also sends the request's start offset and exception class as the `Net::HTTP` hook does. Elasticsearch requests sent through Faraday are recorded once too. A request the Faraday middleware leaves out (one to localhost) is still left to the `Net::HTTP` or Typhoeus hook, as before.

## [0.2.37] - 2026-10-26

### Fixed
- **`sql_count` stopped at 100 on any page that ran more queries.** It was never a query count: the subscriber read `ActiveRecord::Base.connection.query_cache.size`, the number of distinct SELECTs in the query cache — an LRU capped at 100 entries since Rails 7.1. An N+1 page that ran 188 queries reported "SQL Count 100" and "100 calls/request". `sql_count` is now the sum of the per-statement aggregate counts the SQL subscriber already keeps (every query, not only the first `MAX_TRACKED_QUERIES`), with query-cache hits included the way Rails counts them in its `(N queries, M cached)` log line. The old lookup also leased a database connection on requests that ran no SQL; nothing in the subscriber touches `ActiveRecord::Base.connection` any more.
- Background jobs sent no `sql_count` at all, so the dashboard showed 0 database calls for every job; job payloads now carry the same count.

### Added
- `sql_cached_count` on request and job payloads: how many of `sql_count` were answered by the query cache.

## [0.2.36] - 2026-10-25

### Added
- **`gc_pressure` now says whether the window's GC had finished.** `gc_state_at_end` is the GC's phase when a request or job window closes — `"none"`, `"marking"` or `"sweeping"`, from `GC.latest_gc_info(:state)` — sent with the other memory-tracking fields. Ruby marks and sweeps in steps between allocations, so a GC counted in the window is often still running when it closes, and until it finishes `heap_live_slots_growth` still counts garbage it hasn't freed. The dashboard uses it so a sample measured mid-GC isn't flagged as a possible leak. It's a single-key read; no hash is built.

### Fixed
- **The in-process leak detector's `object_count` was always 0.** `gc_stats` never read `heap_live_slots`, so every `MemoryLeakDetector` sample recorded `object_count: 0` and the `object_stats` / `memory_efficiency` figures from `DeadBro::MemoryHelpers.analyze_memory` were meaningless. `gc_stats` now includes `heap_live_slots` — in request and job payloads alike — and the request's leak sample and payload share one `GC.stat` read. `average_memory_per_object_kb` is now actually in KB; it divided RSS in MB by the object count.

## [0.2.35] - 2026-10-21

### Fixed
- **In production, every exception raised in a controller action was sent to DeadBro twice.** The request subscriber reports it with the request's details; the exception then reached `ErrorMiddleware` on its way out (with `consider_all_requests_local` off, `ActionDispatch::DebugExceptions` re-raises it instead of rendering the debug page), which sent it again. The dashboard already counted each error once, so the second request was wasted work for the app. The subscriber now flags the request in the Rack env (`env["dead_bro.reported"]`) and `ErrorMiddleware` skips flagged requests, so one error is one request to DeadBro. `ErrorMiddleware` still reports exceptions that never reach a controller action. An exception raised in an excluded controller is no longer sent at all.

### Changed
- **Requests that match no route are no longer sent unless the app's settings ask for them.** Rails raises `ActionController::RoutingError` for them in the middleware stack, not in a controller, and `ErrorMiddleware` sent each one to DeadBro, which discarded it. Turn on "Track requests that match no route" in the app's settings in DeadBro (the `report_routing_errors` setting) to have them sent and stored as `ActionController::RoutingError` errors. A `RoutingError` raised by a controller action is still reported, once, by the request subscriber.
- `ErrorMiddleware` reports now carry the response status, the time the request took, the machine's host name and the request's host, so DeadBro can store them as requests.

## [0.2.34] - 2026-09-29

### Fixed
- **A request carrying bytes that aren't valid UTF-8 (e.g. a bot's user agent with a stray `\xA1`) got a 500 from the host app and wasn't recorded.** Rack hands header values over as raw bytes, and the subscriber only stripped NUL bytes, so `JSON.dump` raised `JSON::GeneratorError` inside the `process_action.action_controller` listener. Rails re-raises a listener's exception into the request. `ErrorMiddleware` then reported that error with the same raw bytes, failed the same way and swallowed it. The user agent, path, host, params, exception messages and backtraces (and every `ErrorMiddleware` field) are now converted to valid UTF-8 before sending, with invalid bytes replaced by U+FFFD, and the request is recorded with the scrubbed value.
- **A DeadBro listener or middleware can no longer raise into the host app.** Every `ActiveSupport::Notifications` callback (requests, jobs, SQL, cache, Redis, Elasticsearch, views, AR instantiation), the outgoing HTTP and Redis hooks, and `SqlTrackingMiddleware`'s setup and teardown now rescue the same set of errors and drop the metric instead. Teardown also finishes when one of its steps fails, so allocation tracing is still stopped. Before, a failing background job could have its own exception replaced by DeadBro's, and a job whose payload couldn't be built left its tracking state behind for the next job on the same worker thread. This is deliberately not `rescue Exception`: `Rack::Timeout`, `Sidekiq::Shutdown`, `Interrupt` and a plain `Timeout.timeout(sec)` that fire while DeadBro code runs still reach the host. `Timeout.timeout(sec, SomeStandardError)` can still be swallowed if it fires mid-callback, as it can by any `rescue => e`.
- **SQL containing invalid UTF-8 (e.g. a binary literal inlined by an adapter that doesn't use prepared statements) failed the host's query.** The SQL sanitizer's regexes raised `ArgumentError`; the SQL is now scrubbed first and the query is tracked.
- **A param key that isn't valid UTF-8 made DeadBro drop the request's params.** The sensitive-key check raised on it; keys are now scrubbed first, so the params are kept and still redacted. (Only reachable from a JSON body in an app with no `filter_parameters`; otherwise Rails fails the request on such a key first.)

### Changed
- Cache keys, Redis keys and commands, job arguments and log messages are scrubbed where they're captured, so a bad byte in one of them (e.g. a cache key built from the user agent) no longer costs the request a full copy of its payload.
- If a payload still can't be JSON-encoded because some other string isn't valid UTF-8, the client retries once with every string in the payload scrubbed rather than losing it. Payloads that can't be serialized even then are dropped and counted in `DeadBro.client.serialization_failures`.

## [0.2.32] - 2026-09-22

### Fixed
- **Errored requests now ship the SQL/cache/memory/etc data captured before the exception, not just the exception itself.** Previously, as soon as a request raised (e.g. an `ActiveRecord::LockWaitTimeout` mid-transaction), the subscriber discarded every already-captured `sql_queries`, `cache_events`, `ar_instantiation_count`, `memory_events`, `gc_stats`, etc. entry and sent only exception metadata — so error pages showed a backtrace with zero query context even when the gem had captured it. The error payload now carries the same detail fields a successful request would.
- **Background job failures were reported to the dashboard as successful completions, not dropped.** There is no `exception.active_job` event anywhere in Rails/ActiveJob — the handler that subscribed to it never fired. `perform.active_job` (the real event) fires whether or not the job raised, but its handler built `status: "completed"` unconditionally and never inspected `data[:exception_object]`, so a failing job wasn't invisible — it was recorded as if it had succeeded. This silently skewed job success-rate and duration numbers for every account on a version prior to this one; there's nothing to backfill, since no exception data was ever sent for those occurrences. The handler now branches on `data[:exception_object]`: a failing job reports `status: "failed"` with `error`, `fingerprint`, and `cause_chain`, and ships regardless of sampling.
  - **Known limitation:** this only covers a job whose exception escapes `perform_now` uncaught. A job using `retry_on`, `discard_on`, or a custom `rescue_from` has the exception handled *inside* `perform_now`, before `perform.active_job`'s payload is ever built — so a retried or discarded job still reports `status: "completed"` for every handled attempt. Only the final attempt of a `retry_on` job that exhausts its retries with no block given re-raises far enough to be visible. Covering retried/discarded attempts would need separate instrumentation on `enqueue_retry.active_job` / `retry_stopped.active_job` / `discard.active_job` — not done here.
- **A request opening 5 or more transactions/savepoints could trip a false N+1 flag.** Every Rails adapter checked (MySQL/PostgreSQL/SQLite3, 7.1–8.1) logs transaction-control statements under the single name `"TRANSACTION"`, which the old skip list (`data[:name] == "BEGIN" || ...`) never matched — so `BEGIN`/`COMMIT`/etc. weren't ignored, they were tracked as ordinary queries: sanitized, counted toward N+1 detection, and folded into one aggregate per normalized statement. Five or more transactions in one request hit `N_PLUS_ONE_THRESHOLD` and flagged that aggregate `n_plus_one: true`, which the backend trusts directly for the aggregate payload format. Fixed as a consequence of the `TXN_CONTROL_NAMES` match below, not a separate change.

### Added
- Transaction-control statements (`BEGIN`/`COMMIT`/`ROLLBACK`/`SAVEPOINT`/`RELEASE`) are now captured as lightweight breadcrumbs (`transaction_events`, with offsets) instead of being tracked as ordinary queries — so a transaction that rolled back before an error shows up explicitly in the request trace, instead of as an anonymous, sanitized `sql_queries` entry.

## [0.2.31] - 2026-08-30

### Added
- Monitor thread now sends a synchronous heartbeat on startup before the first collection tick. This ensures remote settings — including `monitor_enabled` — are applied from the very first reporting cycle, so Sidekiq workers and other non-web processes that have not yet sent any metrics still receive the correct configuration immediately on boot rather than waiting up to 60 seconds for the first scheduled tick.

## [0.2.30] - 2026-06-19

### Added
- **`DeadBro.watch(label, **tags) { ... }`**: opt-in scoped timing for arbitrary code during instrumented web requests and background jobs. Records elapsed time, `start_offset_ms`, nesting depth, SQL count/duration attributable to the block, optional tags, and exception metadata (then re-raises). Spans are sent as `watch_events` in the normal APM payload for the Request Trace waterfall. Disabled by default; enable locally via `DeadBro.configure { |c| c.watch_enabled = true }` or remotely via the `watch_enabled` setting. Guardrails: max depth 10, max 50 spans per request, label length 200 chars, max 5 tags per span with tag values truncated to 100 chars. **Nested SQL:** each span diffs the request-wide SQL counter at enter/exit; parent spans include SQL from nested child spans (inclusive totals — use inner spans for per-block SQL, do not sum parent + child counts).

## [0.2.25] - 2026-06-14

### Added
- **Memory diagnostics for "what is allocating all this memory?"** A request can grow RSS by hundreds of MB while instantiating only a few thousand ActiveRecord objects — the existing AR object count cannot explain it because the memory lives in transient strings/hashes (e.g. deserialized Elasticsearch responses, large JSON response bodies), not AR models. These additions localize that growth. They are organised into two performance tiers so the default path stays fast:

  **Under `memory_tracking_enabled` (~0.1ms overhead, on by default):**
  - **Retained-vs-transient GC signals.** `GcTracker` now enriches the per-request `gc_pressure` payload with three additional `GC.stat`-derived fields:
    - `heap_live_slots_growth` — net change in live heap slots over the request. A small value alongside a large `allocated_objects` means the memory was *transient* (allocated then reclaimed by GC, with RSS held by allocator fragmentation); a large value means objects were *retained* — the real leak signal. This reframes a large RSS delta that the previous metrics could not characterise.
    - `malloc_increase_bytes` / `oldmalloc_increase_bytes` — request-end gauges of memory malloc'd outside the Ruby object heap (large strings/buffers), pointing at off-heap pressure such as parsed response bodies.
    - These fields are captured only when `memory_tracking_enabled`; the base GC pressure fields (`minor_gc_runs`, `major_gc_runs`, `allocated_objects`, `gc_time_ms`) remain always-on and unchanged.
  - **Per-phase allocation attribution.** New `MemoryPhaseTracker` charges each request's object allocations to the phase that produced them — `sql`, `view`, or `elasticsearch` — emitted as a new `allocation_phases` field on the request payload (e.g. `{ elasticsearch: 412_000, sql: 9_000, view: 2_500 }`). Attribution is **exclusive**: a `sql.active_record` event nested inside a view render is charged only to `:sql`, never double-counted into `:view`, via a thread-local stack that pauses the parent phase while a child is active. Whatever isn't captured by an instrumented phase is controller/application code and is derivable on the backend as `gc_pressure.allocated_objects` minus the sum of the buckets. Overhead is two single-key `GC.stat(:total_allocated_objects)` reads per instrumented event (no hash allocation); listeners are installed at boot but no-op via a thread-local check unless a request opts in.

  **Under `allocation_tracking_enabled` + the new `allocation_sample_rate` (~2–5ms overhead, off by default):**
  - **By-bytes object-type breakdown.** New `AllocationSourceSampler` produces `memsize_by_type` — total retained bytes summed per Ruby class via `ObjectSpace.memsize_of`. This catches the "death by a million small strings" pattern (each object well under any size threshold, but enormous in aggregate) that the existing >1MB single-object scan structurally misses.
  - **Allocation-source attribution.** `allocation_sources` reports the top allocation sites (`file:line`) by retained bytes, using `ObjectSpace.trace_object_allocations`. This is the gold-standard "this line allocated 300MB" answer. The expensive heap walk is additionally gated on actual memory growth (`memory_growth_mb >= 50` by default), so even with the flag on, a request that didn't move memory pays nothing for the walk. Sampled object counts/bytes are reported alongside `allocation_sample_rate` so consumers can extrapolate to the full heap.
  - **`allocation_sample_rate` configuration (default `100`, remote-manageable).** When allocation tracking is enabled, the heavy per-request work now runs on this percentage of requests, so the cost can be capped across traffic instead of being all-or-nothing. The decision is made once at request start (`Configuration#allocation_tracking_active?`) and cached in a thread-local so the matching stop agrees with the start.

### Changed
- **`objspace` is now loaded only under `allocation_tracking_enabled`.** `ObjectSpace.memsize_of`, `trace_object_allocations_*`, and `allocation_source*` live in the `objspace` stdlib extension, which is not loaded by default. It is now required exclusively via `AllocationSourceSampler` (loaded only under the allocation flag), keeping the heavyweight extension off the default and memory-tracking paths. As a consequence, the gem's pre-existing large-object scan (in `MemoryTrackingSubscriber` / `DeadBro.analyze`), which also depends on `ObjectSpace.memsize_of`, likewise functions only when allocation tracking is enabled — consistent with it already living behind that flag.

## [0.2.21] - 2026-06-02

### Added
- **Per-span timing for the Request Trace view.** Every instrumented event now includes a `start_offset_ms` field — the wall-clock milliseconds from rack entry to when that event started. This powers the waterfall visualisation in the DeadBro dashboard without any configuration changes.
  - `SqlSubscriber`: `start_offset_ms` is computed from `TRACKING_START_TIME_KEY` using the `started` timestamp provided by `ActiveSupport::Notifications`. Stored on both the raw per-query hash and on the first-occurrence aggregate entry (so the bar is positioned at the actual time the query first ran, not a fabricated cumulative offset).
  - `ViewRenderingSubscriber`: same pattern applied to template, partial, and collection render events. `start_offset_ms` is captured for the first render of each unique identifier and stored on the aggregate.
  - `CacheSubscriber`: `start_offset_ms` derived from the `started` `ActiveSupport::Notifications` timestamp, added to every cache event hash and passed through `build_event`.
  - `RedisSubscriber`: `wall_start = Time.now` is captured at the entry point of each instrumented block (`call`, `call_pipeline`, `call_multi`). The monotonic clock is still used for duration accuracy; `wall_start` is used only for the offset relative to `TRACKING_START_TIME_KEY`. Also applied to the `ActiveSupport::Notifications` fallback path in `install_notifications_subscription!`.
  - `ElasticsearchSubscriber`: `start_offset_ms` added to `build_event`; the `record` method (called from `HttpInstrumentation` for Net::HTTP-based ES requests) now accepts a `start_offset_ms:` keyword argument. The `ActiveSupport::Notifications` subscription path (`request.elasticsearch` / `request.elastic_transport`) computes it from `started`.
  - `HttpInstrumentation`: `wall_start = Time.now` captured alongside the existing monotonic `start_time`. `start_offset_ms` is included in the HTTP outgoing payload and forwarded to `ElasticsearchSubscriber.record` for requests routed to an ES host.

## [0.2.20] - 2026-05-29

### Added
- Monitor thread sends a synchronous heartbeat immediately on startup (before the first scheduled collection tick) so that remote settings — including `monitor_enabled` — are applied from the very first reporting cycle. Sidekiq workers and other non-web processes now receive the correct configuration on boot rather than waiting up to 60 seconds for the first tick.
- `gem_version` field added to every heartbeat payload so the dashboard can display and compare the running gem version per application.
- `process_kind` included in all system monitor payloads, linking server metrics to the correct process type.
- `post_heartbeat` now accepts a `sync: true` keyword for situations that require a blocking network call before proceeding (used by the monitor startup path).

## [0.2.19] - 2026-05-28

### Added
- **Error fingerprinting**: every unhandled exception payload now includes a stable `fingerprint` string derived from the exception class, a normalised version of the message (numeric IDs and UUIDs stripped), and the top application stack frame. Identical errors that differ only in record IDs or UUIDs produce the same fingerprint, enabling reliable grouping and deduplication on the server.
- `DeadBro.process_kind` auto-detects the type of the current Ruby process by inspecting `$PROGRAM_NAME` and `/proc/self/cmdline`: returns `"web"` (Puma/Passenger/Unicorn/Falcon), `"worker"` (Sidekiq/GoodJob/SolidQueue/DelayedJob), `"console"`, `"task"`, or `"app"` as a fallback. The value is memoised after the first call.
- `process_kind` included in error event payloads so the backend knows whether an exception came from a web request or a background worker.

## [0.2.18] - 2026-05-27

### Added
- **N+1 detection in the gem**: SQL queries are normalised (bind parameters, numeric literals, and `IN (...)` lists replaced with `?`) and counted per request. When the same normalised query fires 5 or more times, it is flagged as `n_plus_one: true` on its aggregate entry. A backtrace is captured exactly at the N+1 threshold rather than on every execution, keeping overhead low while still pointing to the callsite.
- **SQL aggregation**: instead of shipping a raw array of every query, the gem now groups queries by normalised SQL and sends one aggregate entry per unique pattern with `count`, `total_duration_ms`, `min_duration_ms`, `max_duration_ms`, `total_allocations`, and `cached_count`. This reduces payload size on N+1-heavy requests and makes the SQL breakdown directly usable without server-side grouping.
- **View rendering aggregation**: template, partial, and collection renders are aggregated per identifier (last three path segments). Each entry carries `count`, `total_duration_ms`, `min_duration_ms`, `max_duration_ms`, `rendered_at_min/max`, and cache hit counts. Aggregation happens on the thread-local stack so there is no GC pressure from intermediate arrays.

## [0.2.17] - 2026-05-25

### Added
- `DeadBro.track(error, **context)`: manually report a rescued exception to the DeadBro backend from any `rescue` block. Accepts any `Exception` subclass and optional keyword arguments forwarded as a `:context` hash in the payload. The report includes exception class, message, a 50-frame backtrace, `occurred_at` timestamp, environment, and any captured log lines from the current request. Never raises — APM reporting will not interfere with your application code.

## [0.2.16] - 2026-05-24

### Added
- `ArObjectTracker`: subscribes to Rails' built-in `instantiation.active_record` notification to count the total number of ActiveRecord model instances hydrated during each request or background job. The count is reported as `ar_instantiation_count` in every payload. Uses a thread-local counter with an idempotent `subscribe!` guard, matching the same start/stop lifecycle as `GcTracker`. No monkey-patching required — Rails emits this event natively with a `record_count` field that accumulates correctly across batch loads.

## [0.2.15] - 2026-05-24

### Added
- **`GcTracker`**: records a GC snapshot at the start and end of every request and background job. Reports `gc_minor_runs`, `gc_major_runs`, `gc_allocated_objects`, `gc_time_ms`, and `heap_pages_increase` as a `gc_pressure` hash in every payload. Uses `GC.stat` and `GC::Profiler` with an idempotent subscribe guard; overhead is negligible when no GC cycles occur.
- **`SqlAllocListener`**: measures GC allocation deltas per SQL event by snapshotting `GC.stat[:total_allocated_objects]` in the notification `start` callback and diffing in `finish`. The delta is stored by notification ID and merged into the corresponding query's `allocations` field, allowing the dashboard to surface allocation-heavy queries independently of their duration.

## [0.2.14] - 2026-05-23

### Added
- `DbConnectionSubscriber`: measures the time threads spend waiting to acquire a connection from the ActiveRecord connection pool and counts checkouts per request. Uses `prepend` on `ActiveRecord::ConnectionAdapters::ConnectionPool#checkout` so the overhead is minimal and the instrumentation is invisible to application code. `db_connection_wait_ms` and `db_connection_checkouts` are included in both request and job payloads.
- Queue duration tracking for web requests via `X-Request-Start` / `X-Queue-Start` headers. Parses both the Heroku microsecond format (`t=<µs>`) and the nginx seconds format (`t=<s.ms>`), and applies a 60 s clock-skew cap so a misconfigured proxy timestamp cannot produce a nonsensical value.
- Queue duration tracking for background jobs: time from `job.enqueued_at` to when `perform` begins is reported as `queue_duration_ms` in every job payload.
- `RedisSubscriber`: prepend-based instrumentation on `Redis::Client` that records every individual command, pipeline, and `MULTI`/`EXEC` block with command name, key, duration in ms, and database index. Falls back to an `ActiveSupport::Notifications` subscription for `redis.*` events emitted by other libraries. Capped at 1 000 events per request to bound memory growth.
- DB connection tracking wired into background jobs: `DbConnectionSubscriber` is started and stopped around job execution in both the normal completion path and the exception handler fallback path, with cleanup in `drain_job_tracking`.

## [0.1.0] - 2025-08-28

- Initial release
