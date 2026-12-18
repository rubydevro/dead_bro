# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "dead_bro/http_instrumentation"

# E-mail addresses and phone numbers are sent masked in SQL and in URLs
# whatever the app's filter_parameters say: an app on Rails before 7.1, or
# one whose list is still [:password], filters neither.
RSpec.describe "Personal data" do
  def obfuscate(sql, adapter = "PostgreSQL")
    DeadBro::SqlObfuscator.obfuscate(sql, adapter)
  end

  describe DeadBro::Secrets do
    it "takes the names that hold an e-mail address or a phone number for personal" do
      %w[email Email work_email emailAddress e_mail emails phone phone_number mobile_phone cellPhone telephone
        mobile_number msisdn user[email] contact.phone].each do |name|
        expect(described_class.personal_name?(name)).to be(true), name
        expect(described_class.name?(name)).to be(true), name
      end
    end

    it "doesn't take the names that only say something about one" do
      %w[email_verified email_confirmed_at emailVerifiedAt email_template_id phone_type sms_phone_count gmail_id
        mailer voicemail_url phonetic headphones mobile].each do |name|
        expect(described_class.personal_name?(name)).to be(false), name
      end
    end

    it "finds an e-mail address in any text, from its @" do
      ["dana@example.com", "Write to dana.ellis+shop@mail.example.co.uk today", "a@b.io"].each do |text|
        expect(described_class.email?(text)).to be(true), text
        expect(described_class.shaped?(text)).to be(true), text
      end
      ["user@localhost", "v1.2@3.4", "@handle", "dana at example dot com"].each do |text|
        expect(described_class.email?(text)).to be(false), text
      end
    end

    it "looks for one in a long text in linear time" do
      text = "a" * 200_000 + "@" + "b." * 50_000

      expect { Timeout.timeout(1) { described_class.email?(text) } }.not_to raise_error
    end
  end

  describe "in SQL" do
    it "replaces the values of e-mail and phone columns with no filter_parameters" do
      sql = %(SELECT "users".* FROM "users" WHERE "users"."email" = 'dana@example.com' AND "users"."mobile_phone" = '+40722111222' ) +
        %(AND "users"."city" = 'Lisbon' AND "users"."email_verified" = 1)

      expect(obfuscate(sql)).to eq(
        %(SELECT "users".* FROM "users" WHERE "users"."email" = ? AND "users"."mobile_phone" = ? AND "users"."city" = 'Lisbon' AND "users"."email_verified" = 1)
      )
    end

    it "replaces them in the values of an INSERT and the SET of an UPDATE, on MySQL too" do
      expect(obfuscate("INSERT INTO `contacts` (`name`, `phone`, `email`) VALUES ('Dana Ellis', '555-0100', 'dana@example.com')", "Mysql2"))
        .to eq("INSERT INTO `contacts` (`name`, `phone`, `email`) VALUES ('Dana Ellis', ?, ?)")
      expect(obfuscate(%(UPDATE "users" SET "phone_number" = '555-0100', "name" = 'Dana' WHERE "users"."id" = 5)))
        .to eq(%(UPDATE "users" SET "phone_number" = ?, "name" = 'Dana' WHERE "users"."id" = 5))
    end

    it "replaces an e-mail address whatever its column is called" do
      sql = %(SELECT "accounts".* FROM "accounts" WHERE "accounts"."login" = 'dana@example.com' AND "accounts"."plan" = 'team')

      expect(obfuscate(sql)).to eq(%(SELECT "accounts".* FROM "accounts" WHERE "accounts"."login" = ? AND "accounts"."plan" = 'team'))
    end

    it "replaces a JSON document that holds one under its name" do
      sql = %(UPDATE "profiles" SET "data" = '{"phone":"555-0100","city":"Lisbon"}' WHERE "profiles"."id" = 5)

      expect(obfuscate(sql)).to eq(%(UPDATE "profiles" SET "data" = ? WHERE "profiles"."id" = 5))
    end
  end

  describe "in a request's query string" do
    it "filters e-mail and phone params, and e-mail addresses under any name" do
      url = "/contacts?email=dana%40example.com&phone=%2B15550142&q=dana@example.com&page=2&emailVerified=true"

      expect(DeadBro::Subscriber.filter_url(url))
        .to eq("/contacts?email=[FILTERED]&phone=[FILTERED]&q=[FILTERED]&page=2&emailVerified=true")
    end

    it "keeps a query string with none of them as it is" do
      url = "/orders?status=open&page=2"

      expect(DeadBro::Subscriber.filter_url(url)).to be(url)
    end
  end

  describe "in an outgoing request's URL" do
    it "filters e-mail and phone params, and e-mail addresses under any name" do
      url = "https://crm.example.com/contacts?work_email=dana@example.com&msisdn=40722111222&q=dana%40example.com&page=2"

      expect(DeadBro::HttpInstrumentation.safe_url(url))
        .to eq("https://crm.example.com/contacts?work_email=[FILTERED]&msisdn=[FILTERED]&q=[FILTERED]&page=2")
    end
  end
end
