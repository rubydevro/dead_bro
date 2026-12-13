# frozen_string_literal: true

module DeadBro
  # Tells the secrets among the values an app handles (its keys, passwords and
  # tokens) from the rest: the ids, names and dates that say what a request
  # did, which are sent as they are.
  #
  # Used for the values in an app's SQL and in the URLs of the requests it
  # sends to other services. (A request's own params are filtered by
  # Subscriber.sensitive_key? and the app's filter_parameters.) A value is
  # taken for a secret when what it is stored or sent under is named like one
  # (name?), or when it looks like one whatever it is called (value?).
  module Secrets
    # Subscriber's words, and more of what columns and API parameters are
    # called. Each stands for a whole part of a name (api_key, otp_secret,
    # clientSecret, X-Amz-Signature), not for its letters anywhere in one
    # (tokenizer, design). "identified" is how MySQL's statements name a
    # password: IDENTIFIED BY '...'.
    words = "#{DeadBro::Subscriber::SENSITIVE_WORDS}|credentials|secrets|passphrase|passcode|pwd|pin_?code|otp|salt|" \
      "signature|sig|hmac|jwt|bearer|identified|(?:private|encryption|signing|master)_?key"
    # Between two words of a name, "-" as well as "_": api-key is how a
    # header or a URL spells api_key.
    WORDS = words.gsub("_?", "[_-]?").freeze

    # "crypt" anywhere: encrypted_card, crypted_password, the crypt() and
    # pgp_sym_encrypt() functions. "pin" only as the whole name: a pin_id is
    # an id.
    NAME_RE = /(?<![A-Za-z0-9])(?:#{WORDS})(?![A-Za-z0-9])|crypt|\Apin\z/i
    # How many tokens a model read or wrote, not one that grants access.
    COUNTER_RE = /(?<![A-Za-z0-9])token_(?:count|usage|limit|budget|quota)(?![A-Za-z0-9])/i
    CAMEL_RE = /([a-z\d])([A-Z])/

    # Personal data sent masked whatever the app's filter_parameters say: an
    # e-mail address or a phone number, by the name it is stored or sent
    # under (email, work_email, emailAddress, phone, mobile_phone,
    # phone_number, telephone, msisdn). An app on Rails before 7.1, or one
    # whose list is still [:password], filters neither.
    PERSONAL_WORDS = "e[_-]?mails?|phones?|telephones?|mobile[_-]?numbers?|msisdn"
    PERSONAL_NAME_RE = /(?<![A-Za-z0-9])(?:#{PERSONAL_WORDS})(?![A-Za-z0-9])/i
    # Names that say something about the address or the number rather than
    # hold it: email_verified, email_confirmed_at, email_template_id,
    # phone_type. (phone_country_code isn't one: it is sent masked.)
    PERSONAL_ABOUT_RE = /(?:mails?|phones?|numbers?|msisdn)(?:[_-][a-z0-9]+)*?[_-](?:ids?|count|at|on|verified|confirmed|enabled|disabled|type|kind|status|templates?|notifications?|opt[_-]?in|opted[_-]?in|frequency|provider)(?![A-Za-z0-9])/i
    # The words above anywhere in a text: one cheap match tells that a query
    # string names none of them.
    PERSONAL_WORD_RE = /mail|phone|msisdn/i
    # An e-mail address anywhere in a text. Matched from its "@" only, so a
    # long text costs one try per "@" in it.
    EMAIL_RE = /(?<=[A-Za-z0-9._%+-])@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}/

    # Letters every name? has some of, in lower case: text with none of them
    # names no secret. Looking for these one after the other takes a
    # fraction of the time NAME_RE takes to try each of its words at each
    # character, which is what lets every statement an app runs be looked at
    # (see SqlObfuscator::Rules#may_name_secret?).
    LETTERS = %w[pass pwd pin secret ssn salt sig token key auth credential card cvv cvc crypt otp hmac jwt bearer identified
      mail phone msisdn].freeze

    # A name with a value under it, inside a larger value:
    # {"api_key":"..."}, password=..., user[token]=..., Authorization: ...
    ASSIGNED_RE = /([A-Za-z_][\w-]*)["'\]]?\s*(?:=>|[:=])/

    HEX_RE = /\h{32}/
    JWT_RE = /eyJ[\w-]{8,}\.[\w-]{8,}/
    PASSWORD_HASH_RE = /\A\$[A-Za-z\d-]{1,16}\$/
    PEM = "-----BEGIN "
    URL_CREDENTIALS_RE = %r{://[^/\s:@]+:[^/\s@]+@}
    BEARER_RE = %r{\bBearer\s+[\w\-+/=.~]{16,}}
    # One unbroken run of the characters random keys are written in.
    RANDOM_KEY_RE = %r{\A[A-Za-z0-9_\-+/=]{32,}\z}

    module_function

    # Whether a column, a param or a key is named like a secret, or like what
    # holds an e-mail address or a phone number (personal_name?).
    def name?(name)
      name = name.gsub(CAMEL_RE, '\1_\2') if CAMEL_RE.match?(name)
      (NAME_RE.match?(name) && !COUNTER_RE.match?(name)) || personal_snake_name?(name)
    end

    # Whether a param or a key is named like what holds an e-mail address or a
    # phone number.
    def personal_name?(name)
      name = name.gsub(CAMEL_RE, '\1_\2') if CAMEL_RE.match?(name)
      personal_snake_name?(name)
    end

    def personal_snake_name?(name)
      PERSONAL_NAME_RE.match?(name) && !PERSONAL_ABOUT_RE.match?(name)
    end

    # Whether text holds an e-mail address.
    def email?(text)
      text.include?("@") && EMAIL_RE.match?(text)
    end

    # Whether text may name or hold personal data: false tells that a query
    # string has none of it, at the cost of a couple of searches.
    def may_be_personal?(text)
      text.include?("@") || text.include?("%40") || PERSONAL_WORD_RE.match?(text)
    end

    # Whether text is a secret by the look of it, or holds one under its name.
    def value?(text)
      shaped?(text) || holds_named?(text)
    end

    # Whether text looks like a secret: a password hash ($2a$12$...,
    # $argon2id$...); 32 or more hexadecimal digits, which a key, a token or
    # a digest is written in; what API keys mostly are, 32 characters or
    # more of mixed-case letters and digits; a JWT; a PEM block; a URL with
    # credentials; an Authorization header; and, though it is no secret, an
    # e-mail address, which is personal data sent masked wherever it is. Not
    # one: a UUID, a number, a word, and an id that is shorter or all in one
    # case.
    #
    # Asked of every string of a statement that is read: what costs least
    # to tell comes first.
    def shaped?(text)
      return true if email?(text)

      size = text.bytesize
      return false if size < 8
      return true if text.getbyte(0) == 36 && PASSWORD_HASH_RE.match?(text)
      return true if size >= 32 && (HEX_RE.match?(text) || random_key?(text))

      (text.include?("eyJ") && JWT_RE.match?(text)) || text.include?(PEM) ||
        (text.include?("://") && URL_CREDENTIALS_RE.match?(text)) || (text.include?("Bearer") && BEARER_RE.match?(text))
    end

    def random_key?(text)
      RANDOM_KEY_RE.match?(text) && text.match?(/[a-z]/) && text.match?(/[A-Z]/) && text.match?(/\d/)
    end

    # Whether text holds a value under a secret's name. Given a block, the
    # block tells for each name whether it is a secret's.
    def holds_named?(text)
      return false unless text.include?(":") || text.include?("=")

      text.scan(ASSIGNED_RE) do |(name)|
        return true if block_given? ? yield(name) : name?(name)
      end
      false
    end
  end
end
