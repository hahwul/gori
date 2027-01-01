require "json"
require "log"
require "../paths"
require "../ascii_bytes"

module Gori
  module MCP
    # What `gori mcp` records about its OWN use, when the operator has switched it on
    # (`Settings.mcp_usage_log?`, off by default): one JSON line per tool call, appended to a
    # single file under `$GORI_HOME`, and read back by `gori mcp --usage`.
    #
    # It exists because nothing else answers "which tools does an agent actually call, where
    # does it go wrong, and how big are the answers". The project's `events` feed logs only
    # the calls that send or write (`Tools#log_agent_action`), cannot be written by a
    # `--read-only` server and is pruned; the presence marker is gone when the process is;
    # the eval harness measures tasks somebody made up.
    #
    # WHAT A LINE MAY HOLD is the whole design. A summary of this file has to be safe to paste
    # into a public issue, so a line carries only text gori itself wrote, plus three strings a
    # peer chose that are cleaned and capped before they land (`client`, `token`):
    #
    #   * a tool's name, and the NAMES of the declared arguments that were passed
    #   * the outcome code gori answered with, and the declared argument it blamed
    #   * the reply's size in bytes and the call's duration
    #
    # Never an argument's VALUE, a reply, a host, a URL, a header or a project's name — and an
    # argument name the tool does not declare is counted, not written, because that slot is
    # the model's free text. Nothing here is ever sent anywhere.
    #
    # Best effort throughout, the presence marker's stance: a line that cannot be written
    # costs one warning and switches the log off for the session. It never fails a tool call.
    class UsageLog
      Log = ::Log.for("mcp")

      # The file is renamed to `<path>.1` (replacing the previous one) once it passes this, so
      # the two together are the bound. At ~150 bytes a line that is some 50,000 calls.
      MAX_BYTES = 4_i64 * 1024 * 1024

      NAME_MAX   =   64 # a tool name nobody declared (`token`)
      CLIENT_MAX =   48 # the handshake's `clientInfo.name` / `.version`
      SPEC_MAX   = 2048 # the operator's own `--tools` spec

      # Written in place of a `--tools` spec longer than `SPEC_MAX`. A spec cut short can
      # still parse, as a SMALLER catalogue than the one that was served, and the report
      # would then count tools as never offered; this parses as nothing, and says why.
      SPEC_TOO_LONG = "(too long)"

      # The `result` written for a call gori refused because the tool is real but this server
      # was started without it (`--tools`). On the wire that is the same -32602 a made-up name
      # gets; here the two are told apart, because "the profile hid a tool the agent wanted"
      # and "the agent invented a tool" are different findings.
      NOT_SERVED   = "NOT_SERVED"
      UNKNOWN_TOOL = "UNKNOWN_TOOL"

      # What the session line says. Built by the server at the first recorded event, by which
      # time a handshake (or the modern revision's per-request `_meta`) has named the client.
      #
      # `denied` is the Preferences permission groups switched off on this server
      # (`Settings::MCP_PERMISSIONS` keys, gori's own words): with `tools` and `read_only` it
      # is everything that decides which tools were in `tools/list`, which is what the report
      # needs to say which of them were never called.
      record Session, client : String?, client_version : String?, tools : String?,
        advertised : Int32, read_only : Bool, denied : Array(String) = [] of String,
        disabled_features : Array(String) = [] of String

      getter path : String

      def initialize(@path : String = Paths.mcp_usage_log, @sid : String = Random::Secure.hex(4),
                     @clock : Proc(Time) = -> { Time.utc })
        @started = false
        @dead = false
        @session = nil.as(Session?)
        @rotation_warned = false
        @written = nil.as(File::Info?)
        @written_end = 0_i64
      end

      # Whether the session line is out. The server asks before each event so the line is
      # written once, lazily: a server that is spawned and never spoken to leaves nothing.
      getter? started : Bool

      def session(s : Session) : Nil
        return if @started
        @started = true
        @session = s
        session_line(s)
      end

      private def session_line(s : Session) : Nil
        write("s") { |j| session_fields(j, s) }
      end

      private def session_fields(j : JSON::Builder, s : Session) : Nil
        j.field "gori", Gori::VERSION
        if client = UsageLog.clean(s.client, CLIENT_MAX)
          j.field "client", client
        end
        if version = UsageLog.clean(s.client_version, CLIENT_MAX)
          j.field "client_version", version
        end
        if tools = UsageLog.clean(s.tools, SPEC_MAX + 1)
          j.field "tools", tools.size > SPEC_MAX ? SPEC_TOO_LONG : tools
        end
        j.field "advertised", s.advertised
        j.field "read_only", s.read_only
        j.field "denied", s.denied unless s.denied.empty?
        j.field "disabled_features", s.disabled_features unless s.disabled_features.empty?
      end

      private LIST_PREFIX = %({"t":"l","at":)
      @encoded_sid : String?

      private def encoded_sid : String
        @encoded_sid ||= @sid.to_json
      end

      # The only variable text here is the session id. Encode it once,
      # then append the three decimal counters directly into the line.
      def list(bytes : Int32, tools : Int32) : Nil
        append(session_line: false) do
          String.build(96) do |io|
            io << LIST_PREFIX << @clock.call.to_unix << %(,"sid":) << encoded_sid
            io << %(,"bytes":) << bytes << %(,"tools":) << tools << "}\n"
          end
        end
      end

      # A call that reached a tool. `args` are declared names only and `extra` the number of
      # undeclared ones (see `Tools#usage_args`); `field` is nil unless it is a declared name.
      def call(tool : String, args : Array(String), extra : Int32, result : String,
               field : String?, bytes : Int32, ms : Int64, delivered : Bool) : Nil
        write("c") do |j|
          j.field "tool", tool
          j.field "args", args
          j.field "extra", extra if extra > 0
          j.field "result", result
          j.field "field", field if field
          j.field "bytes", bytes
          j.field "ms", ms
          j.field "undelivered", true unless delivered
        end
      end

      # A call gori refused before any tool ran, because the name is not one this server
      # serves. `known` is whether it is a real tool the `--tools` filter left out: that name
      # is gori's own and is written as it is, while a name nobody declared is the model's
      # text and is reduced to a `token` first.
      def refused(name : String, known : Bool) : Nil
        write("c") do |j|
          if known
            j.field "tool", name
            j.field "result", NOT_SERVED
          else
            j.field "unknown", UsageLog.token(name)
            j.field "result", UNKNOWN_TOOL
          end
        end
      end

      # The shape of every code gori answers with. Checked, not assumed, for the one code
      # that is read back out of a reply (`outcome`).
      CODE = /\A[A-Z][A-Z0-9_]{0,47}\z/

      # What a call's line says happened: "ok", or the code it was refused with. The send
      # tools answer a failed send with their own JSON envelope and no `Result#error_code`
      # (`Tools#classify` leaves it be), so for those the code is the envelope's top-level
      # `error_code` — a field gori writes from `Repeater::SendError.code`, and one that is
      # kept only when it has a code's shape. Anything else is the bare "error".
      def self.outcome(is_error : Bool, code : String?, text : String) : String
        return "ok" unless is_error
        code || envelope_code(text) || "error"
      end

      private def self.envelope_code(text : String) : String?
        return nil unless text.starts_with?('{')
        # A literal key or an escaped spelling is required. For any
        # candidate, keep JSON.parse's full-document validation, number
        # limits and last-key-wins semantics.
        # Without an escape or an underscore the key is impossible.
        # Both byte checks are linear scans in libc.
        unless text.byte_index(0x5c_u8)
          return nil unless text.byte_index('_'.ord.to_u8) && AsciiBytes.index(text.to_slice, %("error_code").to_slice)
        end
        code = JSON.parse(text).as_h?.try(&.["error_code"]?).try(&.as_s?)
        code if code && CODE.matches?(code)
      rescue
        nil
      end

      # A name the model made up, reduced to the alphabet a tool name is spelled in. Whatever
      # else was in it — a path, a sentence, a control character — does not reach the file.
      def self.token(name : String) : String
        # Unicode case folding can produce ASCII (e.g. Kelvin sign).
        source = name.ascii_only? ? name : name.scrub.downcase
        kept = String.build(NAME_MAX) do |io|
          source.each_byte do |byte|
            b = AsciiBytes.downcase(byte)
            next unless 97 <= b <= 122 || 48 <= b <= 57 || b == 95
            io.write_byte(b)
            break if io.bytesize == NAME_MAX
          end
        end
        kept.empty? ? "?" : kept
      end

      # A string a peer or the operator chose, for a line a human may paste elsewhere: no
      # control characters, single spaces, capped. nil when nothing printable is left.
      def self.clean(text : String?, max : Int32) : String?
        return nil unless text
        # Tool and argument names dominate the summary. They are already
        # clean when every byte is printable and spaces need no folding.
        if AsciiBytes.printable?(text.to_slice)
          return nil if text.empty?
          return text if text.bytesize <= max && !text.byte_index(0x20_u8)
          unless text.includes?("  ")
            value = text.strip
            return value.empty? ? nil : value[0, max]
          end
        end
        kept = text.scrub.gsub(/\p{C}/, "").gsub(/\s+/, " ").strip
        kept.empty? ? nil : kept[0, max]
      end

      private def write(kind : String, & : JSON::Builder ->) : Nil
        append(session_line: kind == "s") { entry(kind) { |j| yield j } }
      end

      # Opened, appended to and closed per line: no descriptor outlives the write, so another
      # server's rotation never leaves this one appending to a file that has been renamed
      # away, and a line is on disk before the next call starts. One `write(2)` under
      # `O_APPEND` per line, which is what keeps several servers' lines whole in one file.
      #
      # The session line goes again in front of this session's first line in a file it has
      # not written to before: one rotated by this server or by ANY other sharing the path,
      # or removed by hand. Only one server wins a rotation, so a session that left it to the
      # rotator would keep appending lines that name no client, and lose its client and
      # profile once the NEXT rotation replaced the only file that named it. The check is on
      # the descriptor being written, so a rename between a `stat` and this `open` cannot
      # slip past it.
      private def append(*, session_line : Bool, & : -> String) : Nil
        return if @dead
        line = yield
        with_log do |file, now|
          session = @session
          if !session_line && session && moved?(now)
            line = entry("s") { |j| session_fields(j, session) } + line
          end
          # One complete line per open. Bypass IO::Buffered's 32 KiB
          # buffer, which would be flushed and discarded immediately.
          file.sync = true
          file.print(line)
          @written = now
          @written_end = now.size + line.bytesize
        end
      rescue ex
        # Everything, not `IO::Error` alone: this runs inside a tool call's handler, and an
        # exception that escaped it would cost the client the answer to a call that succeeded.
        @dead = true
        Log.warn { "usage log switched off for this session: cannot write #{@path} (#{ex.message})" }
      end

      # Avoid walking the parent directories on every append. Only
      # retry the open, never an event that may already be on disk.
      private def open_log : File
        File.new(@path, "a", perm: 0o600)
      rescue File::NotFoundError
        Dir.mkdir_p(File.dirname(@path))
        File.new(@path, "a", perm: 0o600)
      end

      # The descriptor identity check already needs the size. Only an
      # oversized file needs another lookup, under the rotation lock.
      private def with_log(& : File, File::Info ->) : Nil
        file = open_log
        now = file.info
        if now.size > MAX_BYTES
          file.close
          rotate
          file = open_log
          now = file.info
        end
        yield file, now
      ensure
        file.try(&.close)
      end

      private def entry(kind : String, & : JSON::Builder ->) : String
        # Include the terminator in the same buffer as the JSON so a
        # write (even one with a repeated session) stays a single append.
        String.build(192) do |io|
          JSON.build(io) do |j|
            j.object do
              j.field "t", kind
              j.field "at", @clock.call.to_unix
              j.field("sid") { j.raw(encoded_sid) }
              yield j
            end
          end
          io << '\n'
        end
      end

      # Whether `now`, the file about to be appended to, is not the one this session last
      # wrote: a different file, or the same identity SMALLER than this session left it (a
      # fresh file that reused a freed inode two rotations on, or one truncated in place).
      # Not caught: a reused inode other servers already grew past this session's offset. That
      # takes two rotations with no line from this session between them, and costs only that
      # file's lines their client name.
      private def moved?(now : File::Info) : Bool
        return false unless last = @written
        !now.same_file?(last) || now.size < @written_end
      end

      # The size is read again UNDER the lock: a second
      # server that got here late finds the file already rotated and leaves the fresh one
      # alone, where a check-then-rename would have moved it over the history just saved.
      # The lock is a sidecar, not the log itself, so the file being renamed is one this
      # process does not hold open — and it is never WAITED for: this runs inside a request,
      # and a lock another server holds means that server is doing the rotation.
      private def rotate : Nil
        File.open("#{@path}.lock", "w", perm: 0o600) do |lock|
          begin
            lock.flock_exclusive(blocking: false)
          rescue IO::Error
            return
          end
          File.rename(@path, "#{@path}.1") if (File.info?(@path).try(&.size) || 0_i64) > MAX_BYTES
        end
      rescue ex
        # Once: the size is asked again before every line, and a rename that cannot happen
        # (a read-only directory) would otherwise say so on every tool call.
        Log.warn { "usage log not rotated: #{ex.message}" } unless @rotation_warned
        @rotation_warned = true
      end

      # The file read back and added up — what `gori mcp --usage` prints. Pure: it takes
      # paths and a cutoff and opens nothing else.
      class Summary
        # One tool's calls inside the window.
        class ToolStat
          property calls = 0
          property errors = 0
          property undelivered = 0
          property extra_args = 0_i64
          # "CODE" or "CODE:argument" => how often.
          getter error_codes = Hash(String, Int32).new(0)
          # A declared argument's name => the calls that passed it.
          getter args = Hash(String, Int32).new(0)
          getter bytes = [] of Int64
          getter ms = [] of Int64

          def record(result : String, field : String?, size : Int64?, elapsed : Int64?) : Nil
            @calls += 1
            @bytes << size if size && size <= Int32::MAX
            @ms << elapsed if elapsed && elapsed <= Int32::MAX
            return if result == "ok"
            @errors += 1
            @error_codes[field ? "#{result}:#{field}" : result] += 1
          end
        end

        # A served catalogue as a session described it: the `--tools` spec (nil for the whole
        # catalogue), whether the server was `--read-only`, the permission groups switched off
        # (sorted), and the tab features turned off (sorted).
        alias Profile = {String?, Bool, Array(String), Array(String)}

        getter sessions = 0
        # Sessions in the window that never called a tool.
        getter idle_sessions = 0
        getter clients = Hash(String, Int32).new(0)
        getter profiles = Hash(Profile, Int32).new(0)
        # One `tools/list` answer's size per listing.
        getter catalogue_bytes = [] of Int64
        getter tools = Hash(String, ToolStat).new { |h, k| h[k] = ToolStat.new }
        # A made-up tool name's `token` => how often it was called.
        getter unknown = Hash(String, Int32).new(0)
        # Real tools a server was started without, and how often they were asked for anyway.
        getter not_served = Hash(String, Int32).new(0)

        def empty? : Bool
          sessions == 0
        end

        def calls : Int32
          tools.each_value.sum(&.calls)
        end

        # `<path>.1` first, so the lines stay in the order they were written. A line that will
        # not parse — the tail of a write a kill cut short, a file somebody edited — is
        # skipped, never fatal: this is a report, and the rest of the file is still true.
        def self.read(path : String, since : Time? = nil) : Summary
          summary = new
          cutoff = since.try(&.to_unix)
          {"#{path}.1", path}.each do |file|
            next unless File.file?(file)
            File.open(file) { |io| summary.read_events(io, cutoff) }
          end
          summary.finish
          summary
        rescue ex : IO::Error
          raise Gori::Error.new("cannot read #{path}: #{ex.message}")
        end

        @meta = {} of String => Hash(String, JSON::Any)
        # A call always belongs to an active session. Remember whether
        # each session called anything, including unknown and refused tools.
        @active = {} of String => Bool

        # Sessions usually outlast a single tool. Keep these lookups
        # independent so switching tools doesn't recopy the session id.
        @last_sid = ""
        @last_called = false
        @last_tool : Tuple(String, ToolStat)?

        # Most rows fit in the file's current read buffer. Consume them
        # before the next read. Let gets assemble a row across buffers,
        # including the final line when it has no newline.
        protected def read_events(io : File, cutoff : Int64?) : Nil
          loop do
            bytes = io.peek
            break if bytes.empty?
            start = 0
            while stop = bytes.index(10_u8, start)
              size = stop - start
              size -= 1 if size > 0 && bytes[stop - 1] == 13
              add(bytes[start, size], cutoff)
              start = stop + 1
            end
            if start > 0
              io.skip(start)
            else
              break unless line = io.gets
              add(line.to_slice, cutoff, line)
            end
          end
        end

        # A cursor for the writer's exact field order. No slice may
        # outlive add. Edited, escaped or unfamiliar rows go through
        # JSON.parse and the regular cleaning and range checks.
        private struct EventReader
          getter rest : Bytes

          def initialize(@rest : Bytes)
          end

          def take?(text : String) : Bool
            n = text.bytesize
            return false if @rest.size < n || @rest[0, n] != text.to_slice
            @rest += n
            true
          end

          # Up to ten decimal digits fit in Int64. A leading zero
          # terminates the number, so 01 fails the next delimiter.
          def count : Int64?
            n = 0_i64
            i = 0
            while i < @rest.size && i < 10
              digit = @rest[i]
              break unless '0'.ord <= digit <= '9'.ord
              n = n * 10 + (digit - '0'.ord)
              i += 1
              break if n == 0
            end
            return nil if i == 0
            @rest += i
            n
          end

          def session_id : Bytes?
            return unless @rest.size >= 10 && @rest[0] == 34 && @rest[9] == 34
            value = @rest[1, 8]
            return unless value.all? { |c| '0'.ord <= c <= '9'.ord || 'a'.ord <= c <= 'f'.ord }
            @rest += 10
            value
          end

          # Only short literal identifiers, unchanged by UsageLog.clean.
          def name : Bytes?
            return unless @rest[0]? == '"'.ord
            stop = @rest.index(34_u8, 1) || return
            return unless 2 <= stop <= NAME_MAX + 1
            value = @rest[1, stop - 1]
            return unless value.all? { |c| c.chr.ascii_alphanumeric? || c == '_'.ord }
            @rest += stop + 1
            value
          end

          def args : Bytes?
            start = @rest
            return Bytes.empty if take?("]")
            loop do
              return unless name
              break unless take?(",")
            end
            names = start[0, start.size - @rest.size]
            names if take?("]")
          end

          def outcome : Tuple(Bytes?, Bytes?)?
            return unless take?(%(,"result":))
            unless take?(%("ok"))
              result = name || return
              return if result == NOT_SERVED.to_slice
            end
            if take?(%(,"field":))
              field = name || return
            end
            {result, field}
          end

          def counters : Tuple(Int64, Int64, Bool)?
            return unless take?(%(,"bytes":))
            size = count || return
            return unless take?(%(,"ms":))
            elapsed = count || return
            failed = take?(%(,"undelivered":true))
            {size, elapsed, failed} if rest == "}".to_slice
          end
        end

        private def note_session(bytes : Bytes, *, called : Bool) : Nil
          if bytes == @last_sid.to_slice
            return if @last_called || !called
          else
            @last_sid = String.new(bytes)
          end
          @last_called = @active[@last_sid] ||= called
        end

        private def call_stat(name : Bytes) : ToolStat
          if last = @last_tool
            return last[1] if name == last[0].to_slice
          end
          key = String.new(name)
          stat = @tools[key]
          @last_tool = {key, stat}
          stat
        end

        private CALL_PREFIX = %({"t":"c","at":)

        # Validate the entire row before changing any counter or
        # applying the cutoff. Later keys can override the kind or time.
        private def record_line?(bytes : Bytes, cutoff : Int64?) : Bool
          return false if bytes.size > 2048
          reader = EventReader.new(bytes)
          listing = reader.take?(LIST_PREFIX)
          return false unless listing || reader.take?(CALL_PREFIX)
          at = reader.count || return false
          return false unless reader.take?(%(,"sid":))
          sid = reader.session_id || return false
          expired = !cutoff.nil? && at < cutoff
          return record_list?(reader, sid, expired) if listing
          return record_unknown?(reader, sid, expired) if reader.take?(%(,"unknown":))
          record_tool?(reader, sid, expired)
        end

        private def record_tool?(reader : EventReader, sid : Bytes, expired : Bool) : Bool
          return false unless reader.take?(%(,"tool":))
          tool = reader.name || return false
          if reader.rest == %(,"result":"NOT_SERVED"}).to_slice
            unless expired
              note_session(sid, called: true)
              @not_served[String.new(tool)] += 1
            end
            return true
          end
          record_call?(reader, sid, tool, expired)
        end

        private def record_list?(reader : EventReader, sid : Bytes, expired : Bool) : Bool
          return false unless reader.take?(%(,"bytes":))
          size = reader.count || return false
          return false unless reader.take?(%(,"tools":)) && reader.count && reader.rest == "}".to_slice
          unless expired
            note_session(sid, called: false)
            @catalogue_bytes << size if size <= Int32::MAX
          end
          true
        end

        private def record_unknown?(reader : EventReader, sid : Bytes, expired : Bool) : Bool
          token = reader.take?(%("?")) ? "?".to_slice : reader.name
          return false unless token && reader.rest == %(,"result":"UNKNOWN_TOOL"}).to_slice
          unless expired
            note_session(sid, called: true)
            # name has already restricted this to the token alphabet except for case.
            @unknown[String.new(token).downcase] += 1
          end
          true
        end

        private def record_call?(reader : EventReader, sid : Bytes, tool : Bytes, expired : Bool) : Bool
          return false unless reader.take?(%(,"args":[))
          args = reader.args || return false
          extra = 0_i64
          if reader.take?(%(,"extra":))
            extra = reader.count || return false
          end
          outcome = reader.outcome || return false
          counters = reader.counters || return false
          return true if expired

          result, field = outcome
          size, elapsed, failed = counters
          note_session(sid, called: true)
          stat = call_stat(tool)
          record_args(args, stat)
          stat.extra_args += extra if extra <= Int32::MAX
          stat.undelivered += 1 if failed
          stat.record(result ? error_label(result, field) : "ok", nil, size, elapsed)
          true
        end

        # A run of the same failure needs only the final key stored in
        # error_codes. Never retain a slice into the file buffer.
        @last_error = ""

        private def error_label(result : Bytes, field : Bytes?) : String
          bytes = @last_error.to_slice
          unless field
            return @last_error = String.new(result) unless bytes == result
            return @last_error
          end
          n = result.size
          if bytes.size == n + 1 + field.size && bytes[n] == ':'.ord && bytes[0, n] == result && bytes + (n + 1) == field
            return @last_error
          end
          @last_error = String.build(n + 1 + field.size) do |io|
            io.write(result)
            io << ':'
            io.write(field)
          end
        end

        # Reuse argument labels by position within the 2 KiB line limit.
        @arg_labels = [] of String

        private def record_args(args : Bytes, stat : ToolStat) : Nil
          # args has already been validated as comma-separated names.
          pos = 0
          index = 0
          while pos < args.size
            from = pos + 1
            last = args.index(34_u8, from) || break
            bytes = args[from, last - from]
            @arg_labels << "" if index == @arg_labels.size
            if @arg_labels[index].to_slice != bytes
              @arg_labels[index] = String.new(bytes)
            end
            stat.args[@arg_labels[index]] += 1
            index += 1
            pos = last + 2
          end
        end

        private def add(line : Bytes, cutoff : Int64?, original : String? = nil) : Nil
          return if record_line?(line, cutoff)
          row = (JSON.parse(original || String.new(line)) rescue nil).try(&.as_h?)
          record_event(row, cutoff) if row
        end

        private def record_event(row : Hash(String, JSON::Any), cutoff : Int64?) : Nil
          kind = row["t"]?.try(&.as_s?)
          sid = row["sid"]?.try(&.as_s?)
          return unless kind && sid
          # A session's own line names it for every later line, so it is kept even when it
          # falls before the cutoff: a long session is still that client's session.
          @meta[sid] = row if kind == "s"
          at = row["at"]?.try(&.raw.as?(Int64))
          return if cutoff && (at.nil? || at < cutoff)
          @active[sid] ||= kind == "c"
          case kind
          when "l" then int(row, "bytes").try { |b| @catalogue_bytes << b }
          when "c" then add_call(row)
          end
        end

        private def add_call(row : Hash(String, JSON::Any)) : Nil
          result = text(row, "result") || "ok"
          if name = row["unknown"]?.try(&.as_s?)
            @unknown[UsageLog.token(name)] += 1
            return
          end
          return unless tool = text(row, "tool")
          if result == NOT_SERVED
            @not_served[tool] += 1
            return
          end
          stat = @tools[tool]
          stat.undelivered += 1 if row["undelivered"]?.try(&.as_bool?)
          stat.extra_args += int(row, "extra") || 0_i64
          row["args"]?.try(&.as_a?).try &.each do |value|
            if arg = UsageLog.clean(value.as_s?, NAME_MAX)
              stat.args[arg] += 1
            end
          end
          field = text(row, "field") unless result == "ok"
          stat.record(result, field, int(row, "bytes"), int(row, "ms"))
        end

        protected def finish : Nil
          @sessions = @active.size
          @active.each do |sid, called|
            @idle_sessions += 1 unless called
            meta = @meta[sid]?
            @clients[meta.try { |m| text(m, "client", CLIENT_MAX) } || "(unnamed)"] += 1
            next unless meta
            profile = {spec(meta), meta["read_only"]?.try(&.as_bool?) || false,
                       names(meta, "denied").sort!.uniq!, names(meta, "disabled_features").sort!.uniq!}
            @profiles[profile] += 1
          end
          # The report only exposes aggregates. Drop the parse tables,
          # including retained JSON rows and their backing hash buffers.
          @meta = {} of String => Hash(String, JSON::Any)
          @active = {} of String => Bool
          @last_sid = ""
          @last_called = false
          @last_tool = nil
          @last_error = ""
          @arg_labels = [] of String
        end

        # A string as gori would have written it, which is all the report prints: cleaned and
        # capped the way the writer cleans what a peer chose (`UsageLog.clean`), so a line
        # nobody here wrote cannot put a control character on the operator's terminal or a
        # byte that is not UTF-8 into `--json`. Idempotent on what gori did write.
        private def text(row : Hash(String, JSON::Any), key : String, max : Int32 = NAME_MAX) : String?
          UsageLog.clean(row[key]?.try(&.as_s?), max)
        end

        private def names(row : Hash(String, JSON::Any), key : String) : Array(String)
          row[key]?.try(&.as_a?).try(&.compact_map { |v| UsageLog.clean(v.as_s?, NAME_MAX) }) || [] of String
        end

        # The `--tools` spec, held to what the writer keeps (`SPEC_MAX`): a longer one is not
        # gori's, and it reaches `ToolFilter.parse`, whose "did you mean" costs grow with it.
        private def spec(meta : Hash(String, JSON::Any)) : String?
          text(meta, "tools", SPEC_MAX + 1).try { |s| s.size > SPEC_MAX ? SPEC_TOO_LONG : s }
        end

        # A count or a size as gori would have written it: an integer from 0 to `Int32::MAX`,
        # or nil. `as_i64?` RAISES on a number that does not fit, and a line in this file is
        # not trusted to be one gori wrote — which is also why the range is checked: these are
        # added up, and a sum that overflows raises too.
        private def int(row : Hash(String, JSON::Any), key : String) : Int64?
          row[key]?.try(&.raw.as?(Int64)).try { |v| v if 0 <= v <= Int32::MAX }
        end

        # Large groups of short timings tend to repeat the same few
        # millisecond values. A fixed histogram needs no copy or sort.
        private def self.small_median(values : Array(Int64), rank : Int32) : Int64?
          return if values.size < 256
          return if values.first >= 256 && values.last >= 256
          counts = StaticArray(Int32, 256).new(0)
          values.each do |value|
            return if value < 0
            # An occasional slow call cannot lower the median. If the
            # requested rank lies above the bins, fall back to sorting.
            counts[value.to_i] += 1 if value < counts.size
          end
          low_byte(counts, rank, 0_i64)
        end

        private def self.low_byte(counts : StaticArray(Int32, 256), rank : Int32, prefix : Int64) : Int64?
          counts.each_with_index do |count, i|
            return (prefix << 8) | i if rank < count
            rank -= count
          end
          nil
        end

        # Most sizes fit in two bytes. Count their high bytes on the
        # first pass and restart with four bytes only if necessary.
        private def self.banded_median(values : Array(Int64), rank : Int32) : Int64?
          return if values.size < 256
          select_median(values, rank, 8) || select_median(values, rank, 24)
        end

        # Narrow the rank one byte at a time, retaining only the 256
        # counters for the prefix that contains the requested sample.
        private def self.select_median(values : Array(Int64), rank : Int32, shift : Int32) : Int64?
          counts = StaticArray(Int32, 256).new(0)
          values.each do |value|
            high = value >> shift
            return unless 0 <= high < 256
            counts[high.to_i] += 1
          end
          prefix = 0_i64
          loop do
            byte = 0
            while rank >= counts[byte]
              rank -= counts[byte]
              byte += 1
            end
            prefix = (prefix << 8) | byte
            break if shift == 8
            shift -= 8
            counts.fill(0)
            values.each do |value|
              group = value >> shift
              counts[(group & 255).to_i] += 1 if group >> 8 == prefix
            end
          end
          # The final byte always has the same shift. Reuse the
          # small-counter histogram lookup for this last pass.
          counts.fill(0)
          values.each do |value|
            counts[(value & 255).to_i] += 1 if value >> 8 == prefix
          end
          low_byte(counts, rank, prefix)
        end

        # The upper median, or nil for no samples.
        def self.median(values : Array(Int64)) : Int64?
          return nil if values.empty?
          mid = values.size // 2
          # Repeated catalog sizes and sub-millisecond calls often
          # form constant runs. Only copy and sort on an inversion.
          values.each_cons_pair do |a, b|
            if a > b
              return small_median(values, mid) || banded_median(values, mid) || values.sort[mid]
            end
          end
          values[mid]
        end
      end
    end
  end
end
