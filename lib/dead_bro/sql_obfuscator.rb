# frozen_string_literal: true

require "strscan"

begin
  require "concurrent/map"
rescue LoadError
  # Rails brings concurrent-ruby. Without it a Hash holds the names.
end

module DeadBro
  # Replaces the secrets in a SQL statement with "?", and nothing else: the
  # ids, names, dates and amounts a statement carries say what happened to
  # which record, and are sent as they are.
  #
  # A statement has its values in its text whenever it doesn't use bind
  # parameters: always with MySQL's adapters, with PostgreSQL when prepared
  # statements are off (PgBouncer, or Rails' query log tags, which turn them
  # off), and on every database for `where("token = ?", token)`, `insert_all`
  # and hand-written SQL.
  #
  # A literal, string or number, is replaced when
  #
  # - it belongs to something named like a secret, by DeadBro's own names
  #   (Secrets.name?) or the app's filter_parameters: the column it is
  #   compared with or assigned to, the column it is inserted into, the JSON
  #   key it is looked up by, the function it is passed to (crypt('...')) or
  #   the keyword it follows (PASSWORD '...', IDENTIFIED BY '...');
  # - it looks like a secret wherever it stands (Secrets.shaped?), or is a
  #   document that holds one under its name ('{"api_key": "..."}');
  # - what it is can't be told: the strings of an INSERT without a column
  #   list, and a string the length cap cut short
  #   (SqlSubscriber.sanitize_sql).
  #
  # Kept as they are: every other literal, names, quoted or not, keywords,
  # bind placeholders (`$1`, `?`) and comments, which hold what the app's code
  # wrote (query log tags, optimizer hints) rather than its data.
  #
  # MySQL reads two things differently from every other database, and reading
  # them wrong would end a string early and leave the rest of it in the text:
  # a backslash escapes the quote after it, and double quotes hold a string
  # rather than a name. So a statement is read by MySQL's rules or by
  # everyone else's, depending on the adapter it ran on.
  #
  # This runs on every statement of every request. Most are returned after a
  # look for what could make one of their values a secret; only the ones that
  # name a secret, or hold what looks like one, are read word by word.
  module SqlObfuscator
    MYSQL_ADAPTER = /mysql|trilogy|maria|tidb/i

    BLOCK_COMMENT = %r{/\*.*?(?:\*/|\z)}m
    LINE_COMMENT = /--[^\n]*/
    # MySQL takes "--" for a comment only before a space: 5--3 is 8.
    MYSQL_LINE_COMMENT = /(?:--(?=\s|\z)|\#)[^\n]*/
    BACKTICK_NAME = /`(?>[^`]+|``)*(?:`|\z)/
    QUOTED_NAME = /"(?>[^"]+|"")*(?:"|\z)/

    # Each string also ends where the text does: one the length cap cut
    # short is still a value.
    STRING = /'(?>[^']+|'')*(?:'|\z)/
    # E'it\'s': PostgreSQL's strings with backslash escapes.
    ESCAPE_STRING = /[eE]'(?>[^'\\]+|\\.|'')*(?:'|\\?\z)/m
    MYSQL_STRING = /'(?>[^'\\]+|\\.|'')*(?:'|\\?\z)/m
    MYSQL_DOUBLE_QUOTED_STRING = /"(?>[^"\\]+|\\.|"")*(?:"|\\?\z)/m
    NUMBER = /(?:0[xX]\h+|0[bB][01]+|\d[\d_]*(?:\.\d*)?(?:[eE][+-]?\d+)?|(?<![\w$])\.\d+(?:[eE][+-]?\d+)?)(?!\w)/

    # Whole numbers with commas between them, taken in one piece: the ids of
    # an IN list can be most of a statement.
    NUMBER_LIST = /\d+(?:\s*,\s*\d+)+(?![\w.])/

    # What a statement is read as, one piece per match: a word (a keyword or
    # a name), one of the marks its structure shows in, a quoted name, a
    # string, a number or a list of them, a name that starts with a digit
    # (2fa_codes), a bind placeholder ($1) or a comment. Operators and
    # spaces are passed over. The pieces found most often come first.
    TOKEN = %r{
      (?![eE]')[A-Za-z_][\w$]*
      |[(),;\[\]]
      |#{QUOTED_NAME}|#{BACKTICK_NAME}
      |#{STRING}|#{ESCAPE_STRING}
      |(?<list>#{NUMBER_LIST})|(?<number>#{NUMBER})|\.
      |\d[\w$]*
      |\$\d+|\$(?<tag>[A-Za-z_]\w*|)\$.*?(?:\$\k<tag>\$|\z)
      |#{BLOCK_COMMENT}|#{LINE_COMMENT}
    }mx
    MYSQL_TOKEN = %r{
      [A-Za-z_][\w$]*
      |[(),;\[\]]
      |#{BACKTICK_NAME}
      |#{MYSQL_STRING}|#{MYSQL_DOUBLE_QUOTED_STRING}
      |(?<list>#{NUMBER_LIST})|(?<number>#{NUMBER})|\.
      |\d[\w$]*
      |#{BLOCK_COMMENT}|#{MYSQL_LINE_COMMENT}
    }mx

    # A string that ends in its closing quote, not at the end of the text.
    CLOSED_STRING = /\A(?:'(?>[^']+|'')*'|[eE]'(?>[^'\\]+|\\.|'')*'|\$(?<tag>[A-Za-z_]\w*|)\$.*\$\k<tag>\$)\z/m
    MYSQL_CLOSED_STRING = /\A(?:'(?>[^'\\]+|\\.|'')*'|"(?>[^"\\]+|\\.|"")*")\z/m

    # A statement with none of these has no literal: most of PostgreSQL's,
    # which carry their values as binds, are returned without a second look.
    MAY_HOLD_LITERAL = /'|(?<![\w$])\d|\$[A-Za-z_$]/
    MYSQL_MAY_HOLD_LITERAL = /['"]|(?<![\w$])\d/

    # A quote after an odd number of backslashes: MySQL reads it as part of
    # the string, every other database as the string's end.
    AMBIGUOUS_QUOTE = /(?<!\\)(?:\\\\)*\\'/

    # What Secrets.shaped? looks for, as it shows in a statement's text (see
    # may_hold_shaped_secret?): a string that starts like a random key or a
    # password hash, and the hexadecimal digits.
    QUOTED_RANDOM_KEY = %r{['"$][A-Za-z0-9_\-+/=]{32}}
    QUOTED_PASSWORD_HASH = /['"$]\$[A-Za-z\d-]{1,16}\$/
    HEX_BYTE = Array.new(256) { |byte| byte.chr.match?(/\h/) }.freeze

    # INSERT INTO accounts VALUES (...), INSERT INTO accounts SELECT ...: no
    # column list to match the values to.
    INSERT_WITHOUT_COLUMNS = %r{\A(?:\s+|/\*.*?\*/)*(?:INSERT|REPLACE)\b[^()]*?\b(?:VALUES|SELECT)\b}im

    # What the words that shape a statement do to the reading of it (see
    # Reader). Every other word is a name.
    KEYWORDS = {
      "AND" => :and, "OR" => :clause, "WHERE" => :clause, "ON" => :clause, "HAVING" => :clause, "JOIN" => :clause,
      "GROUP" => :clause, "ORDER" => :clause, "LIMIT" => :clause, "OFFSET" => :clause, "RETURNING" => :clause,
      "UNION" => :clause, "INTERSECT" => :clause, "EXCEPT" => :clause, "USING" => :clause, "INTO" => :clause,
      "WINDOW" => :clause, "FETCH" => :clause, "THEN" => :clause, "ELSE" => :clause, "UPDATE" => :clause,
      "DELETE" => :clause, "SET" => :set, "FROM" => :from, "SELECT" => :select, "WITH" => :with,
      "INSERT" => :insert, "REPLACE" => :insert, "VALUES" => :values, "ROW" => :row,
      "CASE" => :case, "WHEN" => :when, "END" => :end, "BETWEEN" => :between, "DISTINCT" => :distinct,
      "NOT" => :opener, "BY" => :opener, "AS" => :opener
    }.freeze

    module_function

    # sql with its secrets replaced. adapter_name: the adapter the statement
    # ran on ("Mysql2", "PostgreSQL", ...), nil when it isn't known. cut:
    # whether sql is only the start of the statement, which may then end in
    # the middle of a string: a secret can't be told by half its look, so
    # such a string is replaced whatever it belongs to.
    def obfuscate(sql, adapter_name = nil, cut: false)
      mysql = !adapter_name.nil? && MYSQL_ADAPTER.match?(adapter_name)
      return sql unless sql.match?(mysql ? MYSQL_MAY_HOLD_LITERAL : MAY_HOLD_LITERAL)

      # Without the adapter there is no telling which way to read such a
      # quote, and the wrong way leaves part of a string in the text: nothing
      # is kept from the statement's first string on.
      if adapter_name.nil? && sql.match?(AMBIGUOUS_QUOTE)
        sql = "#{sql[0, sql.index("'")]}?"
      end

      rules = Rules.current
      return sql unless cut || worth_reading?(sql, mysql, rules)

      Reader.new(sql, mysql, rules, cut).obfuscated
    end

    # Whether one of the statement's literals could be a secret: by a name
    # in the statement, by its own look, or for want of a column list. Most
    # statements are told apart here, by searches that cost a fraction of
    # reading them.
    def worth_reading?(sql, mysql, rules)
      # Without the comment a statement ends in: query log tags name the
      # controller and the action, and a PasswordsController is no column.
      code = sql
      if sql.end_with?("*/")
        comment = sql.rindex("/*")
        code = sql[0, comment] if comment
      end

      rules.may_name_secret?(code) || may_hold_shaped_secret?(code, mysql) || code.match?(INSERT_WITHOUT_COLUMNS)
    end

    # Whether one of the statement's strings could be what Secrets.shaped?
    # looks for. Each check is a superset of one of its shapes.
    def may_hold_shaped_secret?(code, mysql)
      return false unless code.include?("'") || code.include?(mysql ? '"' : "$")

      code.include?("eyJ") || code.include?("://") || code.include?("-----BEGIN") || code.include?("Bearer") ||
        code.match?(QUOTED_RANDOM_KEY) || long_hex?(code) ||
        (code.include?("$") && code.match?(QUOTED_PASSWORD_HASH)) || Secrets.email?(code)
    end

    # Whether code holds 32 hexadecimal digits in a row. Such a run covers
    # one of every 32nd byte, so only those are looked at, and the digits
    # around the ones that are hexadecimal: a pattern would try at every
    # character.
    def long_hex?(code)
      size = code.bytesize
      at = 31
      while at < size
        unless HEX_BYTE[code.getbyte(at)]
          at += 32
          next
        end

        from = at
        from -= 1 while from > 0 && HEX_BYTE[code.getbyte(from - 1)]
        to = at
        to += 1 while to + 1 < size && HEX_BYTE[code.getbyte(to + 1)]
        return true if to - from >= 31

        # The next run starts after the byte that ended this one.
        at = to + 32
      end
      false
    end

    # What an app's statements are read by: the names its filter_parameters
    # add to DeadBro's own, and what each word of its SQL turned out to be.
    class Rules
      # Table and column names are few; aliases made up per statement are not.
      MAX_WORDS = 10_000
      # A JSON key or path: 'api_key', '$.oauth.token', '{oauth,token}'.
      NAME_LIKE = %r{\A[\w.$\[\]{}",:*/-]+\z}
      # The bytes a name is written in, where it isn't quoted.
      NAME_BYTE = Array.new(256) { |byte| byte.chr.match?(/[A-Za-z0-9_$]/) }.freeze
      PLAIN_NAME = /\A[a-z0-9_$]+\z/
      # What a list of ids is made of besides its ids, as String#delete
      # takes it, and the length from which a statement is searched without.
      LIST_FILLING = "0-9, "
      LONG_STATEMENT = 400

      class << self
        # Built once, and again when the app's list changes: initializers
        # may add to it after the first statement ran.
        def current
          filters = app_filters
          rules = @current
          return rules if rules&.for?(filters)

          @current = new(filters)
        end

        private

        def app_filters
          DeadBro.app_filter_parameters
        rescue *DeadBro::CONTAINED_ERRORS
          nil
        end
      end

      # filters: the app's filter_parameters. As Rails does, a string or a
      # symbol names every column it is part of, in any case, and a pattern
      # the ones it matches. A proc is given a param and its value, which a
      # statement has none of: it isn't used.
      def initialize(filters)
        @filters = filters
        @size = filters ? filters.size : 0

        words = []
        patterns = []
        Array(filters).each do |filter|
          case filter
          when String, Symbol then words << filter.to_s unless filter.to_s.empty?
          when Regexp then patterns << filter
          end
        end
        app = Regexp.new(words.map { |word| Regexp.escape(word) }.join("|"), Regexp::IGNORECASE) unless words.empty?
        @app_names = Regexp.union(*[app, *patterns].compact) if app || !patterns.empty?

        # What may_name_secret? looks for in a statement: the letters of
        # DeadBro's names and the app's words, in lower case. A pattern may
        # be anchored to a whole name (/\Acode\z/), which doesn't match in a
        # statement's text: with one, every statement that holds a literal
        # is read.
        @every_statement = !patterns.empty?
        @needles = Secrets::LETTERS.dup
        # Whether a needle may hold what a name isn't written in ("user.email"):
        # then the name around where it is found doesn't tell.
        @loose = Array.new(@needles.size, false)
        words.each do |word|
          needle = word.downcase(:ascii)
          plain = PLAIN_NAME.match?(needle)
          # Found where the needle it holds is found.
          next if plain && @needles.any? { |known| needle.include?(known) }

          if needle.ascii_only?
            @needles << needle
            @loose << !plain
          else
            # Lower case can't be told byte by byte.
            @every_statement = true
          end
        end
        @searches = @needles.map { |needle| Regexp.new(Regexp.escape(needle)) }
        # Whether a needle is still found once LIST_FILLING is taken out.
        @compact = @needles.map { |needle| needle.count(LIST_FILLING).zero? }

        @words = defined?(::Concurrent::Map) ? ::Concurrent::Map.new : {}
      end

      def for?(filters)
        @filters.equal?(filters) && @size == (filters ? filters.size : 0)
      end

      # Whether the statement could name a secret anywhere: false tells that
      # none of its literals belongs to one.
      #
      # A search for one piece of text costs next to nothing; a pattern that
      # tries twenty words at every character doesn't. So each needle is
      # looked for by itself, and only the names a needle is found in are
      # asked whether they are a secret's, which is remembered per name.
      def may_name_secret?(sql)
        return true if @every_statement

        low = sql.downcase(:ascii)
        # IN (1001, 1002, ...): hundreds of ids make a long text of a short
        # statement. Taking them out may join letters into a needle, which
        # is then not found where the names are looked for.
        short = (low.bytesize > LONG_STATEMENT) ? low.delete(LIST_FILLING) : low
        needles = @needles
        index = 0
        while index < needles.size
          if (@compact[index] ? short : low).include?(needles[index]) &&
              (@loose[index] || names_secret_around?(sql, low, @searches[index]))
            return true
          end
          index += 1
        end
        false
      end

      # What a word or a quoted name is: one of KEYWORDS' kinds, :secret for
      # a name that names a secret, :plain for any other.
      def kind(word)
        @words[word] || classify(word)
      end

      def name?(name)
        Secrets.name?(name) || (!@app_names.nil? && @app_names.match?(name))
      end

      # Whether a string's text is a secret by its look, or holds one under
      # its name.
      def secret?(text)
        Secrets.shaped?(text) || Secrets.holds_named?(text) { |name| kind(name) == :secret }
      end

      # Whether a string is the key a secret is stored under: the 'api_key'
      # of settings->>'api_key', '$.oauth.token', '{oauth,token}'.
      def key_of_secret?(text)
        text.bytesize <= 64 && NAME_LIKE.match?(text) && name?(text)
      end

      private

      # Whether one of the names that search finds its needle in is a
      # secret's. low: sql in lower case, byte for byte.
      def names_secret_around?(sql, low, search)
        scanner = StringScanner.new(low)
        size = sql.bytesize
        while scanner.skip_until(search)
          to = scanner.pos
          from = to - scanner.matched_size
          from -= 1 while from > 0 && NAME_BYTE[sql.getbyte(from - 1)]
          to += 1 while to < size && NAME_BYTE[sql.getbyte(to)]
          return true if kind(sql.byteslice(from, to - from)) == :secret

          scanner.pos = to
        end
        false
      end

      def classify(word)
        kind = KEYWORDS[word.upcase]
        if kind.nil?
          quote = word.getbyte(0)
          name = (quote == 34 || quote == 96) ? word[1...-1] : word
          kind = name?(name) ? :secret : :plain
        end
        # Names found in strings are remembered too: when those have
        # filled it, the names of the statements are learnt again.
        @words.clear if @words.size >= MAX_WORDS
        @words[word] = kind
      end
    end

    # Reads one statement and tells which of its literals to replace.
    #
    # The statement is taken as a row of segments, each one comparison,
    # assignment or list item: a segment ends at AND, OR, a clause keyword
    # (WHERE, SET, FROM, ...) and at a comma between items. When a segment
    # names a secret, its literals are replaced:
    #
    #   "users"."api_key" = '...'        token IN ('...', '...')
    #   "otp_secret" = '...', "id" = 7   crypt('...', salt)
    #
    # Only the last part of a dotted name counts: "api_keys"."id" is an id.
    # Where the parts of an expression can't be told apart, they are taken
    # together: nothing ends a segment inside the parentheses of a function
    # call, nor inside a subquery or a CASE that a secret is compared with or
    # set to.
    #
    # The values of INSERT ... VALUES have no name next to them: each is
    # matched to the statement's column list by its position in the row.
    #
    # A statement the length cap cut may end before the name its last values
    # belong to ('...' = token): those are replaced.
    class Reader
      def initialize(sql, mysql, rules, cut)
        @sql = sql
        @mysql = mysql
        @rules = rules
        @cut = cut

        # Every literal found, in order: where it starts and how long it is
        # (in bytes), whether it is a string, and whether it is replaced.
        @starts = []
        @sizes = []
        @strings = []
        @hide = []
        @lists = nil           # the literals that are a list of numbers

        @named = false         # a secret was named somewhere
        @loose_strings = nil   # the strings of a VALUES list that isn't an INSERT's
        @parens = []           # what each open parenthesis holds
        @cases = nil           # each open CASE
        @pending = []          # the segment's literals
        @tuple_literals = nil  # the literals of the row being read,
        @tuple_columns = nil   # the position of each in it,
        @marked = nil          # and the positions that name a secret themselves
        start_statement
      end

      def obfuscated
        read
        return @sql unless @hide.include?(true)

        sql = @sql
        result = +""
        from = 0
        @hide.each_with_index do |hide, index|
          next unless hide

          start = @starts[index]
          result << sql.byteslice(from, start - from)
          # One "?" for each number of a list.
          result << ((@lists && @lists[index]) ? sql.byteslice(start, @sizes[index]).gsub(/\d+/, "?") : "?")
          from = start + @sizes[index]
        end
        result << sql.byteslice(from, sql.bytesize - from)
      end

      private

      def start_statement
        @parens.clear
        @cases&.clear
        @depth = 0
        @calls = 0               # open function calls: no segment ends in one,
        @sticky = 0              # nor in a subquery or CASE a secret is compared with
        @segment_depth = 0
        @sensitive = false       # the segment names a secret
        @before_name = false     # whether it did before its last name
        @value_first = nil       # whether the segment began with a literal, not a name
        @between = false         # the next AND is BETWEEN's
        @previous = :start       # the piece read last
        @insert = false          # in an INSERT, up to the end of its VALUES
        @insert_pending = false  # the word INSERT or REPLACE was the last one read
        @capturing = false       # in the INSERT's column list
        @columns = nil           # for each of its columns, whether it names a secret
        @values = false          # in the INSERT's VALUES
        @tuple = false           # in one of their rows
        @all = false             # every literal from here on is replaced
        @loose = nil             # the depth of a VALUES list that isn't an INSERT's
      end

      # Positions are bytes throughout: finding the character a match starts
      # at costs a walk through the text before it.
      def read
        sql = @sql
        rules = @rules
        scanner = StringScanner.new(sql)
        token = @mysql ? MYSQL_TOKEN : TOKEN

        while scanner.skip_until(token)
          size = scanner.matched_size
          start = scanner.pos - size
          case sql.getbyte(start)
          when 40 then open_paren
          when 91 then open_paren(true) # ARRAY[...] is read as a call is
          when 41, 93 then close_paren
          when 44 then comma
          when 59 then finish_statement
          when 46 # "." between names, or .5
            (size == 1) ? dot : literal(start, size, false, @all)
          when 39 then string(start, size, 1, 1, scanner.eos?)
          when 34 # "..."
            if @mysql
              string(start, size, 1, 1, scanner.eos?, true)
            else
              word(rules.kind(sql.byteslice(start, size)))
            end
          when 36 # $1, or $tag$...$tag$
            next if digit?(sql.getbyte(start + 1))

            quote = 1
            quote += 1 until sql.getbyte(start + quote) == 36
            string(start, size, quote + 1, quote + 1, scanner.eos?)
          when 45, 47, 35 then next # A comment.
          when 48..57
            if scanner[:list]
              number_list(start, size)
            elsif scanner[:number]
              literal(start, size, false, @all)
            else
              word(rules.kind(sql.byteslice(start, size)))
            end
          when 69, 101 # E'...', or a word
            if !@mysql && sql.getbyte(start + 1) == 39
              string(start, size, 2, 1, scanner.eos?)
            else
              word(rules.kind(sql.byteslice(start, size)))
            end
          else
            word(rules.kind(sql.byteslice(start, size)))
          end
        end

        # Values that came before their name, in a statement cut before the
        # name's end: what they belong to isn't known.
        @sensitive = true if @cut && (@value_first || @previous == :name)
        finish_statement
        # UPDATE ... FROM (VALUES (1, '...')) AS v (id, api_key): the rows
        # come before the names of their columns.
        @loose_strings.each { |index| @hide[index] = true } if @named && @loose_strings
      end

      def digit?(byte)
        !byte.nil? && byte >= 48 && byte <= 57
      end

      def word(kind)
        start_insert if @insert_pending
        named = kind == :plain || kind == :secret

        if @capturing
          if named
            @columns << (kind == :secret)
            @named = true if kind == :secret
            @previous = :name
            return
          end
          # Not a column list after all: INSERT INTO accounts (SELECT ...).
          @capturing = false
          @columns = nil
          @parens[-1] = :group
        end

        if @values
          if @tuple
            # crypt('...') as the value of a column that isn't named like a secret.
            (@marked ||= []) << @column if kind == :secret
            @previous = named ? :name : :other
            return
          end
          return if kind == :row

          @values = false
          @insert = false
        end
        @loose = nil if @loose && @depth <= @loose

        previous = @previous
        @previous = :other
        case kind
        when :plain
          @before_name = @sensitive
          @value_first = false if @value_first.nil?
          @previous = :name
        when :secret
          @before_name = @sensitive
          @sensitive = true
          @named = true
          @value_first = false if @value_first.nil?
          @previous = :name
        when :and
          # x BETWEEN 1 AND 5 is one comparison.
          @between ? @between = false : boundary
        when :clause then boundary
        when :set
          # INSERT INTO accounts SET token = '...': read as assignments.
          @insert = false
          boundary
        when :from
          # x IS DISTINCT FROM y is one comparison.
          boundary unless previous == :distinct
        when :select then query(previous)
        when :with
          if previous == :start || previous == :open
            query(previous)
          else
            # TIMESTAMP WITH TIME ZONE '...'
            @before_name = @sensitive
            @previous = :name
          end
        when :insert
          @insert_pending = true
          @previous = :function
        when :values
          if @insert && @calls == 0 && @sticky == 0
            flush
            @values = true
            @values_depth = @depth
          else
            boundary
            @loose = @depth
          end
          @previous = :function
        when :row then @previous = :function
        when :case
          # api_key = CASE WHEN ... THEN '...' END: up to its END, the CASE
          # is part of the segment that names the secret.
          if @sensitive
            (@cases ||= []) << :sticky
            @sticky += 1
          else
            (@cases ||= []) << :subject
          end
        when :when
          case @cases&.last
          when :subject
            # CASE api_key WHEN '...' THEN ...: the same, from its subject on.
            if @sensitive
              @cases[-1] = :sticky
              @sticky += 1
            else
              @cases[-1] = :open
              boundary
            end
          when :sticky then nil
          else boundary
          end
        when :end
          opened = @cases&.pop
          if opened == :sticky
            @sticky -= 1
          elsif opened
            boundary
          end
        when :between then @between = true
        when :distinct then @previous = :distinct
        end
      end

      # SELECT, or WITH where a statement starts.
      def query(previous)
        if @insert
          # INSERT ... SELECT: the values aren't in rows to match to the
          # columns. With a secret among those, or no column list, none is kept.
          @all = true if @columns.nil? || @columns.include?(true)
          @insert = false
        end

        unless previous == :open
          boundary
          return
        end

        # The parenthesis just opened holds a subquery.
        if @parens.last == :call
          @parens[-1] = :group
          @calls -= 1
        end
        return unless @calls == 0 && @sticky == 0

        if @sensitive
          # api_key = (SELECT ...): part of the segment that names the secret.
          @parens[-1] = :sticky
          @sticky += 1
        else
          @parens[-1] = :query
          flush
        end
      end

      # INSERT INTO ..., as opposed to the functions INSERT(...) and REPLACE(...).
      def start_insert
        @insert_pending = false
        return unless @calls == 0 && @sticky == 0

        flush
        @insert = true
        @insert_depth = @depth
        @columns = nil
        @values = false
      end

      # bracket: "[" rather than "(".
      def open_paren(bracket = false)
        @insert_pending = false
        @depth += 1
        @parens <<
          if @values
            if !@tuple && @depth == @values_depth + 1
              @tuple = true
              @column = 0
              @tuple_literals ||= []
              @tuple_columns ||= []
              :tuple
            else
              :group
            end
          elsif @insert && !@capturing && @depth == @insert_depth + 1
            @capturing = true
            @columns = []
            :columns
          elsif @previous == :name || @previous == :function || bracket
            @calls += 1
            :call
          else
            :group
          end
        @previous = :open
      end

      def close_paren
        @insert_pending = false
        @depth -= 1 if @depth > 0
        case @parens.pop
        when :call then @calls -= 1
        when :sticky then @sticky -= 1
        when :query then flush
        when :columns then @capturing = false
        when :tuple then close_tuple(true)
        end
        @previous = :other

        if @values
          return if @tuple || @depth >= @values_depth

          # The parenthesis the INSERT itself stands in: WITH added AS (INSERT ...).
          @values = false
          @insert = false
        end
        @loose = nil if @loose && @depth < @loose
        flush if @calls == 0 && @sticky == 0 && @depth < @segment_depth
      end

      def comma
        @insert_pending = false
        @previous = :other
        if @tuple
          @column += 1 if @depth == @values_depth + 1
        elsif !@values && !@capturing && @calls == 0 && @sticky == 0 && @depth <= @segment_depth
          flush
        end
      end

      # schema.table.column: the name before a dot isn't the column's.
      def dot
        @sensitive = @before_name if @previous == :name && !@values && !@capturing
        @previous = :other
      end

      # open, close: the length of the quotes around the string's text.
      # double_quoted: in MySQL's double quotes, which hold a name instead
      # when the server runs with ANSI_QUOTES.
      def string(start, size, open, close, last, double_quoted = false)
        hide = @all
        unless hide
          if last && !(@mysql ? MYSQL_CLOSED_STRING : CLOSED_STRING).match?(@sql.byteslice(start, size))
            # Cut short, or not read the way the database reads it.
            hide = true
          else
            text = @sql.byteslice(start + open, size - open - close)
            if @rules.secret?(text)
              hide = true
            elsif !@tuple && (double_quoted ? @rules.kind(text) == :secret : key?(start, text) && @rules.key_of_secret?(text))
              # settings->>'api_key' = '...': what it is compared with is one.
              @sensitive = true
              @named = true
            end
          end
        end
        literal(start, size, true, hide)
      end

      # Whether a string stands where a JSON key or path does: after an
      # arrow (settings->>'api_key', settings #>> '{oauth,token}') or as a
      # path (JSON_EXTRACT(settings, '$.api_key')).
      def key?(start, text)
        return true if text.getbyte(0) == 36

        before = start - 1
        before -= 1 while before >= 0 && @sql.getbyte(before) == 32
        before >= 0 && @sql.getbyte(before) == 62
      end

      # 1001, 1002, 1003: one literal where its commas end nothing, as in an
      # IN list. Where they do (the values of a row, the items of a SELECT),
      # each number is a literal of its own.
      def number_list(start, size)
        if !@tuple && !@capturing && (@calls > 0 || @sticky > 0 || @depth > @segment_depth)
          (@lists ||= {})[@starts.size] = true
          literal(start, size, false, @all)
          return
        end

        sql = @sql
        at = start
        stop = start + size
        while at < stop
          byte = sql.getbyte(at)
          if byte == 44
            comma
            at += 1
          elsif digit?(byte)
            from = at
            at += 1 while at < stop && digit?(sql.getbyte(at))
            literal(from, at - from, false, @all)
          else
            at += 1
          end
        end
      end

      def literal(start, size, string, hide)
        @insert_pending = false
        @previous = :other
        index = @starts.size
        @starts << start
        @sizes << size
        @strings << string
        @hide << hide
        return if hide

        if @tuple
          @tuple_literals << index
          @tuple_columns << @column
        else
          @value_first = true if @value_first.nil?
          @pending << index
          (@loose_strings ||= []) << index if string && @loose && @depth > @loose
        end
      end

      # Ends the segment, where one can end.
      def boundary
        flush if @calls == 0 && @sticky == 0
      end

      def flush
        if @sensitive
          @pending.each { |index| @hide[index] = true }
          @sensitive = false
        end
        @pending.clear
        @segment_depth = @depth
        @between = false
        @value_first = nil
      end

      # complete: the row was read up to its closing parenthesis.
      def close_tuple(complete)
        @tuple = false
        columns = @columns
        matched = columns && (!complete || columns.size == @column + 1)

        @tuple_literals.each_with_index do |index, n|
          column = @tuple_columns[n]
          hide =
            if matched
              columns[column]
            elsif columns
              # More or fewer values than columns: misread, so none is kept
              # where one of the columns is a secret's.
              columns.include?(true)
            else
              # No column list: the strings can't be told from secrets.
              @strings[index]
            end
          @hide[index] = true if hide || @marked&.include?(column)
        end
        @tuple_literals.clear
        @tuple_columns.clear
        @marked&.clear
      end

      def finish_statement
        close_tuple(false) if @tuple
        flush
        start_statement
      end
    end
  end
end
