# frozen_string_literal: true

require "securerandom"
require "spec_helper"

RSpec.describe DeadBro::SqlSubscriber do
  let(:sql_subscriber) { DeadBro::SqlSubscriber }

  before do
    # Fresh config per example — several examples flip explain/remote settings
    # on the global configuration and must not leak into each other.
    DeadBro.reset_configuration!
    # Clear any existing subscriptions
    if defined?(ActiveSupport::Notifications)
      ActiveSupport::Notifications.unsubscribe("sql.active_record")
    end
  end

  after do
    # Clean up subscriptions
    if defined?(ActiveSupport::Notifications)
      ActiveSupport::Notifications.unsubscribe("sql.active_record")
    end
  end

  it "can sanitize SQL queries" do
    sensitive_sql = "SELECT * FROM users WHERE password = 'secret123' AND email = 'test@example.com'"
    sanitized = sql_subscriber.sanitize_sql(sensitive_sql)

    expect(sanitized).to eq("SELECT * FROM users WHERE password = ? AND email = ?")
  end

  it "limits query length" do
    long_sql = "SELECT " + "a" * 2000
    sanitized = sql_subscriber.sanitize_sql(long_sql)

    expect(sanitized.length).to be <= 1004 # 1000 + "..."
    expect(sanitized).to end_with("...")
  end

  # The values of a statement that doesn't use bind parameters are in its
  # text: the secrets among them aren't sent (see DeadBro::SqlObfuscator).
  describe ".sanitize_sql" do
    # MySQL takes double quotes for a string, every other database for a name.
    it "reads the statement by the rules of the adapter it ran on" do
      sql = %(SELECT * FROM api_clients WHERE api_key = "made-up-api-key")

      expect(sql_subscriber.sanitize_sql(sql, double("Connection", adapter_name: "Mysql2")))
        .to eq("SELECT * FROM api_clients WHERE api_key = ?")
      expect(sql_subscriber.sanitize_sql(sql, double("Connection", adapter_name: "PostgreSQL"))).to eq(sql)
    end

    # Rails before 6.0 doesn't pass the connection in the event.
    it "takes the adapter of the app's database when it isn't given the connection" do
      database = double("DatabaseConfig", adapter: "mysql2")
      stub_const("ActiveRecord::Base", double("ActiveRecord::Base", connection_db_config: database))

      expect(sql_subscriber.sanitize_sql(%(SELECT * FROM api_clients WHERE api_key = "made-up-api-key")))
        .to eq("SELECT * FROM api_clients WHERE api_key = ?")
    end

    # Half a string doesn't show whether it is a secret.
    it "ends a statement the cap cut inside a string with the placeholder and the marker" do
      sql = "INSERT INTO notes (title, body) VALUES ('Standup', '#{"made-up note " * 100}')"

      expect(sql_subscriber.sanitize_sql(sql)).to eq("INSERT INTO notes (title, body) VALUES ('Standup', ?...")
    end

    it "sends a tracked statement without its secrets, and with its ids" do
      sql_subscriber.subscribe!
      sql_subscriber.start_request_tracking

      ActiveSupport::Notifications.instrument(
        "sql.active_record",
        sql: "UPDATE `users` SET `users`.`otp_secret` = 'made-up-otp-secret' WHERE `users`.`id` = 42",
        name: "User Update", connection_id: 1, connection: double("Connection", adapter_name: "Trilogy")
      ) {}

      expect(sql_subscriber.stop_request_tracking.map { |a| a[:sql] })
        .to eq(["UPDATE `users` SET `users`.`otp_secret` = ? WHERE `users`.`id` = 42"])
    end

    it "counts statements that differ only in a secret as one" do
      sql_subscriber.subscribe!
      sql_subscriber.start_request_tracking

      %w[made-up-token another-token].each do |token|
        ActiveSupport::Notifications.instrument(
          "sql.active_record",
          sql: "SELECT * FROM sessions WHERE account_id = 7 AND token = '#{token}'", name: "Session Load", connection_id: 1
        ) {}
      end

      aggregates = sql_subscriber.stop_request_tracking
      expect(aggregates.map { |a| [a[:sql], a[:count]] }).to eq([["SELECT * FROM sessions WHERE account_id = 7 AND token = ?", 2]])
    end
  end

  it "tracks SQL queries during request processing" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!

    # Start request tracking
    sql_subscriber.start_request_tracking

    # Simulate SQL queries using instrument with proper timing
    start1 = Time.now
    finish1 = start1 + 0.001
    ActiveSupport::Notifications.publish("sql.active_record", start1, finish1, SecureRandom.uuid, {
      sql: "SELECT * FROM users",
      name: "User Load",
      cached: false,
      connection_id: 123
    })

    start2 = Time.now
    finish2 = start2 + 0.002
    ActiveSupport::Notifications.publish("sql.active_record", start2, finish2, SecureRandom.uuid, {
      sql: "UPDATE users SET last_login = NOW()",
      name: "User Update",
      cached: false,
      connection_id: 123
    })

    # Give notifications time to process
    sleep(0.1)

    # stop_request_tracking now returns aggregates sorted by total_duration_ms desc
    aggregates = sql_subscriber.stop_request_tracking

    expect(aggregates.length).to eq(2)
    sqls = aggregates.map { |a| a[:sql] }
    expect(sqls).to include("SELECT * FROM users")
    expect(sqls).to include("UPDATE users SET last_login = NOW()")

    select_agg = aggregates.find { |a| a[:sql] == "SELECT * FROM users" }
    expect(select_agg[:name]).to eq("User Load")
    expect(select_agg[:count]).to eq(1)
    expect(select_agg[:total_duration_ms]).to be_a(Numeric)
    expect(select_agg[:cached_count]).to eq(0)
    expect(select_agg[:n_plus_one]).to be false
  end

  it "tracks all queries during request processing" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!
    sql_subscriber.start_request_tracking

    # Simulate multiple unique queries
    5.times do |i|
      start = Time.now
      finish = start + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
        sql: "SELECT * FROM table#{i}",
        name: "Query #{i}",
        cached: false,
        connection_id: 123
      })
    end

    # Give notifications time to process
    sleep(0.1)

    aggregates = sql_subscriber.stop_request_tracking
    expect(aggregates.length).to eq(5)
    sqls = aggregates.map { |a| a[:sql] }
    expect(sqls).to include("SELECT * FROM table0")
    expect(sqls).to include("SELECT * FROM table4")
  end

  it "detects N+1 queries and captures backtrace at the threshold boundary" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!
    sql_subscriber.start_request_tracking

    # Fire the same logical query N_PLUS_ONE_THRESHOLD times with different literal IDs
    # (normalize_for_n_plus_one strips numeric literals so they collapse to one key)
    DeadBro::SqlSubscriber::N_PLUS_ONE_THRESHOLD.times do |i|
      start = Time.now
      finish = start + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
        sql: "SELECT * FROM posts WHERE user_id = #{i + 1}",
        name: "Post Load",
        cached: false,
        connection_id: 123
      })
    end

    sleep(0.1)

    aggregates = sql_subscriber.stop_request_tracking
    expect(aggregates.length).to eq(1)
    agg = aggregates.first
    expect(agg[:count]).to eq(DeadBro::SqlSubscriber::N_PLUS_ONE_THRESHOLD)
    expect(agg[:n_plus_one]).to be true
    # Backtrace is captured at the threshold boundary
    expect(agg[:backtrace]).to be_a(Array)
  end

  it "ignores SCHEMA queries" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!
    sql_subscriber.start_request_tracking

    # SCHEMA queries should be ignored
    start1 = Time.now
    finish1 = start1 + 0.001
    ActiveSupport::Notifications.publish("sql.active_record", start1, finish1, SecureRandom.uuid, {
      sql: "SELECT * FROM schema_migrations",
      name: "SCHEMA",
      cached: false,
      connection_id: 123
    })

    # Regular query should be tracked
    start2 = Time.now
    finish2 = start2 + 0.001
    ActiveSupport::Notifications.publish("sql.active_record", start2, finish2, SecureRandom.uuid, {
      sql: "SELECT * FROM users",
      name: "User Load",
      cached: false,
      connection_id: 123
    })

    # Give notifications time to process
    sleep(0.1)

    queries = sql_subscriber.stop_request_tracking
    expect(queries.length).to eq(1)
    expect(queries.first[:name]).to eq("User Load")
  end

  it "records transaction control statements sent under Rails' real name: TRANSACTION as breadcrumbs, deriving the verb from the SQL text" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!
    sql_subscriber.start_request_tracking

    # Rails' own adapters (MySQL/PostgreSQL/SQLite3, checked directly against
    # activerecord 7.1/8.x) log every transaction-control statement with the
    # single generic name "TRANSACTION" — the verb only exists in the SQL text
    # (internal_execute("BEGIN", "TRANSACTION", ...), etc.). This is the shape
    # that actually arrives in production, unlike literal name: "BEGIN" etc.
    [
      "BEGIN",
      "COMMIT",
      "ROLLBACK",
      "SAVEPOINT active_record_1",
      "RELEASE SAVEPOINT active_record_1",
      "ROLLBACK TO SAVEPOINT active_record_1"
    ].each do |sql|
      start = Time.now
      finish = start + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
        sql: sql,
        name: "TRANSACTION",
        cached: false,
        connection_id: 123
      })
    end

    start = Time.now
    finish = start + 0.001
    ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
      sql: "SELECT * FROM users",
      name: "User Load",
      cached: false,
      connection_id: 123
    })

    sleep(0.1)

    queries = sql_subscriber.stop_request_tracking
    txn_events = sql_subscriber.last_transaction_events

    expect(queries.length).to eq(1)
    expect(queries.first[:name]).to eq("User Load")
    expect(txn_events.map { |e| e[:event] }).to eq(
      ["BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE SAVEPOINT", "ROLLBACK TO SAVEPOINT"]
    )
    expect(txn_events).to all(include(duration_ms: be_a(Numeric)))
  end

  it "last_transaction_events consumes on read, so a later caller doesn't silently see a previous request's breadcrumbs" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!

    sql_subscriber.start_request_tracking
    start = Time.now
    finish = start + 0.001
    ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
      sql: "BEGIN", name: "TRANSACTION", cached: false, connection_id: 123
    })
    sleep(0.05)
    sql_subscriber.stop_request_tracking

    expect(sql_subscriber.last_transaction_events.map { |e| e[:event] }).to eq(["BEGIN"])
    # A second read without an intervening stop_request_tracking must not
    # return the same (now stale) breadcrumbs again.
    expect(sql_subscriber.last_transaction_events).to eq([])
  end

  it "also recognizes literal BEGIN/COMMIT/ROLLBACK/SAVEPOINT/RELEASE names, as a defensive fallback for older Rails/adapters" do
    skip unless defined?(ActiveSupport::Notifications)

    sql_subscriber.subscribe!
    sql_subscriber.start_request_tracking

    %w[BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE].each do |txn_name|
      start = Time.now
      finish = start + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
        sql: txn_name == "SAVEPOINT" ? "SAVEPOINT active_record_1" : txn_name,
        name: txn_name,
        cached: false,
        connection_id: 123
      })
    end

    start = Time.now
    finish = start + 0.001
    ActiveSupport::Notifications.publish("sql.active_record", start, finish, SecureRandom.uuid, {
      sql: "SELECT * FROM users",
      name: "User Load",
      cached: false,
      connection_id: 123
    })

    sleep(0.1)

    queries = sql_subscriber.stop_request_tracking
    txn_events = sql_subscriber.last_transaction_events

    expect(queries.length).to eq(1)
    expect(queries.first[:name]).to eq("User Load")

    expect(txn_events.map { |e| e[:event] }).to eq(%w[BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE])
    expect(txn_events).to all(include(duration_ms: be_a(Numeric)))
  end

  it "handles start_request_tracking and stop_request_tracking" do
    sql_subscriber.start_request_tracking
    expect(Thread.current[:dead_bro_sql_queries]).to be_a(Array)

    queries = sql_subscriber.stop_request_tracking
    expect(queries).to be_a(Array)
    expect(Thread.current[:dead_bro_sql_queries]).to be_empty
  end

  describe "nested job tracking (stack)" do
    it "tracking_active? returns false when no tracking, true when stack has frames" do
      expect(sql_subscriber.tracking_active?).to be false

      sql_subscriber.start_request_tracking
      expect(sql_subscriber.tracking_active?).to be true

      sql_subscriber.stop_request_tracking
      expect(sql_subscriber.tracking_active?).to be false
    end

    it "current_queries_array returns nil when no tracking, array when active" do
      expect(sql_subscriber.current_queries_array).to be_nil

      sql_subscriber.start_request_tracking
      current = sql_subscriber.current_queries_array
      expect(current).to be_a(Array)
      expect(current).to eq(Thread.current[:dead_bro_sql_queries].last)

      sql_subscriber.stop_request_tracking
      expect(sql_subscriber.current_queries_array).to be_nil
    end

    it "isolates queries per nested level (inner stop returns inner queries, outer stop returns outer)" do
      skip unless defined?(ActiveSupport::Notifications)

      sql_subscriber.subscribe!

      # Outer job starts
      sql_subscriber.start_request_tracking

      # Inner job starts (nested)
      sql_subscriber.start_request_tracking

      # One SQL during inner job
      start1 = Time.now
      finish1 = start1 + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start1, finish1, SecureRandom.uuid, {
        sql: "SELECT * FROM inner",
        name: "Inner",
        cached: false,
        connection_id: 1
      })
      sleep(0.05)

      # Inner job stops - should return only the inner query aggregate
      inner_queries = sql_subscriber.stop_request_tracking
      expect(inner_queries.length).to eq(1)
      expect(inner_queries.first[:sql]).to eq("SELECT * FROM inner")
      expect(inner_queries.first[:count]).to eq(1)

      # Two SQLs during outer job
      start2 = Time.now
      finish2 = start2 + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start2, finish2, SecureRandom.uuid, {
        sql: "SELECT * FROM outer1",
        name: "Outer1",
        cached: false,
        connection_id: 1
      })
      start3 = Time.now
      finish3 = start3 + 0.001
      ActiveSupport::Notifications.publish("sql.active_record", start3, finish3, SecureRandom.uuid, {
        sql: "SELECT * FROM outer2",
        name: "Outer2",
        cached: false,
        connection_id: 1
      })
      sleep(0.05)

      # Outer job stops - should return only the outer query aggregates
      outer_queries = sql_subscriber.stop_request_tracking
      expect(outer_queries.length).to eq(2)
      expect(outer_queries.map { |a| a[:sql] }).to contain_exactly("SELECT * FROM outer1", "SELECT * FROM outer2")
      expect(Thread.current[:dead_bro_sql_queries]).to be_empty
    end
  end

  it "has configuration for slow query threshold and EXPLAIN capture" do
    config = DeadBro::Configuration.new
    expect(config.slow_query_threshold_ms).to eq(500)
    expect(config.explain_enabled).to be false

    # Test configuration
    config.slow_query_threshold_ms = 1000
    config.explain_enabled = true
    expect(config.slow_query_threshold_ms).to eq(1000)
    expect(config.explain_enabled).to be true
  end

  it "determines if query should be explained" do
    DeadBro.configuration.explain_enabled = true
    # Fast query should not be explained
    expect(sql_subscriber.should_explain_query?(100, "SELECT * FROM users")).to be false

    # Slow query should be explained
    expect(sql_subscriber.should_explain_query?(600, "SELECT * FROM users")).to be true

    # SELECT with a trailing semicolon is fine
    expect(sql_subscriber.should_explain_query?(600, "SELECT * FROM users;")).to be true

    # Read-only CTEs are allowed
    expect(sql_subscriber.should_explain_query?(600, "WITH recent AS (SELECT * FROM orders) SELECT * FROM recent")).to be true

    # EXPLAIN queries should not be explained
    expect(sql_subscriber.should_explain_query?(600, "EXPLAIN SELECT * FROM users")).to be false

    # Empty queries should not be explained
    expect(sql_subscriber.should_explain_query?(600, "")).to be false

    # Transaction queries should not be explained
    expect(sql_subscriber.should_explain_query?(600, "BEGIN")).to be false
    expect(sql_subscriber.should_explain_query?(600, "COMMIT")).to be false
  end

  it "never explains statements that modify data (allowlist)" do
    DeadBro.configuration.explain_enabled = true

    expect(sql_subscriber.should_explain_query?(600, "INSERT INTO users (name) VALUES ('x')")).to be false
    expect(sql_subscriber.should_explain_query?(600, "UPDATE users SET name = 'x' WHERE id = 1")).to be false
    expect(sql_subscriber.should_explain_query?(600, "DELETE FROM users WHERE id = 1")).to be false
    expect(sql_subscriber.should_explain_query?(600, "DROP TABLE users")).to be false
    expect(sql_subscriber.should_explain_query?(600, "ALTER TABLE users ADD COLUMN x int")).to be false
    # Data-modifying CTEs are rejected even though they start with WITH
    expect(sql_subscriber.should_explain_query?(600, "WITH gone AS (DELETE FROM users RETURNING id) SELECT * FROM gone")).to be false
    # Multi-statement strings are rejected
    expect(sql_subscriber.should_explain_query?(600, "SELECT 1; DELETE FROM users")).to be false
  end

  it "requires the local opt-in — remote settings alone cannot enable EXPLAIN" do
    DeadBro.configuration.explain_enabled = false
    DeadBro.configuration.apply_remote_settings("explain_enabled" => true)

    expect(sql_subscriber.should_explain_query?(600, "SELECT * FROM users")).to be false
  end

  it "lets remote settings disable a locally-enabled EXPLAIN" do
    DeadBro.configuration.explain_enabled = true
    DeadBro.configuration.apply_remote_settings("explain_enabled" => false)

    expect(sql_subscriber.should_explain_query?(600, "SELECT * FROM users")).to be false
  end

  describe ".interpolate_sql_with_binds" do
    let(:connection) { double("Connection") }

    before do
      allow(connection).to receive(:quote) { |val| "'#{val}'" }
    end

    it "interpolates $N style placeholders (PostgreSQL)" do
      sql = "SELECT * FROM users WHERE id = $1 AND name = $2"
      binds = [1, "test"]

      interpolated = sql_subscriber.interpolate_sql_with_binds(sql, binds, connection)
      expect(interpolated).to eq("SELECT * FROM users WHERE id = '1' AND name = 'test'")
    end

    it "interpolates ? style placeholders (MySQL/SQLite)" do
      sql = "SELECT * FROM users WHERE id = ? AND name = ?"
      binds = [1, "test"]

      interpolated = sql_subscriber.interpolate_sql_with_binds(sql, binds, connection)
      expect(interpolated).to eq("SELECT * FROM users WHERE id = '1' AND name = 'test'")
    end

    it "handles ActiveRecord QueryAttribute objects" do
      sql = "SELECT * FROM users WHERE id = $1"

      # Mock QueryAttribute if it doesn't exist in standard env, but usually we just need an object responding to value_for_database
      attr = double("QueryAttribute", value_for_database: 123)
      binds = [attr]

      interpolated = sql_subscriber.interpolate_sql_with_binds(sql, binds, connection)
      expect(interpolated).to eq("SELECT * FROM users WHERE id = '123'")
    end

    it "returns original sql if binds are empty" do
      sql = "SELECT * FROM users"
      expect(sql_subscriber.interpolate_sql_with_binds(sql, [], connection)).to eq(sql)
      expect(sql_subscriber.interpolate_sql_with_binds(sql, nil, connection)).to eq(sql)
    end
  end

  describe ".safe_query_trace" do
    it "builds trace from filename/line/method" do
      data = {
        filename: "app/models/user.rb",
        line: 10,
        method: "find_by_email"
      }

      trace = sql_subscriber.safe_query_trace(data)
      expect(trace).to include("app/models/user.rb:10:in `find_by_email'")
    end

    it "filters sensitive information from paths" do
      data = {
        filename: "app/services/reset_password_token/validator.rb",
        line: 5,
        method: "validate"
      }

      # Should filter 'token'
      trace = sql_subscriber.safe_query_trace(data)
      expect(trace.first).to include("/[FILTERED]/")
      expect(trace.first).not_to include("token")
    end

    it "uses captured backtrace if available" do
      captured_backtrace = [
        "/gems/activerecord/lib/base.rb:100",
        "app/controllers/users_controller.rb:20:in `index'",
        "app/middleware/auth.rb:15:in `call'"
      ]

      trace = sql_subscriber.safe_query_trace({}, captured_backtrace)
      # Should include app frames
      expect(trace).to include("app/controllers/users_controller.rb:20:in `index'")
      # Should filter vendor/gem frames
      expect(trace).not_to include("/gems/activerecord/lib/base.rb:100")
    end
  end

  describe ".format_explain_result" do
    let(:connection) { double("Connection") }

    context "for PostgreSQL" do
      before { allow(connection).to receive(:adapter_name).and_return("PostgreSQL") }

      it "formats ActiveRecord::Result with rows" do
        # PG returns ActiveRecord::Result
        result = double("ActiveRecord::Result", rows: [["Seq Scan on users"], ["  Filter: (id = 1)"]])

        formatted = sql_subscriber.format_explain_result(result, connection)
        expect(formatted).to include("Seq Scan on users")
        expect(formatted).to include("Filter: (id = 1)")
      end
    end

    context "for MySQL" do
      before { allow(connection).to receive(:adapter_name).and_return("Mysql2") }

      it "formats Array of Hashes" do
        result = [
          {"id" => 1, "select_type" => "SIMPLE", "table" => "users", "type" => "const"}
        ]

        formatted = sql_subscriber.format_explain_result(result, connection)
        expect(formatted).to include("SIMPLE")
        expect(formatted).to include("const")
      end

      it "formats Mysql2::Result object" do
        # Mock Mysql2::Result object that responds to to_a
        result = double("Mysql2::Result")
        rows = [
          {"id" => 1, "select_type" => "SIMPLE", "table" => "users", "type" => "const"}
        ]
        allow(result).to receive(:to_a).and_return(rows)

        formatted = sql_subscriber.format_explain_result(result, connection)
        expect(formatted).to include("SIMPLE")
        expect(formatted).to include("const")
      end
    end

    context "for SQLite" do
      before { allow(connection).to receive(:adapter_name).and_return("SQLite3") }

      it "formats Array of Hashes" do
        result = [
          {"id" => 2, "parent" => 0, "detail" => "SCAN TABLE users"}
        ]

        formatted = sql_subscriber.format_explain_result(result, connection)
        expect(formatted).to include("SCAN TABLE users")
      end
    end
  end

  describe ".build_explain_query" do
    let(:connection) { double("Connection") }

    it "uses plan-only EXPLAIN for PostgreSQL (ANALYZE would execute the statement)" do
      allow(connection).to receive(:adapter_name).and_return("PostgreSQL")
      sql = "SELECT * FROM users"
      expect(sql_subscriber.build_explain_query(sql, connection)).to eq("EXPLAIN #{sql}")
    end

    it "uses plan-only EXPLAIN for MySQL (ANALYZE would execute the statement)" do
      allow(connection).to receive(:adapter_name).and_return("Mysql2")
      sql = "SELECT * FROM users"
      expect(sql_subscriber.build_explain_query(sql, connection)).to eq("EXPLAIN #{sql}")
    end

    it "uses EXPLAIN QUERY PLAN for SQLite" do
      allow(connection).to receive(:adapter_name).and_return("SQLite3")
      sql = "SELECT * FROM users"
      expect(sql_subscriber.build_explain_query(sql, connection)).to eq("EXPLAIN QUERY PLAN #{sql}")
    end

    it "defaults to EXPLAIN for others" do
      allow(connection).to receive(:adapter_name).and_return("Oracle")
      sql = "SELECT * FROM users"
      expect(sql_subscriber.build_explain_query(sql, connection)).to eq("EXPLAIN #{sql}")
    end
  end

  describe ".scrub_explain_plan" do
    it "blanks quoted string literals echoed in plan text" do
      plan = "Index Scan on users\n  Filter: ((email)::text = 'alice@example.com'::text)"
      scrubbed = sql_subscriber.scrub_explain_plan(plan)

      expect(scrubbed).not_to include("alice@example.com")
      expect(scrubbed).to include("Filter: ((email)::text = ?::text)")
    end

    it "leaves cost/row numbers intact" do
      plan = "Seq Scan on users  (cost=0.00..35.50 rows=2550 width=4)"
      expect(sql_subscriber.scrub_explain_plan(plan)).to eq(plan)
    end

    it "blanks the numbers a secret's column is compared with, and keeps the ids" do
      plan = <<~PLAN.chomp
        Index Scan using index_codes_on_otp_code on codes  (cost=0.29..8.31 rows=1 width=72)
          Index Cond: (otp_code = 482913)
          Filter: ((attempts < 3) AND (user_id = 42))
      PLAN

      expect(sql_subscriber.scrub_explain_plan(plan)).to eq(<<~PLAN.chomp)
        Index Scan using index_codes_on_otp_code on codes  (cost=0.29..8.31 rows=1 width=72)
          Index Cond: (otp_code = ?)
          Filter: ((attempts < 3) AND (user_id = 42))
      PLAN
    end

    # MySQL's tree format.
    it "keeps the estimates that follow a condition on its line" do
      plan = "-> Filter: ((codes.otp_code = 482913) and (codes.user_id = 42))  (cost=0.35 rows=1)"

      expect(sql_subscriber.scrub_explain_plan(plan))
        .to eq("-> Filter: ((codes.otp_code = ?) and (codes.user_id = 42))  (cost=0.35 rows=1)")
    end

    it "sends no plan rather than an unscrubbed one when scrubbing fails" do
      allow(DeadBro::SqlObfuscator).to receive(:obfuscate).and_raise(RegexpError)

      expect(sql_subscriber.scrub_explain_plan("Seq Scan on codes\n  Filter: (code = 482913)")).to be_nil
    end

    it "passes through non-strings" do
      expect(sql_subscriber.scrub_explain_plan(nil)).to be_nil
    end
  end

  describe ".start_explain_background" do
    let(:connection) { double("Connection", adapter_name: "PostgreSQL") }
    let(:connection_pool) { double("ConnectionPool") }
    let(:active_record) { double("ActiveRecord::Base") }
    let(:query_info) { {duration_ms: 1000} }

    before do
      stub_const("ActiveRecord::Base", active_record)
      allow(active_record).to receive(:connection).and_return(connection)
      allow(active_record).to receive(:connection_pool).and_return(connection_pool)
      # Background EXPLAIN now uses `connection_pool.with_connection { |conn| ... }`
      # so the pool manages checkout/checkin itself.
      allow(connection_pool).to receive(:with_connection).and_yield(connection)

      # Mock the safe interpolation
      allow(sql_subscriber).to receive(:interpolate_sql_with_binds).and_return("SELECT * FROM users WHERE id = '1'")

      # Mock the methods used inside the thread
      allow(connection).to receive(:quote).with(1).and_return("'1'")
      allow(connection).to receive(:select_all).and_return(double("Result", rows: [["Seq Scan"]]))
    end

    it "runs EXPLAIN in a background thread and updates query_info" do
      # We need to wait for the thread to complete in the test
      allow(Thread).to receive(:new).and_yield.and_return(double("Thread"))

      sql_subscriber.start_explain_background("SELECT * FROM users WHERE id = $1", 123, query_info, [1])

      expect(query_info[:explain_plan]).to include("Seq Scan")
      expect(sql_subscriber).to have_received(:interpolate_sql_with_binds)
      expect(connection).to have_received(:select_all)
    end

    # The log entry is sent with the request, and the database's message
    # quotes the statement it failed on.
    it "logs a failed EXPLAIN without the statement's secrets" do
      allow(Thread).to receive(:new).and_yield.and_return(double("Thread"))
      allow($stdout).to receive(:puts)
      allow(connection).to receive(:select_all)
        .and_raise(RuntimeError, %(syntax error at or near "FOR"\nLINE 1: EXPLAIN SELECT * FROM users WHERE token = 'made-up-token' AND id = 42))
      Thread.current[:dead_bro_logs] = []

      sql_subscriber.start_explain_background("SELECT * FROM users WHERE token = $1 AND id = $2", 123, query_info, ["made-up-token", 42])

      expect(Thread.current[:dead_bro_logs].map { |entry| entry[:msg] }).to eq(
        [%(Failed to capture EXPLAIN plan: syntax error at or near "FOR"\nLINE 1: EXPLAIN SELECT * FROM users WHERE token = ? AND id = 42)]
      )
      expect(query_info[:explain_plan]).to be_nil
    ensure
      Thread.current[:dead_bro_logs] = nil
    end
  end

  it "builds a request's frames only when it runs SQL" do
    sql_subscriber.subscribe!
    sql_subscriber.start_request_tracking

    expect(sql_subscriber.current_queries_array).to be_frozen.and be_empty
    expect(Thread.current[sql_subscriber::THREAD_LOCAL_AGGREGATES_KEY].last).to be_nil

    ActiveSupport::Notifications.instrument("sql.active_record", sql: "SELECT * FROM shipments WHERE id = $1", name: "Shipment Load") {}

    expect(sql_subscriber.current_queries_array.size).to eq(1)
    expect(sql_subscriber.stop_request_tracking.first[:count]).to eq(1)
  ensure
    sql_subscriber.reset_request_tracking
  end
end
