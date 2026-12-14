# frozen_string_literal: true

require "spec_helper"

RSpec.describe DeadBro::Secrets do
  describe ".name?" do
    it "takes a name for a secret's by a whole part of it, in any spelling" do
      %w[password user_password password_digest reset_password_token api_key apiKey API_KEY X-Amz-Signature clientSecret
        access-key otp_secret private_key pin pin_code encrypted_notes crypted_password user[token] oauth.token].each do |name|
        expect(described_class.name?(name)).to be(true), name
      end
    end

    it "doesn't by the letters of one inside another word" do
      %w[tokenizer secretary passenger_count design assigned_to pinned pin_id shipping keyword sort_key author monkey
        cardinality saltwater].each do |name|
        expect(described_class.name?(name)).to be(false), name
      end
    end

    it "doesn't take a count of tokens for one" do
      %w[token_count token_usage prompt_tokens max_tokens].each do |name|
        expect(described_class.name?(name)).to be(false), name
      end
    end
  end

  describe ".shaped?" do
    it "knows what keys, tokens and password hashes look like" do
      [
        "0123456789abcdef0123456789abcdef",
        "2::0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
        "AbCdEf0123456789GhIjKlMnOpQrStUvWx",
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJkYW5hIn0.c2lnbmF0dXJl",
        "$2a$12$K4nq1made0up0hash0value0uJ8mZ3xQw5vT7yB9dF1hL2nP4rS6tU8",
        "$argon2id$v=19$m=65536,t=2,p=1$made-up",
        "-----BEGIN CERTIFICATE-----\nmade-up",
        "postgres://app:made-up-password@db.example.com/shop",
        "Bearer made-up-token-0123456789"
      ].each do |text|
        expect(described_class.shaped?(text)).to be(true), text
      end
    end

    it "takes ids, names and text for what they are" do
      [
        "42", "550e8400-e29b-41d4-a716-446655440000", "Jordan Ellis", "user@localhost", "v1.2@3.4", "2026-12-02 10:15:00.123456",
        "how-to-rotate-an-api-key-in-2026-step-by-step", "A1b2C3d4", "0123456789abcdef", "https://example.com/orders/42",
        "ROUTING40VANSBEFOREBREAKFAST2026X1", "Bearer of good news"
      ].each do |text|
        expect(described_class.shaped?(text)).to be(false), text
      end
    end
  end

  describe ".holds_named?" do
    it "finds a secret under its name inside a larger value" do
      [
        %({"user_id":5,"reset_token":"made-up"}), "host=db.example.com password=made-up", %({:api_key=>"made-up"}),
        "Authorization: made-up", "user[password]=made-up&page=2", "https://app.example.com/done?token=made-up"
      ].each do |text|
        expect(described_class.holds_named?(text)).to be(true), text
      end
    end

    it "finds none in values that only talk about one, or name other things" do
      [%({"user_id":5,"locale":"en"}), "How to rotate a password", "at 10:15:00", "tokenizer: whitespace", "page=2&sort=name"].each do |text|
        expect(described_class.holds_named?(text)).to be(false), text
      end
    end
  end
end
