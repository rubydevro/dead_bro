# frozen_string_literal: true

require "spec_helper"

# A statement carries its values in its text whenever it doesn't use bind
# parameters. The secrets among them are replaced; the ids, names and dates
# that say what happened to which record are sent as they are.
RSpec.describe DeadBro::SqlObfuscator do
  def obfuscate(sql, adapter = "PostgreSQL", cut: false)
    described_class.obfuscate(sql, adapter, cut: cut)
  end

  # A Rails app whose config/initializers/filter_parameter_logging.rb lists
  # filters.
  def app_filter_parameters(filters)
    app_config = double("Rails::Application::Configuration", filter_parameters: filters)
    stub_const("Rails", double("Rails", application: double("Rails::Application", config: app_config)))
  end

  describe "what isn't a secret" do
    it "keeps ids, numbers, names and dates, and returns the statement itself" do
      [
        %(SELECT "authors".* FROM "authors" WHERE "authors"."id" = 42 LIMIT 1),
        %(SELECT "orders".* FROM "orders" WHERE "orders"."customer_id" IN (1001, 1002, 1003) AND "orders"."total" > 19.99),
        %(UPDATE "authors" SET "name" = 'Jordan Ellis', "updated_at" = '2026-12-02 10:15:00' WHERE "authors"."id" = 42),
        %(INSERT INTO "companies" ("name", "plan", "seats") VALUES ('Harbor Logistics', 'team', 25) RETURNING "id"),
        "SELECT * FROM shipments WHERE id = '550e8400-e29b-41d4-a716-446655440000' AND status IN ('packed', 'sent')"
      ].each do |sql|
        expect(obfuscate(sql)).to be(sql)
      end
    end

    it "keeps the ids of a table that is named like a secret" do
      sql = %(SELECT "api_keys".* FROM "api_keys" WHERE "api_keys"."id" = 7 AND "api_keys"."user_id" IN (1, 2, 3))

      expect(obfuscate(sql)).to eq(sql)
    end

    it "keeps names that only hold a secret's letters" do
      sql = "SELECT * FROM designs WHERE tokenizer = 'whitespace' AND pinned = 1 AND shipping_method = 'courier' AND pin_id = 9"

      expect(obfuscate(sql)).to eq(sql)
    end

    it "keeps how many tokens a model call took" do
      sql = %(UPDATE "model_calls" SET "prompt_tokens" = 1280, "token_count" = 1536 WHERE "model_calls"."id" = 7)

      expect(obfuscate(sql)).to eq(sql)
    end
  end

  describe "the value of a column named like a secret" do
    it "is replaced where it is compared, and the ids next to it are kept" do
      sql = %(SELECT "users".* FROM "users" WHERE "users"."id" = 42 AND "users"."api_key" = 'made-up-api-key' LIMIT 1)

      expect(obfuscate(sql)).to eq(%(SELECT "users".* FROM "users" WHERE "users"."id" = 42 AND "users"."api_key" = ? LIMIT 1))
    end

    # As `where("name = ? AND token = ?", ...)` writes it.
    it "is replaced inside a parenthesized condition, without the values beside it" do
      sql = %(SELECT "users".* FROM "users" WHERE (name = 'Jordan Ellis' AND token = 'made-up-token') ORDER BY "users"."id" ASC LIMIT 1)

      expect(obfuscate(sql)).to eq(%(SELECT "users".* FROM "users" WHERE (name = 'Jordan Ellis' AND token = ?) ORDER BY "users"."id" ASC LIMIT 1))
    end

    it "is replaced where it is set" do
      sql = %(UPDATE "users" SET "otp_secret" = 'made-up-otp-secret', "sign_in_count" = 7 WHERE "users"."id" = 42)

      expect(obfuscate(sql)).to eq(%(UPDATE "users" SET "otp_secret" = ?, "sign_in_count" = 7 WHERE "users"."id" = 42))
    end

    it "is replaced in a list, a pattern and a range" do
      sql = "SELECT * FROM sessions WHERE token IN ('made-up-token', 'another-token') OR auth_token LIKE 'made-up%' OR " \
        "pin_code BETWEEN 1000 AND 1999 OR device LIKE '%mobile%'"

      expect(obfuscate(sql)).to eq(
        "SELECT * FROM sessions WHERE token IN (?, ?) OR auth_token LIKE ? OR pin_code BETWEEN ? AND ? OR device LIKE '%mobile%'"
      )
    end

    # The statement is first searched for the letters these names have (see
    # Secrets::LETTERS): one that isn't found by them is never read.
    it "is replaced under every name DeadBro takes for a secret's" do
      words = DeadBro::Subscriber::SENSITIVE_WORDS.split("|") + %w[
        credentials secrets passphrase passcode pwd pin_?code otp salt signature sig hmac jwt bearer
        private_?key encryption_?key signing_?key master_?key
      ]
      names = words.flat_map { |word| [word.delete("?"), word.sub("_?", "")] }.uniq + %w[pin encrypted_notes]

      names.each do |name|
        expect(obfuscate("SELECT * FROM vault WHERE #{name} = 'made-up' AND id = 42")).to eq("SELECT * FROM vault WHERE #{name} = ? AND id = 42")
        expect(obfuscate(%(UPDATE "vault" SET "user_#{name.upcase}" = 'made-up' WHERE "id" = 42))).to eq(%(UPDATE "vault" SET "user_#{name.upcase}" = ? WHERE "id" = 42)) unless name == "pin"
      end
    end

    it "is replaced in a list of numbers, with a placeholder for each" do
      sql = "SELECT * FROM cards WHERE pin_code IN (1111, 2222,3333) AND holder_id IN (41, 42, 43) LIMIT 10, 20"

      expect(obfuscate(sql, "Mysql2")).to eq("SELECT * FROM cards WHERE pin_code IN (?, ?,?) AND holder_id IN (41, 42, 43) LIMIT 10, 20")
    end

    it "is replaced in an array" do
      sql = "UPDATE users SET recovery_secret = ARRAY['made-up-1', 'made-up-2'], plan = 'team' WHERE id = 42"

      expect(obfuscate(sql)).to eq("UPDATE users SET recovery_secret = ARRAY[?, ?], plan = 'team' WHERE id = 42")
    end

    it "is replaced when it is a number" do
      sql = "SELECT * FROM cards WHERE cvv = 123 AND card_number = 4000123412341234 AND holder_id = 42"

      expect(obfuscate(sql)).to eq("SELECT * FROM cards WHERE cvv = ? AND card_number = ? AND holder_id = 42")
    end

    it "is replaced whichever side it stands on, and through a function or a cast" do
      sql = "SELECT * FROM users WHERE 'made-up-token' = token AND lower(api_key) = lower('MADE-UP-API-KEY') AND " \
        "CAST(access_key AS text) = 'made-up-access-key' AND secret IS DISTINCT FROM 'made-up-secret' AND id = 42"

      expect(obfuscate(sql)).to eq(
        "SELECT * FROM users WHERE ? = token AND lower(api_key) = lower(?) AND CAST(access_key AS text) = ? AND " \
        "secret IS DISTINCT FROM ? AND id = 42"
      )
    end

    it "is told by the last part of a dotted name, in any quoting and case" do
      sql = %(SELECT * FROM public.accounts a WHERE a."apiKey" = 'made-up-api-key' AND public.accounts.CLIENT_SECRET = 'made-up-secret' AND a.region = 'eu')

      expect(obfuscate(sql)).to eq(%(SELECT * FROM public.accounts a WHERE a."apiKey" = ? AND public.accounts.CLIENT_SECRET = ? AND a.region = 'eu'))
    end

    it "is replaced in every branch of a CASE it is set to" do
      sql = "UPDATE accounts SET api_key = CASE WHEN region = 'eu' THEN 'made-up-eu-key' ELSE 'made-up-us-key' END, plan = 'team' WHERE id IN (1, 2)"

      expect(obfuscate(sql)).to eq("UPDATE accounts SET api_key = CASE WHEN region = ? THEN ? ELSE ? END, plan = 'team' WHERE id IN (1, 2)")
    end

    it "is replaced in a subquery it is compared with, but not in one beside it" do
      sql = "SELECT * FROM users WHERE api_key = (SELECT 'made-up-api-key') AND id IN (SELECT user_id FROM visits WHERE page = 'pricing')"

      expect(obfuscate(sql)).to eq("SELECT * FROM users WHERE api_key = (SELECT ?) AND id IN (SELECT user_id FROM visits WHERE page = 'pricing')")
    end

    it "is replaced in a subquery's own conditions" do
      sql = "SELECT * FROM users WHERE id IN (SELECT user_id FROM sessions WHERE token = 'made-up-token' AND device = 'mobile') AND active = 1"

      expect(obfuscate(sql)).to eq("SELECT * FROM users WHERE id IN (SELECT user_id FROM sessions WHERE token = ? AND device = 'mobile') AND active = 1")
    end

    it "is replaced when a JSON key names the secret" do
      sql = "SELECT * FROM accounts WHERE settings->>'api_key' = 'made-up-api-key' AND settings->>'theme' = 'dark'"

      expect(obfuscate(sql)).to eq("SELECT * FROM accounts WHERE settings->>? = ? AND settings->>'theme' = 'dark'")
    end

    it "is replaced when it is passed to a function that encrypts" do
      sql = "SELECT * FROM users WHERE email = 'dana@example.com' AND password_hash = crypt('made-up-password', password_hash)"

      expect(obfuscate(sql)).to eq("SELECT * FROM users WHERE email = 'dana@example.com' AND password_hash = crypt(?, password_hash)")
    end

    it "is replaced in the statements that set a database user's password" do
      expect(obfuscate("ALTER USER reporting WITH PASSWORD 'made-up-password'")).to eq("ALTER USER reporting WITH PASSWORD ?")
      expect(obfuscate("CREATE USER 'reporting'@'%' IDENTIFIED BY 'made-up-password'", "Mysql2")).to eq("CREATE USER ?@? IDENTIFIED BY ?")
    end
  end

  describe "the values of an INSERT" do
    it "are matched to the column list" do
      sql = %(INSERT INTO "users" ("email", "encrypted_password", "api_key", "sign_in_count") ) +
        %(VALUES ('dana@example.com', 'made-up-password-hash', 'made-up-api-key', 3) RETURNING "id")

      expect(obfuscate(sql)).to eq(
        %(INSERT INTO "users" ("email", "encrypted_password", "api_key", "sign_in_count") VALUES ('dana@example.com', ?, ?, 3) RETURNING "id")
      )
    end

    # As insert_all writes it.
    it "are matched in every row, past functions and commas in a value" do
      sql = %(INSERT INTO "users" ("name","api_key","created_at") VALUES ('Ellis, Jordan', 'made-up-key-1', CURRENT_TIMESTAMP), ) +
        %((concat('Dana', ' ', 'Whitfield'), upper('made-up-key-2'), now()) ON CONFLICT ("name") DO NOTHING RETURNING "id")

      expect(obfuscate(sql)).to eq(
        %(INSERT INTO "users" ("name","api_key","created_at") VALUES ('Ellis, Jordan', ?, CURRENT_TIMESTAMP), ) +
        %((concat('Dana', ' ', 'Whitfield'), upper(?), now()) ON CONFLICT ("name") DO NOTHING RETURNING "id")
      )
    end

    it "are matched when they are numbers in a row" do
      sql = "INSERT INTO cards (holder_id, cvv, expires_in) VALUES (42, 123, 2030), (43, 456, 2031)"

      expect(obfuscate(sql)).to eq("INSERT INTO cards (holder_id, cvv, expires_in) VALUES (42, ?, 2030), (43, ?, 2031)")
    end

    it "are replaced in what follows the rows too" do
      sql = "INSERT INTO `users` (`name`, `token`) VALUES ('Dana', 'made-up-token') ON DUPLICATE KEY UPDATE `token` = 'made-up-token', `name` = 'Dana'"

      expect(obfuscate(sql, "Mysql2")).to eq(
        "INSERT INTO `users` (`name`, `token`) VALUES ('Dana', ?) ON DUPLICATE KEY UPDATE `token` = ?, `name` = 'Dana'"
      )
    end

    it "are replaced when a value is encrypted on its way in" do
      sql = "INSERT INTO users (name, pass) VALUES ('Dana', crypt('made-up-password', gen_salt('bf')))"

      expect(obfuscate(sql)).to eq("INSERT INTO users (name, pass) VALUES ('Dana', crypt(?, gen_salt(?)))")
    end

    it "lose their strings when there is no column list to match them to" do
      sql = "INSERT INTO accounts VALUES (7, 'Dana', 'made-up-password')"

      expect(obfuscate(sql)).to eq("INSERT INTO accounts VALUES (7, ?, ?)")
    end

    it "are all replaced when a row doesn't have the columns' number of values" do
      sql = "INSERT INTO accounts (id, name, api_key) VALUES (7, 'made-up-api-key')"

      expect(obfuscate(sql)).to eq("INSERT INTO accounts (id, name, api_key) VALUES (?, ?)")
    end

    it "are all replaced when they come from a SELECT into a secret's column" do
      sql = "INSERT INTO accounts (id, api_key) SELECT 7, 'made-up-api-key' WHERE NOT EXISTS (SELECT 1 FROM accounts WHERE id = 7)"

      expect(obfuscate(sql)).to eq("INSERT INTO accounts (id, api_key) SELECT ?, ? WHERE NOT EXISTS (SELECT ? FROM accounts WHERE id = ?)")
    end

    it "are kept when they come from a SELECT into other columns" do
      sql = "INSERT INTO archive (id, name) SELECT 7, 'Dana' WHERE NOT EXISTS (SELECT 1 FROM archive WHERE id = 7)"

      expect(obfuscate(sql)).to eq(sql)
    end

    # The rows come before the names of their columns.
    it "lose their strings in a VALUES list a secret's column is updated from" do
      sql = "UPDATE accounts SET api_key = v.api_key FROM (VALUES (1, 'made-up-key-1'), (2, 'made-up-key-2')) AS v (id, api_key) WHERE accounts.id = v.id"

      expect(obfuscate(sql)).to eq("UPDATE accounts SET api_key = v.api_key FROM (VALUES (1, ?), (2, ?)) AS v (id, api_key) WHERE accounts.id = v.id")
    end
  end

  describe "a value that looks like a secret, whatever its column is called" do
    it "is replaced when it is 32 or more hexadecimal digits" do
      sql = "SELECT * FROM visits WHERE session_id = '2::0123456789abcdef0123456789abcdef' AND user_id = 9"

      expect(obfuscate(sql)).to eq("SELECT * FROM visits WHERE session_id = ? AND user_id = 9")
    end

    it "is replaced when it is a JWT" do
      sql = "UPDATE integrations SET value = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJkYW5hIn0.c2lnbmF0dXJl' WHERE kind = 'chat'"

      expect(obfuscate(sql)).to eq("UPDATE integrations SET value = ? WHERE kind = 'chat'")
    end

    it "is replaced when it is a password hash" do
      sql = %(UPDATE "users" SET "remember_digest" = '$2a$12$K4nq1made0up0hash0value0uJ8mZ3xQw5vT7yB9dF1hL2nP4rS6tU8' WHERE "users"."id" = 42)

      expect(obfuscate(sql)).to eq(%(UPDATE "users" SET "remember_digest" = ? WHERE "users"."id" = 42))
    end

    it "is replaced when it is a long run of mixed-case letters and digits" do
      sql = "SELECT * FROM integrations WHERE value = 'AbCdEf0123456789GhIjKlMnOpQrStUvWx' AND kind = 'payments'"

      expect(obfuscate(sql)).to eq("SELECT * FROM integrations WHERE value = ? AND kind = 'payments'")
    end

    it "is replaced when it is a PEM block or a URL with credentials" do
      pem = "-----BEGIN #{%w[PRIVATE KEY].join(" ")}-----\nmade-up\n-----END"
      sql = "UPDATE endpoints SET cert = '#{pem}', callback = 'https://billing:made-up-password@pay.example.com/hooks' WHERE id = 3"

      expect(obfuscate(sql)).to eq("UPDATE endpoints SET cert = ?, callback = ? WHERE id = 3")
    end

    it "is replaced when it is a document that holds a secret under its name" do
      sql = %(INSERT INTO "jobs" ("queue", "arguments") VALUES ('mailers', '{"user_id":5,"reset_token":"made-up-token"}'), ) +
        %(('default', '{"user_id":5,"locale":"en"}'))

      expect(obfuscate(sql)).to eq(%(INSERT INTO "jobs" ("queue", "arguments") VALUES ('mailers', ?), ('default', '{"user_id":5,"locale":"en"}')))
    end

    it "is kept when it is a UUID, a short code or plain text about secrets" do
      sql = "SELECT * FROM notes WHERE id = '550e8400-e29b-41d4-a716-446655440000' AND code = 'A1b2C3d4' AND " \
        "title = 'How to rotate a password' AND slug = 'how-to-rotate-an-api-key-in-2026-step-by-step'"

      expect(obfuscate(sql)).to eq(sql)
    end
  end

  describe "the app's filter_parameters" do
    it "name columns too, wherever they are part of a column's name" do
      app_filter_parameters([:passw, :email, :_key, "phone"])
      sql = %(SELECT "users".* FROM "users" WHERE "users"."email" = 'dana@example.com' AND "users"."work_phone" = '555-0100' AND ) +
        %("users"."license_key" = 'made-up-license' AND "users"."city" = 'Lisbon')

      expect(obfuscate(sql)).to eq(
        %(SELECT "users".* FROM "users" WHERE "users"."email" = ? AND "users"."work_phone" = ? AND "users"."license_key" = ? AND "users"."city" = 'Lisbon')
      )
    end

    it "match a column as a pattern does, anchored or not" do
      app_filter_parameters([/\Acode\z/, /iban/i])
      sql = "SELECT * FROM transfers WHERE code = 'made-up-code' AND postal_code = '1100-148' AND sender_IBAN = 'made-up-iban' AND amount = 250"

      expect(obfuscate(sql)).to eq("SELECT * FROM transfers WHERE code = ? AND postal_code = '1100-148' AND sender_IBAN = ? AND amount = 250")
    end

    it "hide a document that holds one of them" do
      app_filter_parameters([:email])
      sql = %(UPDATE "profiles" SET "data" = '{"email":"dana@example.com","city":"Lisbon"}', "notes" = 'prefers email' WHERE "profiles"."id" = 5)

      expect(obfuscate(sql)).to eq(%(UPDATE "profiles" SET "data" = ?, "notes" = 'prefers email' WHERE "profiles"."id" = 5))
    end

    it "are read again when the list changes" do
      sql = "SELECT * FROM users WHERE nickname = 'jordan.ellis'"

      app_filter_parameters([:passw])
      expect(obfuscate(sql)).to eq(sql)

      app_filter_parameters([:passw, :nickname])
      expect(obfuscate(sql)).to eq("SELECT * FROM users WHERE nickname = ?")
    end

    it "don't use procs, which take a param and its value" do
      app_filter_parameters([->(key, value) { value.replace("***") if key == "nickname" }])
      sql = "SELECT * FROM users WHERE nickname = 'jordan.ellis' AND token = 'made-up-token'"

      expect(obfuscate(sql)).to eq("SELECT * FROM users WHERE nickname = 'jordan.ellis' AND token = ?")
    end
  end

  describe "on every database" do
    it "returns a statement without literals as it is" do
      sql = %(SELECT "users".* FROM "users" WHERE "users"."api_key" = $1 LIMIT $2)

      expect(obfuscate(sql)).to be(sql)
    end

    it "keeps the digits of names and of bind placeholders" do
      sql = %(SELECT t1.column_2, "2fa_codes"."code" FROM orders_2026 t1 JOIN "2fa_codes" ON t1.id = $1::int8 WHERE t1.token = 'made-up-token' AND t1.total > 99)

      expect(obfuscate(sql)).to eq(
        %(SELECT t1.column_2, "2fa_codes"."code" FROM orders_2026 t1 JOIN "2fa_codes" ON t1.id = $1::int8 WHERE t1.token = ? AND t1.total > 99)
      )
    end

    it "reads a doubled quote as part of the string" do
      sql = "SELECT * FROM notes WHERE token = 'it''s made-up' AND title = 'It''s here'"

      expect(obfuscate(sql)).to eq("SELECT * FROM notes WHERE token = ? AND title = 'It''s here'")
    end

    it "replaces a string the length cap cut short, up to the cut" do
      sql = "INSERT INTO users (email, api_key) VALUES ('dana@example.com', 'made-up-api-k"

      expect(obfuscate(sql, cut: true)).to eq("INSERT INTO users (email, api_key) VALUES ('dana@example.com', ?")
    end

    # A secret can't be told by half its look.
    it "replaces a cut string whatever its column" do
      sql = "UPDATE pages SET title = 'Welcome', body = 'A long page that the cap cu"

      expect(obfuscate(sql, cut: true)).to eq("UPDATE pages SET title = 'Welcome', body = ?")
    end

    # '...' = token, cut before the name: what the value belongs to isn't known.
    it "replaces the values a cut statement ends in before the name they belong to" do
      expect(obfuscate("SELECT * FROM users WHERE id = 42 AND 'made-up-token' = tok", cut: true))
        .to eq("SELECT * FROM users WHERE id = 42 AND ? = tok")
      expect(obfuscate("SELECT * FROM users WHERE password = 'made-up' AND id = 42 AND 'made-up-token'", cut: true))
        .to eq("SELECT * FROM users WHERE password = ? AND id = 42 AND ?")
    end

    it "keeps the ids a cut statement ends in after their name" do
      sql = %q<SELECT "posts".* FROM "posts" WHERE "posts"."token" = 'made-up-token' AND "posts"."author_id" IN (1001, 1002, 1003,>

      expect(obfuscate(sql, cut: true))
        .to eq('SELECT "posts".* FROM "posts" WHERE "posts"."token" = ? AND "posts"."author_id" IN (1001, 1002, 1003,')
    end

    it "keeps comments as they are, and a quote in one doesn't open a string" do
      sql = "SELECT * FROM users -- don't use the index\n WHERE token = 'made-up-token' /*application='Shop',action='index'*/"

      expect(obfuscate(sql)).to eq("SELECT * FROM users -- don't use the index\n WHERE token = ? /*application='Shop',action='index'*/")
    end

    it "keeps a quoted name with a quote in it" do
      sql = %(SELECT name AS "Customer's name" FROM customers WHERE token = 'made-up-token')

      expect(obfuscate(sql)).to eq(%(SELECT name AS "Customer's name" FROM customers WHERE token = ?))
    end

    it "replaces the right text after characters of more than one byte" do
      sql = "UPDATE users SET name = 'Zoë Müller 🚚', token = 'made-up-tökén', city = 'Kraków' WHERE id = 42"

      expect(obfuscate(sql)).to eq("UPDATE users SET name = 'Zoë Müller 🚚', token = ?, city = 'Kraków' WHERE id = 42")
    end

    it "reads each of several statements on its own" do
      sql = "UPDATE users SET token = 'made-up-token' WHERE id = 1; UPDATE users SET name = 'Dana' WHERE id = 2"

      expect(obfuscate(sql)).to eq("UPDATE users SET token = ? WHERE id = 1; UPDATE users SET name = 'Dana' WHERE id = 2")
    end
  end

  describe "on PostgreSQL" do
    it "doesn't read a backslash as an escape" do
      sql = %q(SELECT * FROM imports WHERE folder = 'C:\exports\' AND token = 'made-up-token')

      expect(obfuscate(sql)).to eq(%q(SELECT * FROM imports WHERE folder = 'C:\exports\' AND token = ?))
    end

    it "does in an E string" do
      sql = %q(SELECT * FROM notes WHERE title = E'It\'s here' AND token = E'made\'up')

      expect(obfuscate(sql)).to eq(%q(SELECT * FROM notes WHERE title = E'It\'s here' AND token = ?))
    end

    it "reads dollar-quoted strings" do
      sql = "SELECT $$it's fine$$ FROM notes WHERE id = $1 AND token = $t$made-up 'token'$t$ AND body = $body$plain$body$"

      expect(obfuscate(sql)).to eq("SELECT $$it's fine$$ FROM notes WHERE id = $1 AND token = ? AND body = $body$plain$body$")
    end
  end

  describe "on MySQL" do
    it "reads a backslash as an escape" do
      sql = %q(SELECT * FROM `notes` WHERE `title` = 'It\'s here' AND `token` = 'made\'up' AND `id` = 5)

      expect(obfuscate(sql, "Mysql2")).to eq(%q(SELECT * FROM `notes` WHERE `title` = 'It\'s here' AND `token` = ? AND `id` = 5))
    end

    it "reads double quotes as strings, which other databases read as names" do
      sql = %(SELECT * FROM users WHERE api_key = "made-up-api-key" AND name = "Dana")

      expect(obfuscate(sql, "Trilogy")).to eq(%(SELECT * FROM users WHERE api_key = ? AND name = "Dana"))
      expect(obfuscate(sql, "PostgreSQL")).to eq(sql)
    end

    # With ANSI_QUOTES the server takes double quotes for names.
    it "takes a double-quoted secret's name for one, and replaces it with its value" do
      sql = %(SELECT * FROM "users" WHERE "users"."api_key" = 'made-up-api-key' AND "users"."city" = 'Lisbon')

      expect(obfuscate(sql, "Mysql2")).to eq(%(SELECT * FROM "users" WHERE ?.? = ? AND "users"."city" = 'Lisbon'))
    end

    it "takes # and -- before a space for comments" do
      sql = "SELECT 5--3 FROM dual WHERE token = 'made-up-token' # don't cache\n AND region = 'eu' -- nor this"

      expect(obfuscate(sql, "Mysql2")).to eq("SELECT 5--3 FROM dual WHERE token = ? # don't cache\n AND region = 'eu' -- nor this")
    end

    it "replaces a string cut right after a backslash" do
      sql = "UPDATE `users` SET `name` = 'Dana', `api_key` = 'made-up-api-key\\"

      expect(obfuscate(sql, "Mysql2", cut: true)).to eq("UPDATE `users` SET `name` = 'Dana', `api_key` = ?")
    end
  end

  describe "without an adapter" do
    it "reads the statement as every database but MySQL does" do
      sql = %(SELECT "users".* FROM "users" WHERE "users"."password" = 'made-up-password' AND "users"."city" = 'Lisbon')

      expect(obfuscate(sql, nil)).to eq(%(SELECT "users".* FROM "users" WHERE "users"."password" = ? AND "users"."city" = 'Lisbon'))
    end

    # MySQL reads \' as part of the string, every other database as its end.
    it "keeps nothing from the first string on when a quote could be read both ways" do
      sql = %q(SELECT * FROM users WHERE id = 42 AND name = 'O\'Brien' AND token = 'made-up-token')

      expect(obfuscate(sql, nil)).to eq("SELECT * FROM users WHERE id = 42 AND name = ?")
    end
  end
end
