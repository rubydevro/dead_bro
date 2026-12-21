# DeadBro

The Rails agent for [DeadBro](https://www.deadbro.com): APM, error tracking and logs for Rails apps. It automatically measures each controller action's total time, tracks SQL queries, monitors view rendering performance, tracks memory usage and detects leaks, monitors background jobs, and posts metrics to DeadBro.

**Current versions:** almost everything (sampling, exclusions, SQL EXPLAIN, memory toggles, control-plane collectors, enable/disable, and more) is configured in the [DeadBro](https://www.deadbro.com) web app. The API returns those settings on successful requests and the gem applies them in memory—no need to mirror them in Ruby unless you want optional code-based overrides.

To use the gem you need a free account with [DeadBro - Rails APM](https://www.deadbro.com).

## Installation

Add the gem and run the install generator:

```sh
bundle add dead_bro
bin/rails generate dead_bro:install
```

This creates `config/initializers/dead_bro.rb`. Set `DEAD_BRO_API_KEY` in your environment and you're done.

## Usage

By default, if Rails is present, DeadBro auto-subscribes to `process_action.action_controller` and posts metrics asynchronously.

### Required: API key in your app

The install generator above creates `config/initializers/dead_bro.rb` for you. If you prefer to add it manually, create the file and set your API key from the environment, [Rails credentials](https://guides.rubyonrails.org/security.html#custom-credentials), or another secret store:

```ruby
DeadBro.configure do |config|
  config.api_key = ENV["DEAD_BRO_API_KEY"]
end
```

That is enough to start shipping metrics. Create or copy the key from your DeadBro account, then wire it into `DEAD_BRO_API_KEY` (or assign `config.api_key` directly).

### Deploy / release tracking (ECS, Kubernetes, autoscaling groups)

DeadBro sends a **`revision`** string on every payload so charts and deploys group metrics by release. If you do **not** configure a stable value, the gem generates a UUID **once per Ruby process**. With multiple containers or EC2 instances, each replica then looks like a separate deployment.

**Use one shared identifier for every task in the same rollout**, for example:

- Set `DEAD_BRO_DEPLOY_ID` (or `dead_bro_DEPLOY_ID`) in the task definition / pod spec to your **git SHA**, **image digest**, or CD **release id** injected at build or deploy time.
- Or set it in Ruby (this wins over environment variables when non-blank):

```ruby
DeadBro.configure do |config|
  config.deploy_id = ENV.fetch("GIT_SHA") { raise "Set GIT_SHA in the task definition" }
end
```

The gem also checks these environment variables in order (first non-empty wins): `DEAD_BRO_DEPLOY_ID`, `dead_bro_DEPLOY_ID`, `GIT_REV`, `GIT_COMMIT`, `GIT_COMMIT_SHA`, `GIT_SHA`, `CODEBUILD_RESOLVED_SOURCE_REVISION`, `HEROKU_SLUG_COMMIT`, `RENDER_GIT_COMMIT`, `DD_VERSION`, `APP_REVISION`, `RELEASE_VERSION`, `SOURCE_VERSION`.

For **Amazon ECS**, add one of these variables in your task definition from CodeBuild, GitHub Actions, or your pipeline so all tasks in the service share the same value for that image version.

### Dashboard configuration

Use the DeadBro UI to turn features on or off, set sample rates, define controller/job inclusions and exclusions, tune slow-query EXPLAIN, enable queue and system metrics, and adjust related limits. After you deploy the initializer above, those choices take effect when the gem receives them from the API (typically on the next successful metric or heartbeat response).

Requests that match none of the app's routes (`ActionController::RoutingError`) aren't sent unless "Track requests that match no route" is on in the app's settings (`report_routing_errors`, off by default). DeadBro then stores them as `ActionController::RoutingError` errors.

### Optional local flags

You can still set `config.enabled` in Ruby if you need to force the integration off in a given environment before any remote settings arrive; otherwise the dashboard can control `enabled` like other remote settings.

## Request Sampling, Exclusions & Whitelisting

To control data volume, DeadBro supports request sampling (track a percentage of requests), excluding specific controllers/jobs from tracking, and whitelisting (tracking *only* specific controllers/jobs). All of this is configured in the DeadBro dashboard — sample rate, `excluded_controllers`/`excluded_jobs`, and `exclusive_controllers`/`exclusive_jobs` patterns (wildcards like `Admin::*` and `Admin::*#*` supported). Exclusion always takes precedence over whitelisting when a pattern matches both.

Sampling and exclusions are applied when a request's controller action starts (or a job starts): a request or job that isn't sent records nothing from then on, so it costs next to nothing. A sampled-out request or job that raises still sends its error, with the exception, backtrace and params or arguments but without SQL, spans or other trace data. An excluded one sends nothing. Before `dead_bro` 0.3.6 the sample rate was applied when a request or job finished, so sampled-out ones were fully recorded and their errors carried that data.

**Super samples.** In the Performance table of the DeadBro dashboard you can ask for a number of super samples of a request type (a controller action or a job class). While that type still needs any, about 1 in 100 of its requests is sent as a super sample, with a hundred times the usual room: every count and length DeadBro caps (SQL queries, spans, logs, params, backtraces and the rest, `max_sql_queries_to_send` and `max_logs_to_send` included) is a hundred times its usual limit, and it is sent whatever the sample rate. One over 4 MB of JSON is sent with the usual limits instead. Sensitive values are filtered as in every sample. DeadBro stores each one and counts down the number still needed. Requires `dead_bro` ≥ 0.2.40.

## SQL Query Tracking

DeadBro automatically tracks SQL queries executed during each request and job. Each request will include a `sql_queries` array containing:
- `sql` - The SQL statement, cut to 1,000 characters, with its secrets replaced by `?` and everything else as it ran (see below)
- `name` - Query name (e.g., "User Load", "User Update")

### What is hidden in SQL

A statement carries its values in its text whenever it doesn't use bind parameters: always with MySQL, with PostgreSQL when prepared statements are off (PgBouncer, or Rails' query log tags, which turn them off), and on every database for `where("token = ?", token)`, `insert_all` and hand-written SQL. Ids, names, dates and amounts are sent as they are, so a statement shows which record it touched:

```sql
UPDATE "users" SET "api_key" = ?, "sign_in_count" = 7 WHERE "users"."id" = 42
```

A value is replaced by `?` when:

- **Its column is named like a secret.** DeadBro's own names are `password`, `token`, `secret`, `api_key`, `otp`, `salt`, `signature`, `private_key`, `card_number`, `cvv` and the like as a whole part of a column's name (`reset_password_token`, `clientSecret`), and anything with `crypt` in it. Your app's `config.filter_parameters` count too: a symbol or a string names every column it is part of and a pattern the ones it matches, as Rails matches params; a proc isn't used. The value is replaced wherever it stands: compared, set, in an `IN` list, among the values of an `INSERT` (matched to the column list by position), looked up as a JSON key (`settings->>'api_key'`) or passed to `crypt()`.
- **It looks like a secret**, whatever its column is called: 32 or more hexadecimal digits, 32 or more mixed-case letters and digits in one run, a JWT, a password hash (`$2a$...`), a PEM block, a URL with credentials, or a JSON document or query string that holds a value under a secret's name.
- **It can't be told what it is**: the strings of an `INSERT` without a column list, and a string the 1,000-character limit cut.

A secret stored in a column whose name doesn't say so (`value`, `data`), and that doesn't look like one, is sent. Add the column's name to `config.filter_parameters` to hide it; request params of that name are then hidden as well.
- `duration_ms` - Query execution time in milliseconds
- `cached` - Whether the query was cached
- `connection_id` - Database connection ID
- `trace` - Call stack showing where the query was executed
- `explain_plan` - Query execution plan (when EXPLAIN capture is enabled, see below)

## Automatic EXPLAIN for Slow Queries

DeadBro can automatically capture the query plan (`EXPLAIN`) of slow SELECT queries to help you understand query performance and identify optimization opportunities.

### Safety guarantees

- **Plan-only, never executed**: DeadBro runs plain `EXPLAIN` (never `EXPLAIN ANALYZE`), which asks the database for its plan without executing the statement. Your queries are never re-run and your data is never touched.
- **SELECT-only allowlist**: only `SELECT` statements (and read-only `WITH ... SELECT` CTEs) are ever explained. INSERT/UPDATE/DELETE, DDL, and multi-statement strings are always skipped.
- **Local opt-in required**: the feature is off unless you enable it in your own `DeadBro.configure` block. The DeadBro backend can remotely *disable* it (e.g. plan gating), but can never switch it on.
- **Value scrubbing**: quoted string literals echoed in plan text (e.g. `Filter: email = 'a@b.com'`) are replaced with `?` before the plan leaves your app, and so is a number that a secret's column is compared with (e.g. `Index Cond: (otp_code = 482913)`). Other numbers, ids included, are kept.
- **Bounded overhead**: plans are captured on background threads (max 3 concurrent per request); at request end DeadBro waits at most 0.5s for stragglers, then drops them.

### Configuration

- **`explain_enabled`** (default: `false`) — this is the one setting that must be turned on in Ruby; the dashboard toggle can only turn capture *off*, never on, as an extra safety rail:

  ```ruby
  DeadBro.configure do |config|
    config.explain_enabled = true
  end
  ```

- Everything else — the `slow_query_threshold_ms` cutoff and enabling/disabling the feature — is managed from the dashboard.

When a slow query is detected, the `explain_plan` field in the SQL query data contains the database's `EXPLAIN` (or `EXPLAIN QUERY PLAN` on SQLite) output — the planner's chosen strategy, estimated costs and row counts — useful for spotting missing indexes or unexpected sequential scans. Because the statement is never executed, plans show estimates rather than actual runtimes.

## Outgoing HTTP Tracking

DeadBro records the requests your app sends through Net::HTTP, Faraday and Typhoeus. Each request and job includes an `http_outgoing` array containing:
- `library` - The library the request went through: `net_http`, `faraday` or `typhoeus` (`typesense` for a request to a Typesense host)
- `method`, `host`, `path`, `status` - The request and the response's status
- `url` - The URL without its credentials (`user:password@`) and its fragment, and with `[FILTERED]` for the secrets of its query string: `https://api.example.com/v2/events.json?size=200&page=2&apikey=[FILTERED]`. A value is hidden when its name says it is a secret (`apikey`, `key`, `access_token`, `client_secret`, `signature`, `sig`, `password` and the like, and the names in your app's `config.filter_parameters`), or when it looks like a key whatever it is called (32 or more hexadecimal digits or mixed-case letters and digits, a JWT). The other values are kept. A secret that is part of the path itself (as in some webhook URLs) is not hidden.
- `duration_ms` - How long the request took

Request and response headers and bodies are never recorded.

## View Rendering Tracking

DeadBro automatically tracks view rendering performance for each request. This includes:

- **Individual view events**: Templates, partials, and collections rendered
- **Performance metrics**: Rendering times for each view component
- **Cache analysis**: Cache hit rates for partials and collections
- **Slow view detection**: Identification of the slowest rendering views
- **Frequency analysis**: Most frequently rendered views

### ViewComponent

Each [ViewComponent](https://viewcomponent.org) render is tracked too, with type `component` and the component's class name as its identifier (`Admin::TableRowComponent`), in view timing and as a `view` span in the request trace. ViewComponent only sends its render events when `config.view_component.instrumentation_enabled` is on, which it isn't by default, so DeadBro turns its instrumentation on at boot when the app hasn't. It works with ViewComponent 3 and 4. To leave ViewComponent as it is, set:

```ruby
DeadBro.configure do |config|
  config.view_components_enabled = false
end
```

Components are then timed only if the app turns on ViewComponent's instrumentation itself.

## Request Trace (span tree)

Each web request carries its span tree as `spans`, which DeadBro shows as a nested Request Trace with each span's total and self time:

- **Spans**: every middleware of the Rails middleware stack and the router it ends in, the controller action, view renders (layouts, templates, partials, collections, ViewComponent components), `DeadBro.watch` blocks, the block a `Rails.cache.fetch` miss runs, and SQL queries. Each has an `id`, the `parent_id` of the span it ran inside (`nil` at the top) and a `kind` (`middleware`, `endpoint`, `action`, `view`, `watch`, `cache`, `sql`).
- **Repeated calls**: calls with the same name under the same parent share one span with a `count`. A partial rendered 50 times from one template is one span; the query it runs each time is one span under it. `Rails.cache.fetch` blocks whose keys differ only in their digits share one span, named by the key with each run of digits as `?`.
- **Times**: `total_ms` is the calls' summed duration, nested spans included; `start_ms` and `end_ms` are the first call's start and the last call's end, as offsets from the request's tracking start like every `start_offset_ms` (middleware that runs before DeadBro's own has negative offsets).
- **Other events**: cache, Redis, HTTP, Elasticsearch and transaction events stay in their own lists and carry the `parent_id` of the span they ran in. The cache event of a `Rails.cache.fetch` block and `DeadBro.watch` events carry the `span_id` of their span, and SQL spans refer to their `sql_queries` entry by `ref`.
- **Limits**: up to 500 spans per request; `spans_dropped` counts the ones left out, whose time stays in their parent's self time.

Middleware is timed by a probe Rails places around each middleware when it builds the middleware stack. The middleware stack returns after the controller action has finished, so a request's payload is sent once the outermost middleware has returned. An action that uses `ActionController::Live` runs on a thread of its own, and its spans are recorded there, without the middleware chain. Background jobs don't send `spans`.

The dashboard's **Middleware spans** setting (`middleware_spans_enabled`, on by default) turns their recording off and on without a restart. While it's off, the probes stay in place but record nothing: the trace starts at the controller action, and a request's payload is sent when the action finishes. To leave the middleware stack as Rails builds it, without the probes, set `config.middleware_spans_enabled = false` in `config/initializers/dead_bro.rb` (default `true`). It's read when Rails builds the middleware stack, after the app's initializers have run, so a change takes effect when the app restarts; while it's `false`, the dashboard setting can't turn the spans on.

## Memory Tracking & Leak Detection

DeadBro automatically tracks memory usage and detects memory leaks with minimal performance impact. This includes:

### Performance-Optimized Memory Tracking

By default, DeadBro uses **lightweight memory tracking** that has minimal performance impact:

- **Memory Usage Monitoring**: Track memory consumption per request (using GC stats, not system calls)
- **Memory Leak Detection**: Detect growing memory patterns over time
- **GC Efficiency Analysis**: Monitor garbage collection effectiveness
- **Zero Allocation Tracking**: No object allocation tracking by default (can be enabled)

`memory_tracking_enabled`, `allocation_tracking_enabled`, and `allocation_sample_rate` are all managed from the dashboard.

**Performance Impact:**
- **Lightweight mode** (`memory_tracking_enabled`, ~0.1ms overhead per request): RSS before/after, GC pressure, the retained-vs-transient signals (`heap_live_slots_growth`, `malloc_increase_bytes`), and per-phase allocation attribution (`allocation_phases` — which of `sql`/`view`/`elasticsearch` allocated the request's objects).
- **Allocation tracking** (`allocation_tracking_enabled`, ~2-5ms overhead per request — only enable when needed): adds by-bytes object-type breakdown (`memsize_by_type`) and allocation-source attribution (`allocation_sources`, `file:line`) using the `objspace` extension, which is loaded only on this path. Use `allocation_sample_rate` to spread that cost across a fraction of traffic.

## Job Tracking

DeadBro automatically tracks ActiveJob background jobs when ActiveJob is available. Each job execution is tracked with:

- `job_class` - The job class name (e.g., "UserMailer::WelcomeEmail")
- `job_id` - Unique job identifier
- `queue_name` - The queue the job was processed from
- `arguments` - The job's arguments (up to 10). In hash arguments, at any depth, the value of a key named in the app's `config.filter_parameters` or in DeadBro's own list (`password`, `token`, `secret`, `api_key`, ...) is sent as `"[FILTERED]"`. A job class with `self.log_arguments = false` sends each argument as `"[FILTERED]"`.
- `duration_ms` - Job execution time in milliseconds
- `status` - "completed" or "failed"
- `sql_queries` - Array of SQL queries executed during the job
- `exception_class` - Exception class name (for failed jobs)
- `message` - Exception message (for failed jobs)
- `backtrace` - Exception backtrace (for failed jobs)

## Logs

A request or job is sent with the log lines written while it ran:

- The lines written through `DeadBro.logger` (`DeadBro.logger.info("...")`, and `debug`, `warn`, `error`, `fatal`), which also writes them to the app's log.
- The lines written through `Rails.logger`, when "Send Rails log lines" is on in the app's settings (`rails_logs_enabled`, off by default). Requires `dead_bro` ≥ 0.3.5.

With the setting on, the gem extends `Rails.logger` and records each line logged on the thread of a tracked request or job. While it is off, `Rails.logger` is not touched.

- A line under the logger's level isn't recorded, `Rails.logger.silence` included.
- Log lines aren't filtered. Job arguments, params the app's `filter_parameters` doesn't name and, at debug level, SQL with its values are sent as the line has them. A line is recorded before the app's log formatter runs, so text the formatter masks is sent, and so is a line it drops.
- A line is sent as it was passed to `Rails.logger`, without color codes and cut at 1,000 characters. A logged exception is sent as its message and class, a Hash or Array as Ruby shows it, any other object as its class name.
- The tags of a tagged logger are not part of the line. With Rails' `BroadcastLogger`, a line written through what `Rails.logger.tagged("...")` returns when it gets no block is not recorded.
- Recording starts when the request reaches DeadBro's middleware, which is after Rails has logged `Started GET ...`, and for a job when it starts performing. The line Rails logs when the action has completed is sent unless `config.middleware_spans_enabled` is `false`.
- `Rails.logger` has to be a Ruby `Logger` (`ActiveSupport::Logger` is one) or Rails' `BroadcastLogger`. Any other logger is left alone, and only the lines written through `DeadBro.logger` are sent.

The first `max_logs_to_send` lines (100 by default) of a request or job are sent, counting both kinds together.

A request is also sent with its `request_id`: the id Rails gives it (`ActionDispatch::RequestId`), which is the `X-Request-Id` header it came in with or a generated one. Requires `dead_bro` ≥ 0.3.5.

## Control Plane Metrics (Queues, DB, Process, System)

DeadBro includes a lightweight **control plane metrics** job that runs periodically (by default once per minute via `DeadBro::JobQueueMonitor`) and sends a single JSON payload summarizing:

- **Sidekiq / job queues**: global stats (`processed`, `failed`, `enqueued`, `scheduled_size`, `retry_size`, `dead_size`, `workers_size`, `processes_size`), and per-queue entries with `name`, `size`, and `latency_s`.
- **Database (best effort)**: connection pool stats and a simple `ping_ms` latency when `ActiveRecord` is available and connected.
- **Process / Rails**: `pid`, `hostname`, uptime, Ruby/Rails versions, environment, GC stats, RSS (`rss_bytes`), thread and file descriptor counts (on Linux).
- **System (Linux best effort)**: CPU percentage over the last interval (normalised 0–100), memory used/total/available, plus filesystem and network summaries.

Everything is **best effort** and designed to be **safe and low overhead**:

- Nothing is collected without an API key or while the monitor is off in the app's settings, so development, test and rake processes don't query the job backend or the database for it.
- Collection never raises; failures are reported as `{error_class, error_message}` under the respective section key.
- No sensitive data is sent (no job arguments, env vars, CLI args, or full SQL text in these control-plane metrics).
- CPU and network *rates* require two samples; on the first run you may see `nil` for `cpu_pct` or network `*_bytes_per_s` fields until a second sample is available.

### Configuration

Enable or disable the job queue monitor and the individual collectors (`enable_db_stats`, `enable_process_stats`, `enable_system_stats`), plus `disk_paths` and `interfaces_ignore`, from the DeadBro dashboard.

### Example Payload Shape

The control plane job sends a single JSON payload roughly shaped like:

```json
{
  "ts": "2025-01-01T12:00:00Z",
  "app_name": "MyApp",
  "env": "production",
  "host": "app-1",
  "pid": 12345,
  "versions": {
    "ruby": "3.1.2",
    "rails": "7.1.0",
    "sidekiq": "7.3.0"
  },
  "queue_system": "sidekiq",
  "sidekiq": {
    "processed": 1000,
    "failed": 5,
    "enqueued": 42,
    "scheduled_size": 3,
    "retry_size": 2,
    "dead_size": 1,
    "workers_size": 4,
    "processes_size": 2,
    "memory_rss_bytes": 123456789,
    "queues": [
      {"name": "default", "size": 10, "latency_s": 0.5}
    ]
  },
  "db": {
    "available": true,
    "pool": {
      "size": 5,
      "connections": 3,
      "busy": 1,
      "num_waiting": 0
    },
    "ping_ms": 2.1
  },
  "process": {
    "pid": 12345,
    "hostname": "app-1",
    "uptime_s": 3600.5,
    "rss_bytes": 123456789,
    "thread_count": 20,
    "fd_count": 128,
    "gc": {
      "heap_live_slots": 123_456,
      "heap_free_slots": 12_345,
      "total_allocated_objects": 1_234_567,
      "major_gc_count": 10,
      "minor_gc_count": 50
    }
  },
  "system": {
    "cpu_pct": 12.3,
    "mem_used_bytes": 987654321,
    "mem_total_bytes": 2147483648,
    "mem_available_bytes": 1153433600,
    "disk": {
      "paths": [
        {
          "path": "/",
          "disk_total_bytes": 107374182400,
          "disk_free_bytes": 53687091200,
          "disk_available_bytes": 53687091200
        }
      ]
    },
    "net": {
      "available": true,
      "interfaces": [
        {
          "name": "eth0",
          "rx_bytes": 123456,
          "tx_bytes": 654321,
          "rx_bytes_per_s": 1000.0,
          "tx_bytes_per_s": 500.0
        }
      ]
    }
  }
}
```

Not all fields will be present in all environments; unsupported or unavailable metrics may be `null` or omitted, and any hard failures are captured in `error_class` / `error_message` fields per section.

## Dropped Payloads

The gem uploads from background threads with a bounded queue and never blocks the app to do it, so a payload can be dropped before it reaches DeadBro. Each process counts what it drops, by cause:

- `queue_full` - the upload queue was full.
- `unserializable` - the payload could not be serialized to JSON.
- `stuck_upload` - the upload was stopped along with the worker thread that was stuck on it.

The monitor thread reports the counts to DeadBro once a minute with a heartbeat: only what was dropped since its last report, and nothing while there is nothing new. It does so whether or not the monitor is on in the app's settings. A report that gets no answer is sent again with the same id, so it is counted once. DeadBro shows a warning on the application's Dashboard.

`DeadBro.client.dropped_payloads` returns the counts of the current process since it started.

## One-Off Analysis with `DeadBro.analyze`

Use `DeadBro.analyze` to profile any block of code inline — useful in the Rails console, rake tasks, or debug sessions. It tracks execution time, SQL queries, and memory usage without sending data to the DeadBro backend.

```ruby
result = DeadBro.analyze("load active users") do
  User.where(active: true).includes(:profile).to_a
end
```

Returns a `DeadBro::AnalysisResult` struct.

### Return Value

`DeadBro::AnalysisResult` exposes:

| Member | Type | Description |
|---|---|---|
| `label` | String | Label passed to the block |
| `total_time_ms` | Float | Wall time of the block |
| `sql_count` | Integer | Number of SQL queries executed |
| `sql_time_ms` | Float | Total SQL execution time |
| `sql_queries` | Array | Per-query breakdown (see below) |
| `memory_before_mb` | Float | RSS before block |
| `memory_after_mb` | Float | RSS after block |
| `memory_delta_mb` | Float | Memory change |
| `memory_details` | Hash | GC stats, new objects, heap pages |

**`sql_queries` is intentionally excluded from `inspect`/`to_s`** to avoid flooding the console with a long array. Access it explicitly when needed:

```ruby
result             # => #<DeadBro::AnalysisResult label="load active users" total_time_ms=42.3 ...>
result.sql_queries # => [{sql: "SELECT ...", query_type: "SELECT", count: 3, total_time_ms: 12.1}, ...]
```

### Options

```ruby
DeadBro.analyze("my block", verbose: true) do
  # verbose: true lowers the Rails log level to DEBUG and enables
  # ActiveRecord.verbose_query_logs for the duration of the block
  MyService.call
end
```

### Helper methods

```ruby
result.most_queries    # top 5 query patterns by execution count
result.longest_queries # top 5 query patterns by total_time_ms
```

Both return an array of query hashes (same shape as `sql_queries`):

- `sql` — normalized SQL (literals replaced, whitespace collapsed)
- `query_type` — e.g. `"SELECT"`, `"INSERT"`, `"UPDATE"`
- `count` — how many times this pattern ran
- `total_time_ms` — combined time across all occurrences

### `sql_queries` fields

`result.sql_queries` returns the full list. Each entry is a hash with the same fields as above.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake spec` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

To install this gem onto your local machine, run `bundle exec rake install`. To release a new version, update the version number in `version.rb`, and then run `bundle exec rake release`.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/rubydevro/dead_bro.

## License

The gem is available as open source under the terms of the [MIT License](LICENSE.txt).
