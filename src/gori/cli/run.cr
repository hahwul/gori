require "option_parser"
require "levenshtein"
require "json"
require "base64"
require "../config"
require "../utf8"
require "../paths"
require "../wordlist_catalog"
require "../payload_from"
require "../settings"
require "../env"
require "../app"
require "../store"
require "../project"
require "../project_registry"
require "../project_archive"
require "../agent_presence"
require "../ql"
require "../scope"
require "../host_overrides"
require "../sitemap"
require "../proxy/codec/content_decode"
require "../repeater/engine"
require "../repeater/h2_engine"
require "../repeater/ws_engine"
require "../repeater/flow_request"
require "../repeater/diff"
require "../repeater/minimize"
require "../repeater/legacy_group"
require "../repeater/draft_markers"
require "../repeater/message_diff"
require "../repeater/send_error"
require "../repeater/request_rules"
require "../fuzz"
require "../decoder"
require "../miner"
require "../sequencer"
require "../authorize/plan"
require "../discover"
require "../discover/adapters"
require "../oast/provider_config"
require "../oast/sessions"
require "../session_refresh"
require "../probe/passive"
require "../probe/group"
require "../notes"
require "../issues_export"
require "../links"
require "../import"
require "../redact/policy"
require "../redact/wire"
require "../session_from_flow"
require "../shell_env"
require "../windows_batch"
require "../android"
require "../export/curl"
require "../export/python_requests"
require "../export/js_fetch"
require "../export/go_http"
require "../export/httpie"
require "../export/csrf_poc"
require "./output"
require "../mcp/serialize"
require "./run/subcommand"
require "./run/interrupt"
require "./run/capture"
require "./run/shell"
require "./run/browser"
require "./run/android"
require "./run/history"
require "./run/redact"
require "./run/repeater"
require "./run/repeater_minimize"
require "./run/send"
require "./run/compare"
require "./run/diff"
require "./run/intercept"
require "./run/fuzz_args"
require "./run/payload_from"
require "./run/request_macro"
require "./run/fuzz"
require "./run/fuzz_saved"
require "./run/mine"
require "./run/sequence"
require "./run/authorize"
require "./run/cache_deception"
require "./run/cache_poisoning"
require "./run/session"
require "./run/discover"
require "./run/dom"
require "./run/wordlist"
require "./run/oast"
require "./run/sitemap"
require "./run/sitemap_params"
require "./run/sitemap_js"
require "./run/sitemap_export"
require "./run/import"
require "./run/probe"
require "./run/notes"
require "./run/notify"
require "./run/issues"
require "./run/links"
require "./run/evidence"
require "./run/retest"
require "./run/steps"
require "./run/jwt"
require "./run/saml"
require "./run/cookie"
require "./run/decoder"
require "./run/grpc"
require "./run/graphql"
require "./run/rewriter"
require "./run/colormarker"
require "./run/views"
require "./run/project"
require "./run/project_network"
require "./run/project_default"
require "../plural"

module Gori
  module CLI
    # The headless surfaces' log sink. A closed STDERR (an agent that stopped reading it, a
    # `2>&-`) made the stdlib backend's write raise EPIPE, which killed the async dispatcher's
    # fiber: about 2k entries later every `Log` call blocked for good, and `gori mcp` stopped
    # answering tools and never exited on stdin EOF. A log line nobody reads is dropped.
    #
    # It is also the one place a log line is made terminal-safe. A log message carries peer
    # bytes as often as not — `alt-svc #{host}: #{note}` quotes the origin's own Alt-Svc value,
    # so `h3=":443\e]0;PWNED\a"` retitled the operator's terminal from `gori run capture` —
    # and patching each call site would miss the next one. `TerminalSafeLogFormat` runs the
    # message through `Output.term_line` and the exception through `term_safe_multiline`.
    class StderrLog < ::Log::IOBackend
      def initialize
        super(STDERR, formatter: TerminalSafeLogFormat)
      end

      def write(entry : ::Log::Entry) : Nil
        super
      rescue IO::Error
      end
    end

    # `::Log::ShortFormat`'s layout, with the two parts that carry runtime text made safe.
    ::Log.define_formatter TerminalSafeLogFormat, "#{timestamp} #{severity} - #{source(after: ": ")}#{message}" \
                                                  "#{data(before: " -- ")}#{context(before: " -- ")}#{exception}"

    struct TerminalSafeLogFormat
      def message : Nil
        @io << Output.term_line(@entry.message)
      end

      def exception(*, before = '\n', after = nil) : Nil
        return unless ex = @entry.exception
        @io << before << Output.term_safe_multiline(ex.inspect_with_backtrace) << after
      end
    end

    # `gori run <subcommand>` — the non-interactive CLI. Scripts the same project
    # data the TUI works on, built directly on the Store / Repeater / Session APIs
    # (NOT the verb system, whose ExecContext is ~60 UI-action methods that only
    # make sense in front of a terminal). Read subcommands open the store read-only
    # and never take the capture lock, so they're safe to run alongside a live
    # capturing instance (SQLite WAL; #752).
    module Run
      # A broken STDOUT pipe (`gori run … | head`) is answered once, in `CLI.run`.
      # The requested error output for the invocation, even if a callback fails before
      # OptionParser reaches the last format option.
      class_property? json_stdout : Bool = false

      # Whether the command has printed an answer on stdout (`puts` below), so a refusal after it
      # adds nothing: a second document behind a preview would make both unparseable.
      class_property? answered : Bool = false

      TARGET_FLAGS = {"--project", "--db"}

      def self.dispatch(args : Array(String)) : Nil
        with_run_args(args) { |parsed| dispatch_subcommand(parsed) }
      end

      # Only reached for CLI.local_listing? invocations. Use the same
      # per-command parsers and keep startup independent of other commands.
      def self.dispatch_listing(args : Array(String)) : Nil
        with_run_args(args) do |parsed|
          case parsed.first?
          when "history", "ls"             then cmd_history(parsed[1..])
          when "notes"                     then cmd_notes(parsed[1..])
          when "views"                     then cmd_views(parsed[1..])
          when nil, "-h", "--help", "help" then print_help
          else                                  raise Error.new("expected a local listing")
          end
        end
      end

      private def self.with_run_args(args : Array(String), & : Array(String) ->) : Nil
        route_logs_to_stderr
        self.json_stdout = json_requested?(args)
        self.answered = false
        args = hoist_target_flags(args)
        args = local_help_args(args)
        Settings.load # global env vars (and other persisted defaults) for all subcommands
        yield args
      rescue ex : Gori::Error
        # `CLI.run` prints the same line for every surface; here it answers `--json` too. Coded as
        # MCP codes a raised one: it is about a value the caller gave, not a broken gori.
        abort "gori: #{ex.message.presence || ex.class}"
      end

      # stdout is a command's answer. `abort` needs to know whether one is already out.
      def self.puts(*objects) : Nil
        self.answered = true
        return ::puts(*objects) unless json_stdout?
        ::puts(*objects.map { |o| o.is_a?(String) ? Output.json_safe(o) : o })
      end

      # A refusal: inside this module a bare `abort` is this method, so no command has to
      # remember `--json`, under which stdout gets the failed-call object.
      #
      # The default code is MCP's for a bad argument, which most refusals are. A refusal a script
      # would act on differently names its own: `not_found_abort`, `scope_abort`, `busy_abort`,
      # `network_abort`, `failed_abort`, or `code: "CONFIRM_REQUIRED"` for one that `--yes` answers.
      def self.abort(message : String, kind : String = "invalid_argument",
                     code : String = "INVALID_ARGUMENT", retryable : Bool = false) : NoReturn
        # argv and file names can contain arbitrary bytes. PCRE validates the entire
        # string even when the prefix we strip is ASCII.
        message = message.scrub
        refuse message, (failure_json(refusal_reason(message), kind, code, retryable) if json_stdout?)
      end

      # Where every refusal ends: the line on STDERR, `object` on stdout unless an answer is
      # already there, exit 1. In that order: with no reader on stdout (`| jq` and no jq, `>&-`)
      # the write can end the process, and the reason has to be out by then.
      def self.refuse(message : String, object : String?) : NoReturn
        # It can quote a captured host or a stored name. `object` was built from the raw text.
        message = Output.term_safe_multiline(message)
        STDERR.puts message rescue nil # a closed STDERR must not cost stdout its object
        if object && !answered?
          begin
            puts object
            STDOUT.flush
          rescue IO::Error
          end
        end
        exit 1
      end

      # The sentence without the command each of its lines starts with: a script knows what it
      # ran. A flag in front of the colon (`gori run fuzz --message-frame: …`) says what was
      # wrong, so it stays.
      def self.refusal_reason(message : String) : String
        message.gsub(/^gori(?: run(?: [a-z][\w-]*)*)?: /m, "")
      end

      # Only rewrite exact help paths. Passing arbitrary words on to a write
      # command could consume --help as a value or positional note text.
      private def self.local_help_args(args : Array(String)) : Array(String)
        if args[0]? == "--json" && args[1]? == "notes"
          usage_abort("gori run notes: put --json after the command, e.g. gori run notes list --json")
        end
        return args unless args[0]? == "help" && args.size.in?(2, 3) && args[1..].none?(&.starts_with?('-'))
        sub, verb = args[1], args[2]?
        return [sub] unless SUBCOMMAND_NAMES.includes?(sub) # refused by name, with the near one
        return [sub, "--help"] unless verb && help_verb?(sub, verb)
        [sub, verb, "--help"]
      end

      # Whether `gori run -h` lists `sub verb`. `notes` and `project` list some verbs in one row.
      private def self.help_verb?(sub : String, verb : String) : Bool
        case sub
        when "notes"   then return true if verb.in?("list", "create", "update", "append", "delete")
        when "project" then return true if verb.in?("list", "create", "switch")
        end
        COMMAND_PATHS.includes?("#{sub} #{verb}")
      end

      # The flags that take the NEXT word as their value (`-q x`, `--query x`), whatever it
      # looks like: `-q --json` searches for "--json". Pinned to the parsers by
      # `spec/cli/run/json_refusals_spec.cr`. Options whose arity depends on the command
      # are handled separately below.
      private VALUE_FLAGS = Set.new(%w[
        -b -d -f -H -l -n -o -p -q -r -s -t -v -w -X
        --add --alg --algorithm --as --assert --attack --auto-reply --before-id --bind-from --body --body-as --body-file --browser
        --brute --bucket --burp --ca-dir --case --category --client --cluster --code --color --column
        --concurrency --containment --context --cookie --copy-header --curl --cvss --data
        --db --delay --delete --description --detail --detail-file --device-port --direction --endpoint --expect --export
        --extensions --extract --extractor --fail-on --fault --fc --fg --fh --field --fields
        --file --filter --find --find-context --find-from --find-max --fl --flow --flows --for --form-key
        --fr --from --from-db --from-flow --fs --ft --fw --graphql --grpc-field --hang --har --hash
        --head --header --hex --hook --host --id --identities --idle-ms --if-revision --input --insomnia
        --interval --ip --issue --json-field --json-pointer --jsonpath --keep --key --kind
        --level --limit --listen --locations --macro --macro-every --macro-expect
        --macro-on-failure --map-dir --mark --match --max --max-body --max-bytes --max-depth
        --max-endpoints --max-flows --max-redirs --max-requests --max-samples --mc --message
        --message-frame --method --mg --mh --ml --mode --move --mr --ms --mt --mw --name --name-id --note
        --note-position --notes --notes-file --null --numbers --oas --offset --op --opcode
        --order --origin --output --owner --owns --pane --param --parent-pid --part --path --pattern --payload
        --payload-from --payload-from-locations --payload-from-max-flows
        --payload-from-max-values --payloads --port --position --postman --prefix --preset
        --project --provider --proxy --query --race --race-warmup --range --rate --raw
        --raw-file --ready-file --redact --ref --ref-id --refresh --refresh-before --regex-replace
        --region --remote-debugging-port --remove --repeat --repeater --repeaters --request --request-file
        --request-raw --respond --response-file --retries --rm-header --role --rule --run --salt
        --samples --scope --secret --secrets --selector --serial --server --session --set
        --set-header --severity --shell --side --since --skip --slot --sni --sort --sse-events --sse-time
        --status --step --stop-after-matches --stop-on --strip-prefix --style --suffix --tag --tags
        --target --text --throttle --timeout --timestamp --title --tls-preset --to --to-db
        --token --token-cookie --token-header --tokens --type --unpack --url --urls --value --values
        --variant --variants --verdict --view --warmup --when --wordlist --ws-match --wsdl
      ])

      private VALUE_OPTION_PATHS = {
        "-k"               => [%w[project scope add], %w[project scope update], %w[project scope edit]],
        "--count"          => [%w[sequence], %w[seq], %w[repeater timing]],
        "--encode"         => [%w[fuzz]],
        "--location"       => [%w[sitemap params]],
        "--record-history" => [%w[fuzz]],
        "--regex"          => [%w[sequence], %w[seq]],
      }
      private SHORT_SWITCHES = Set{"-L", "-a", "-h", "-k", "-y"}

      def self.option_value_follows?(arg : String, argv : Array(String), *, command_index : Int32 = 0) : Bool
        return true if value_flag?(arg, argv, command_index)
        return false unless arg.starts_with?('-') && !arg.starts_with?("--") && arg.ascii_only? && arg.bytesize > 2

        # A required short option ends a bundle. Anything after it is its inline value.
        arg[1..].each_char_with_index do |char, index|
          flag = "-#{char}"
          return index + 2 == arg.bytesize if value_flag?(flag, argv, command_index)
          return false unless SHORT_SWITCHES.includes?(flag)
        end
        false
      end

      private def self.value_flag?(arg : String, argv : Array(String), command_index : Int32) : Bool
        return true if arg == "--format" || VALUE_FLAGS.includes?(arg)
        return false unless paths = VALUE_OPTION_PATHS[arg]?

        # Target selectors can appear before or between the command words.
        words = hoist_target_flags(argv[command_index..])
        return false if words.first? == "fuzz" && words[1]?.in?("list", "show", "delete")
        paths.any? { |path| words.first(path.size) == path }
      end

      # The last recognized format wins, including for an argument error that interrupts
      # parsing. Stop at a standalone `--` and skip tokens another flag takes as its value.
      def self.json_requested?(args : Array(String)) : Bool
        json = false
        i = 0
        while a = args[i]?
          break if a == "--"
          value = if a == "--format"
                    args[i + 1]?
                  elsif a.starts_with?("--format=")
                    a.lchop("--format=")
                  end
          if a == "--json"
            json = true
          elsif value && (format = format_name(value))
            json = format.in?(:json, :jsonl)
          end
          i += option_value_follows?(a, args) ? 2 : 1
        end
        json
      end

      # A usage refusal: the line on STDERR, and under `--json` the failed-call object on stdout
      # (`INVALID_ARGUMENT`, or `QUERY_SYNTAX` for a query, as MCP codes them).
      def self.usage_abort(message : String, code : String = "INVALID_ARGUMENT", store : Store? = nil) : NoReturn
        abort_closing(store, message, code: code)
      end

      # A call that was fine and still did not work: a query SQLite refused, a file that could not
      # be written. MCP codes these `INTERNAL`.
      def self.failed_abort(message : String, store : Store? = nil) : NoReturn
        abort_closing(store, message, kind: "failed", code: "INTERNAL")
      end

      # The peer did not answer, coded from `error` as a failed send is (`Repeater::SendError`).
      def self.network_abort(message : String, error : String?, store : Store? = nil) : NoReturn
        kind = Repeater::SendError.kind(error) || "other"
        code = Repeater::SendError.code(kind)
        abort_closing(store, message, kind, code, Repeater::SendError.retryable?(code, delivered: false))
      end

      # `--project`/`--db` anywhere among the leading words — before the subcommand
      # (`gori run --project=X history`) or between its verbs (`gori run project --project=X
      # scope add`) — moved past those words, where every subcommand's parser reads them
      # (#1625). Each dispatcher routes on the words alone, so a target flag in front of a
      # verb made it "unknown subcommand", an unknown option, or a silent default read.
      #
      # Only the leading run, ended by the first OTHER flag or `--`: past it, a token that
      # merely looks like `--db` can be another flag's value, and the parser already takes
      # flags in any order there. In the run nothing else takes a value, so `--project X`
      # takes `X` unambiguously.
      def self.hoist_target_flags(args : Array(String)) : Array(String)
        # Only a target in the first option position can change the order.
        # Return a fresh array either way, as callers can parse it in place.
        i = args.index(&.starts_with?('-'))
        return args.dup unless i && target_flag_name(args[i])

        words = args.first(i)
        flags = [] of String
        while i < args.size
          arg = args[i]
          if name = target_flag_name(arg)
            flags << arg
            if arg == name && (value = args[i + 1]?)
              flags << value
              i += 1
            end
            i += 1
          elsif arg.starts_with?('-')
            break
          else
            words << arg
            i += 1
          end
        end
        words.concat(flags).concat(args[i..])
      end

      private def self.target_flag_name(arg : String) : String?
        TARGET_FLAGS.find do |f|
          arg.starts_with?(f) && (arg.bytesize == f.bytesize || arg.byte_at(f.bytesize) == '='.ord)
        end
      end

      # STDOUT on these commands is DATA — a flow listing, a sitemap tree, `--format json` being
      # piped into `jq`. Nothing had pointed the root logger anywhere, so it sat on Crystal's
      # default STDOUT backend and any `Log.warn` in the code these commands run landed in the
      # middle of that data. Reproduced with `OpenLock`'s "held by a destructive operation"
      # warning: the operator got a raw timestamped log line on STDOUT and the clean sentence on
      # STDERR, the same failure said twice on two streams, one of which a pipe was reading.
      #
      # STDERR is where the other non-TUI surfaces already put it (`gori mcp`,
      # `App#run_capture`), so this is the read side joining them rather than a new policy. Not
      # in `dispatch_subcommand`: `run capture` calls `setup_logging` itself and this must not
      # be the thing that decides for it, but it must be in place before ANY subcommand runs.
      private def self.route_logs_to_stderr : Nil
        ::Log.setup(:info, StderrLog.new)
      rescue
        # A logger that cannot be configured is not a reason to refuse the command; the worst
        # case is the behaviour that shipped.
      end

      # --- Subcommand registry ----------------------------------------------------
      #
      # Generated from the `@[Subcommand]` annotations (run/subcommand.cr) on the `cmd_*`
      # entry points, once every `run/*.cr` reopen has been parsed: the name → handler
      # dispatch and the `gori run -h` table both derive from the same declarations, so a
      # subcommand is declared once, next to its body, and adding one touches only its own
      # file. Running order is definition order, which is the `require "./run/…"` order at
      # the top of this file — that list IS the help page's order.
      macro finished
        {% cmds = @type.class.methods.select(&.annotation(Subcommand)) %}
        {% for m in cmds %}
          {% anns = m.annotations(Subcommand) %}
          {% if anns.size != 1 %}
            {% raise "#{m.name}: an entry point carries exactly one @[Subcommand] (found #{anns.size})" %}
          {% end %}
          {% unless m.name.starts_with?("cmd_") %}
            {% raise "#{m.name}: @[Subcommand] belongs on a cmd_* entry point — a def inserted between the annotation and its cmd_ takes it, and the subcommand silently runs that def instead" %}
          {% end %}
          {% ann = anns[0] %}
          {% if ann.args.empty? || !ann.args.all?(&.is_a?(StringLiteral)) %}
            {% raise "#{m.name}: @[Subcommand] takes the name and its aliases as string arguments" %}
          {% end %}
          {% for key in ann.named_args.keys %}
            {% unless key.stringify == "help" %}
              {% raise "#{m.name}: unknown @[Subcommand] option '#{key}' — only help: is accepted" %}
            {% end %}
          {% end %}
          {% if !ann[:help].is_a?(ArrayLiteral) || ann[:help].empty? %}
            {% raise "#{m.name}: @[Subcommand] needs help: [{name column, description}, …] with at least one row" %}
          {% end %}
        {% end %}

        private def self.dispatch_subcommand(args : Array(String)) : Nil
          # No args / -h / --help all print help. `args[1..]` is only reached in the named
          # branches, where args[0] matched a subcommand string (so args is non-empty and the
          # tail slice is safe).
          case sub = args.first?
          # `help` too: it is the word people type, and refusing it pointed them at `shell`.
          # `help fuzz` never gets here (`local_help_args`).
          when nil, "-h", "--help", "help" then print_help
          {% for m in cmds %}
            when {{ m.annotation(Subcommand).args.splat }} then {{ m.name }}(args[1..])
          {% end %}
          else
            # A short refusal on STDERR (#1389), not the ~80-line help on STDOUT: a typo'd
            # `gori run histroy` exited 1 having written the whole help into the pipe a script
            # was reading, with no word about which subcommand was meant.
            usage_abort unknown_verb_message("gori run", sub, SUBCOMMAND_NAMES)
          end
        end

        # Every name and alias `dispatch_subcommand` answers, for the did-you-mean.
        SUBCOMMAND_NAMES = [
          {% for m in cmds %}
            {% for name in m.annotation(Subcommand).args %}
              {{ name }},
            {% end %}
          {% end %}
        ] of String

        # Collect the leading command words once, alongside the help
        # table. Keep both the bare name and the full path, in declaration
        # order. The first option, placeholder or alias ends the path.
        {% paths = [] of String %}
        {% lines = [] of String %}
        # `gori run -h` rows: {name column, description}, one or more per subcommand.
        SUBCOMMANDS = [
          {% for m in cmds %}
            {% for row in m.annotation(Subcommand)[:help] %}
              {% words = [] of String %}
              {% for word, i in row[0].split %}
                {% if i == words.size && word =~ /\A[a-z][a-z-]*\z/ %}
                  {% words << word %}
                {% end %}
              {% end %}
              {% paths << words.first << words.join(" ") %}
              {% gap = SUBCMD_COL_W - row[0].size %}
              {% lines << ("  " + row[0] + " " * (gap > 1 ? gap : 1) + row[1]) %}
              {{ row }},
            {% end %}
          {% end %}
        ]
        COMMAND_PATHS = {{ paths.uniq }}
        HELP_ROWS     = {{ lines.join("\n") }}
      end

      # The refusal for a subcommand or verb nobody registered (#1389): one line naming the typo,
      # the nearest real name when there is one, and where the list is. Said on STDERR by the
      # caller's refusal handler, which also writes a structured error when requested.
      def self.unknown_verb_message(prefix : String, word : String, candidates : Enumerable(String)) : String
        msg = "#{prefix}: unknown subcommand '#{CLI::Output.term_safe(word)}'"
        if near = nearest_name(word, candidates)
          msg += " — did you mean '#{near}'?"
        elsif path = cli_spelling(word, prefix.lchop("gori run").strip)
          msg += " — the CLI spells that 'gori run #{path}'"
        end
        "#{msg}\nRun '#{prefix} --help' for the list."
      end

      # The MCP tool names derivation (`derive_cli_path`) cannot reach, or reaches wrongly.
      # Every value is checked against COMMAND_PATHS (spec/cli/run_spec.cr).
      MCP_TOOL_PATHS = {
        "get_flow"                => "show",
        "get_response_body_chunk" => "show",
        "delete_flow"             => "history delete",
        "delete_probe_rule"       => "probe rules",
        "get_retest_run"          => "retest runs",
        "delete_retest_run"       => "retest",
        "get_steps"               => "steps show",
        "create_steps_issue"      => "steps issue",
        "link_evidence"           => "evidence",
        "list_rule_presets"       => "rewriter preset",
        "create_rule_from_preset" => "rewriter preset",
        "send_websocket"          => "repeater send",
        "ws_session_open"         => "repeater ws",
        "ws_session_send"         => "repeater ws",
        "ws_inject"               => "intercept",
        "reply_to_operator"       => "notify",
      }

      # A word of an MCP name naming a command it does not spell: `list_rules` is `rewriter`,
      # `list_params` is `sitemap params`. Tried last, after the name's own words.
      MCP_NOUNS = {
        "rule" => "rewriter", "color" => "colormarker", "scope" => "project scope",
        "sandbox" => "project sandbox", "env" => "project env", "override" => "project host-override",
        "params" => "sitemap params", "js" => "sitemap js", "openapi" => "sitemap export",
        "race" => "repeater race", "timing" => "repeater timing",
      }

      # The `gori run` command an MCP tool name (or a hyphenated guess at one) means, or nil:
      # `list_history` → "history", `run_retest` → "retest run". Only a word with a `_`/`-` in
      # it: a bare word reaching here is a typo or a verb of another command (`intercept show`),
      # not an MCP name. Only ever a path `gori run -h` lists, so a stale guess says nothing.
      # `under`: the subcommand whose verb was unknown (`repeater`), which then has to own the
      # answer: `repeater send-ws` must not be sent to the top-level `gori run send`.
      def self.cli_spelling(word : String, under : String = "") : String?
        return nil if word.starts_with?('-')
        w = word.downcase.tr("-", "_")
        return nil unless w.includes?('_')
        path = MCP_TOOL_PATHS[w]? || derive_cli_path(w.split('_').reject(&.empty?))
        return nil unless path && COMMAND_PATHS.includes?(path)
        path if under.empty? || path.starts_with?("#{under} ")
      end

      # MCP spells `verb_noun` (`create_repeater`) or `noun_verb` (`probe_dismiss`); the CLI
      # spells `noun verb`. So: a listed "noun verb" out of the name's words (its leading verb
      # first), else the first word that is a subcommand, else a word MCP_NOUNS knows.
      private def self.derive_cli_path(words : Array(String)) : String?
        pairs = (1...words.size).map { |i| {words[i], words[0]} }
        words.each_combination(2) { |(a, b)| pairs << {a, b} }
        pairs.each do |noun, verb|
          next unless cmd = subcommand_for(noun)
          {verb, "#{verb}s", verb.rchop('s'), verb == "get" ? "show" : verb}.each do |v|
            return "#{cmd} #{v}" if COMMAND_PATHS.includes?("#{cmd} #{v}")
          end
        end
        joined = (0...words.size - 1).map { |i| "#{words[i]}-#{words[i + 1]}" } # cache_deception_check
        (words + joined).each { |t| subcommand_for(t).try { |cmd| return cmd } }
        words.each { |t| (MCP_NOUNS[t]? || MCP_NOUNS[t.rchop('s')]?).try { |path| return path } }
        nil
      end

      # The subcommand a word of an MCP name names, singular or plural (`issue`, `links`).
      private def self.subcommand_for(word : String) : String?
        {word, "#{word}s", word.rchop('s')}.find { |c| !c.includes?(' ') && COMMAND_PATHS.includes?(c) }
      end

      # The one name within edit distance of `word` — 1 for a short word, where 2 would make
      # almost anything "near", else 2 — or nil. A leading `-` is never a name.
      def self.nearest_name(word : String, candidates : Enumerable(String)) : String?
        return nil if word.empty? || word.starts_with?('-')
        Levenshtein.find(word, candidates.to_a, word.size < 4 ? 1 : 2)
      end

      # Left column width for `gori run -h` subcommand names (longest: "project host-override").
      SUBCMD_COL_W = 22

      private def self.print_help : Nil
        puts "gori run — non-interactive CLI (script the proxy / history / repeater)"
        puts ""
        puts "Usage: gori run <subcommand> [options]"
        puts ""
        puts "Subcommands:"
        puts HELP_ROWS
        puts ""
        puts "Most read subcommands accept --project NAME or --db PATH, before or after the"
        puts "subcommand; with neither they use $#{DEFAULT_PROJECT_ENV}, else the `project switch` pin,"
        puts "else the most-recently-active project. See 'gori run <subcommand> --help'."
      end

      # --- shared helpers ----------------------------------------------------

      # The SQLite wait budget for a SHORT-LIVED subcommand: open, one or two writes, exit.
      # SQLite's busy handler sleeps inside C and therefore blocks this process's whole
      # cooperative scheduler. Five seconds per Store.open/write is especially misleading in a
      # create/send loop: every open, session write and response write can pay it again before
      # the command prints anything. Keep those bounded and let the error below say what to do
      # when a live TUI owns the writer slot (#1118).
      #
      # NOT every `gori run` is one-shot, and `open_store` is the single door all of them use.
      # `discover`, `fuzz`, `import`, `probe`, `retest run`, `oast listen`/`resume` and the
      # `intercept` verbs keep the project open for the length of a crawl, a sweep, a 200 MB HAR
      # stream or a bounded poll, and write through it as they go — exactly the shape the TUI's
      # capture writer has, and exactly where a one-second refusal turns one busy commit on the
      # peer's side into a dropped batch of findings. Those callers pass `long_running: true`
      # and keep the Store's own defaults (`store_budget`).
      CLI_BUSY_TIMEOUT_MS          = 1_000
      CLI_CHECKOUT_TIMEOUT_SECONDS =   1.0

      # `{busy_timeout_ms, checkout_timeout_seconds}` for a CLI store open. Public and pure so
      # the choice is pinned by a spec rather than by timing a contended open.
      def self.store_budget(long_running : Bool) : {Int32, Float64}
        return {Store::SQLITE_BUSY_TIMEOUT_MS, Store::DB_CHECKOUT_TIMEOUT_SECONDS} if long_running
        {CLI_BUSY_TIMEOUT_MS, CLI_CHECKOUT_TIMEOUT_SECONDS}
      end

      # Is a subcommand's first token a VERB, as opposed to a flag or nothing at all?
      #
      # A `case args.first?` that ends in `else <the read command>` treats an unrecognized verb
      # as the default read, which is how `gori run issues remove 1` printed the issue list and
      # exited 0 having deleted nothing, and how `gori run links remove …` listed instead of
      # unlinking. Both are mutations that silently no-op with a SUCCESS status — the worst
      # failure mode for a surface scripts consume. So the `else` branch asks this first and
      # rejects a verb it does not know, while a leading flag (`--project x`, meaning "list")
      # and an empty argv still fall through to the read command.
      #
      # Only applicable to the verb-ONLY subcommands. The ones taking a bare positional —
      # `history`/`probe`/`sitemap` (a QL query), `notes` (`<n>`), `decoder` (a chain),
      # `repeater`/`show`/`fuzz` (an id) — legitimately receive a non-flag first token as DATA,
      # and reject a bad verb downstream when validating it.
      #
      # `rewriter`, `project` and `intercept` still hand-roll this same `starts_with?('-')` test
      # beside their own `case` (7 sites). Routing them through here is worth doing, but it
      # changes how they treat an empty-string token, so it wants its own change rather than
      # riding along with a bug fix.
      private def self.verb_token?(sub : String?) : Bool
        !sub.nil? && !sub.empty? && !sub.starts_with?('-')
      end

      # The one positional a command takes, or a clean refusal — the shape the rest of this
      # surface already uses (`repeater minimize`, `notes delete`, `colormarker color rm`,
      # `views add`, … all say "too many arguments (expected one …)").
      #
      # Four commands instead spelled `unknown_args { |b, a| x = (b + a).first? }`, which keeps
      # the first token and DROPS the rest in silence: `gori run oast providers update 3 4
      # --name=x` renamed provider 3, ignored 4, and exited 0 with a success line naming one
      # provider — from which the operator cannot tell that the other was never touched. Same
      # for `oast resume 1 2`, `grpc reflect URL1 URL2` and `grpc forget A B`. A dropped
      # argument that leaves a SUCCESS status is the failure mode a scripted surface can least
      # afford, which is why every other command here refuses it.
      #
      # Parses through `parse_args`, so both halves of `unknown_args` are read: a bare word
      # after `--` lands in the second, and reading only the first would lose it.
      private def self.one_positional(args : Array(String), prefix : String, what : String,
                                      & : OptionParser ->) : String?
        one_positional_list(args, prefix, what) { |p| yield p }.first?
      end

      # The same guard for the sites that keep the ARRAY (because they read `.first?` later, or
      # feed it to a `||` that offers a flag as the other spelling). Six commands collected
      # `before + after` and then read `positional.first?` with nothing in between, which drops
      # a second token exactly as `(before + after).first?` does and is not caught by grepping
      # for that shape: `gori run probe rules delete a b` deleted `a` and exited 0, and so did
      # `project scope update 3 4 --host=x`, `session add x y`, `rewriter preset add p q`,
      # `probe rules enable a b` and `probe mode passive active`. Four of those are mutations.
      private def self.one_positional_list(args : Array(String), prefix : String, what : String,
                                           & : OptionParser ->) : Array(String)
        refuse_extra_positionals(parse_args(args, prefix) { |p| yield p }, prefix, what)
      end

      # …and from INSIDE an `unknown_args` handler, for a parser kept whole because its usage
      # is printed later (`redact use`, `repeater move`). Minus the stray flags: OptionParser
      # runs `unknown_args` BEFORE `invalid_option`, so a flag the parser does not know was
      # counted as a second token — `redact rm NAME --json` refused as "too many arguments".
      # Left out here, it reaches `invalid_option` and is named as unknown.
      private def self.one_positional_list(before : Array(String), after : Array(String),
                                           prefix : String, what : String) : Array(String)
        refuse_extra_positionals(before.reject { |a| a.starts_with?('-') && a != "-" } + after, prefix, what)
      end

      # Only `before` is filtered, and only there: a word after `--` is a positional whatever it
      # starts with, and `parse_args` has already joined the two halves.
      private def self.refuse_extra_positionals(all : Array(String), prefix : String, what : String) : Array(String)
        if msg = extra_positional_error(all, prefix, what)
          usage_abort msg
        end
        all
      end

      # The decision and the message, split from the abort so a spec can drive both — the same
      # split, for the same reason, as `list_leftover_error` and `two_targets_error`.
      def self.extra_positional_error(all : Array(String), prefix : String, what : String) : String?
        return nil if all.size <= 1
        "#{prefix}: too many arguments (expected one #{what}, got: #{all.join(" ")})"
      end

      # ZERO positionals: the same decision for a command whose every argument is a flag.
      #
      # `one_positional*` above covers the sites that KEEP the first token and drop the rest.
      # This is one step further down the same slope: three `repeater` subcommands installed
      # no `unknown_args` handler at all, and `OptionParser`'s default one is silent — so
      # `gori run repeater create -t URL -f req.txt extra.txt` built the session from
      # `req.txt`, discarded `extra.txt` and printed `Repeater session #N created
      # successfully.`, and `repeater h2 --target U --fields F stray` put the request on the
      # wire without a word. A dropped argument under a SUCCESS status is what a scripted
      # surface can least afford, which is the whole argument the twelve sites above make.
      #
      # `hint` names the flag the value belongs to, because a bare token here is almost always
      # something the operator meant to pass through one.
      def self.no_positional_error(all : Array(String), prefix : String, hint : String) : String?
        return nil if all.empty?
        "#{prefix}: unexpected argument#{all.size == 1 ? "" : "s"} #{all.join(" ").inspect} — #{hint}"
      end

      # Parse a command whose every argument is a flag (`parse_args`), refusing any leftover word.
      #
      # A method rather than copies of the idiom, because the subtle half is
      # `before + after`: a copy that keeps only `before` lets a bare word after `--` through
      # in silence, which is the same footgun `optionparser-unknown-args` was written about.
      # Routing through `parse_args` makes the correct form the only form, and the call site
      # reads as what it means.
      private def self.parse_no_positionals(args : Array(String), prefix : String, hint : String,
                                            & : OptionParser ->) : Nil
        positional = parse_args(args, prefix) { |p| yield p }
        if msg = no_positional_error(positional, prefix, hint)
          usage_abort msg
        end
      end

      # `--db` and `--project` both name the target, so BOTH is not a preference to resolve —
      # it is two answers to one question, and silently keeping one is the failure this
      # surface is least able to survive.
      #
      # `--db` used to win without a word, so `gori run history --db "$DB" --project "$PROJ"`
      # with a `$PROJ` that does not even exist read `$DB` and exited 0 — the project name the
      # operator typed was never resolved, never checked, never mentioned. Harmless on a read;
      # `history delete -q … --yes`, `history clear --yes` and `project delete` take the same
      # pair of flags, and there the invisible winner decides which project gets emptied.
      #
      # A clean usage error rather than a warning, for the reason `import_source` gives about
      # two source flags: zero or two+ is a usage error, and a script's STDERR is exactly what
      # nobody reads.
      #
      # This IS a breaking change, and calling it a clarification would be dishonest: the old
      # behaviour was deterministic and documented ("--db=PATH — wins over everything"), so a
      # wrapper that pinned `--db` and passed a caller's `--project` through — `gr() { gori run
      # "$@" --db "$GORI_DB"; }` — worked and now aborts. It is taken deliberately, because the
      # same flag pair reaches `history delete --yes`, `history clear --yes` and `project
      # delete`, where the invisible winner decides which project gets emptied; a wrapper is
      # fixed by dropping one flag, and there is no equivalent repair for the wrong project.
      # The guide and the CLI reference both say so now.
      #
      # `presence`, so a `--project=` / `--db=` with nothing after the `=` is not counted as an
      # answer and the pair is left to the precedence below, resolving exactly as it did.
      private def self.refuse_two_targets(project_name : String?, db_path : String?,
                                          prefix : String = "gori run",
                                          project_flag : String = "--project",
                                          db_flag : String = "--db") : Nil
        if msg = two_targets_error(project_name, db_path, prefix, project_flag, db_flag)
          usage_abort msg
        end
      end

      # The sentence, split from the abort so a spec can pin both the condition and the
      # wording — `refuse_two_targets` ends in `abort`, which a spec cannot drive. Same reason
      # `colormarker_rule_row` and `view_row` are public.
      #
      # The flag NAMES are parameters, not literals, because `gori run diff` reaches the same
      # resolver twice with `--from`/`--from-db` and `--to`/`--to-db` — it accepts neither
      # `--project` nor `--db`, so a hard-coded sentence told the operator to fix flags they
      # had not typed and could not type.
      def self.two_targets_error(project_name : String?, db_path : String?,
                                 prefix : String = "gori run",
                                 project_flag : String = "--project",
                                 db_flag : String = "--db") : String?
        name = project_name.try(&.presence)
        return nil unless name && db_path.try(&.presence)
        "#{prefix}: pass #{db_flag} PATH or #{project_flag} NAME, not both " \
        "(#{db_flag} names the database file directly, so #{project_flag} #{CLI::Output.term_safe(name).inspect} would be ignored)"
      end

      # Why a create-or-reopen `--db` (capture, import, discover) is refused before the store
      # opens, or nil. Split from the abort for the same reason as `two_targets_error`. A path
      # or parent gori cannot stat (a symlink loop, a directory it may not search) is nil too:
      # `Store.open` names that errno, where `Dir.exists?` here raised a bare backtrace.
      def self.explicit_db_error(path : String, prefix : String) : String?
        return "#{prefix}: --db is a directory, not a file: #{path}" if File.info?(path).try(&.directory?)
        parent = File.dirname(path)
        "#{prefix}: --db parent directory does not exist: #{parent}" unless File.info?(parent).try(&.directory?)
      rescue File::Error
        nil
      end

      # `explicit_db_error` as the refusal, coded as a `--db` that names nothing is on a read.
      private def self.refuse_unopenable_db(path : String, prefix : String) : Nil
        explicit_db_error(path, prefix).try { |message| abort message, "not_found", "NOT_FOUND" }
      end

      # --db wins → else --project resolved via ProjectRegistry#find (exact short id
      # → exact dir slug or display name → unique id-prefix, all case-insensitive)
      # → else the most-recently-active project. Aborts when nothing resolves, and when
      # the name addresses two projects (#1163). Routing through #find is what lets a
      # read command finally select by slug/id, not display name alone (parity with MCP
      # --project).
      #
      # The default branch ANNOUNCES itself (see announce_default_project) — the whole
      # point of a default nobody typed is that it is invisible until it is wrong.
      private def self.resolve_read_project(project_name : String?, db_path : String?) : Project
        refuse_two_targets(project_name, db_path)
        if path = db_path
          project_abort("--db is not a readable file: #{path}", "not_found", "NOT_FOUND") unless File.exists?(path) && !File.directory?(path)
          return Project.new(File.basename(File.dirname(path)), path)
        end
        registry = ProjectRegistry.new(Paths.projects_dir)
        if name = project_name
          found = begin
            registry.find(name)
          rescue ex : ProjectRegistry::Ambiguous
            project_abort(ex.message.to_s, "ambiguous", "INVALID_ARGUMENT")
          end
          return found if found
          project_abort("no project matching '#{CLI::Output.term_safe(name)}'#{have_projects(registry, name)}", "not_found", "NOT_FOUND")
        end
        case chosen = default_project(registry, ENV[DEFAULT_PROJECT_ENV]?, read_default_pin)
        in String then project_abort(chosen, "no_project", "NO_PROJECT")
        in Nil    then project_abort("no projects yet — capture some traffic first, create one with `gori run project create NAME`, or pass --db PATH", "no_project", "NO_PROJECT")
        in Tuple
          announce_default_project(*chosen)
          chosen[0]
        end
      end

      # `resolve_read_project`'s refusal. Under `--json` stdout gets the failed-call object too,
      # coded as MCP codes the same answer: `NOT_FOUND` for a name that matches nothing (its
      # `switch_project`), `INVALID_ARGUMENT` for one that matches two, `NO_PROJECT` when there
      # is none to default to.
      private def self.project_abort(reason : String, kind : String, code : String) : NoReturn
        abort "gori run: #{reason}", kind, code
      end

      # Whether this process has already said which project it defaulted to.
      @@said_default_project = false

      # Where that notice goes. STDERR in production; a spec swaps in an `IO::Memory` to
      # assert on the line, because STDERR is a constant and cannot be replaced. Mirrors
      # `Settings.warning_io`, for the same reason.
      class_property default_project_io : IO? = STDERR

      # Say which project a `--project`-less command actually read — ONCE per process.
      #
      # Omitting `--project` is the common case and it silently picks the
      # most-recently-active project, so creating a project anywhere (another worktree, an
      # MCP `create_project`, a `gori run project create`) quietly re-aims every later
      # `gori run`. That is how `gori run history` printed "no flows" against a project
      # made a minute earlier while the one the operator meant still held 1609: the choice
      # was invisible, so the wrong project looked like an empty database.
      #
      # STDERR, so it stays out of a `--format json`/`jsonl`/`har` pipe on stdout — where
      # HAR already writes its own warnings — and is still seen by an operator watching a
      # terminal. Once per process because one command resolves its project up to three
      # times (the read itself, the host-override snapshot, the outbound scope load), and
      # three identical lines would read like three different projects.
      private def self.announce_default_project(project : Project, source : DefaultSource = DefaultSource::Recent) : Nil
        return if @@said_default_project
        @@said_default_project = true
        io = @@default_project_io
        return unless io
        listing_notice("gori run: using project #{CLI::Output.term_safe(project.name)} (#{source.phrase}) — " \
                       "name another with --project NAME or --db PATH", io)
      end

      # An unread listing notice must not cancel the command or its JSON reply.
      # Crystal 1.22 exits inside the write on EPIPE unless we ask for IO::Error.
      private def self.listing_notice(message : String, io : IO = STDERR) : Nil
        {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %}
          fd = io.as?(IO::FileDescriptor)
          restore = fd.try(&.exit_on_broken_pipe?)
          fd.exit_on_broken_pipe = false if fd
        {% end %}
        # Give line-buffered stderr the newline in the same write. A separate
        # newline flush leaves the failed line buffered for a second EPIPE at exit.
        io << (message.ends_with?('\n') ? message : "#{message}\n")
      rescue IO::Error
      ensure
        {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %}
          fd.exit_on_broken_pipe = true if fd && restore
        {% end %}
      end

      # Capture creates-or-reopens its target (unlike reads, which require an
      # existing one). --db targets an explicit database file instead of a project.
      private def self.resolve_capture_project(project_name : String?, db_path : String?) : Project
        refuse_two_targets(project_name, db_path, "gori run capture")
        if path = db_path
          # Catch the unopenable cases up front with a clean message — otherwise
          # SQLite raises a raw DB::ConnectionRefused backtrace deep in Session.open.
          refuse_unopenable_db(path, "gori run capture")
          return Project.new(File.basename(File.dirname(path)), path)
        end
        # create() rejects a name that slugifies to nothing (blank / punctuation-only)
        # with a Gori::Error, and Dir.mkdir_p raises a File::Error for an unusable slug
        # (e.g. longer than the filesystem's name limit). Surface both as a clean
        # `gori run capture:` message, like every other resolve_* path, instead of a raw
        # backtrace. (Non-ASCII names like "日本語" now get a hashed fallback slug in
        # ProjectRegistry#slugify, so they no longer land here.)
        registry = ProjectRegistry.new(Paths.projects_dir)
        unless name = project_name
          pinned = capture_default(registry)
          return pinned if pinned.is_a?(Project)
          name = pinned || "default"
        end
        # A project's exact short id addresses it here as on every read command (and as the
        # `GORI_PROJECT` branch above does), instead of being refused as a name that shadows
        # it. Only the EXACT id: a prefix stays a new project's name, since a short hex word
        # matching some id's start must not redirect a capture into another engagement.
        q = name.strip.downcase
        if by_id = registry.list.find { |pr| registry.id_of(pr).try(&.downcase) == q }
          return by_id
        end
        begin
          registry.create(name)
        rescue ex : Gori::Error
          abort "gori run capture: #{ex.message} (#{CLI::Output.term_safe(name).inspect})"
        rescue ex : File::Error
          failed_abort("gori run capture: could not create project #{CLI::Output.term_safe(name).inspect}: #{ex.message}")
        end
      end

      # A pin stands in for `--project` on capture too (#1387): the existing project a pin names
      # (by name, slug or id), or — for a GORI_PROJECT naming none — the NAME to create, the way
      # `--project` creates a capture target. A `project switch` pin naming none is refused, like
      # on every other command. nil: no pin, so the `default` project, as before.
      private def self.capture_default(registry : ProjectRegistry) : Project | String?
        if env = ENV[DEFAULT_PROJECT_ENV]?.try(&.strip)
          abort "gori run capture: #{DEFAULT_PROJECT_ENV} is set but empty — unset it, or name a project" if env.empty?
          begin
            return registry.find(env) || env
          rescue ex : ProjectRegistry::Ambiguous
            abort "gori run capture: #{DEFAULT_PROJECT_ENV}: #{ex.message}"
          end
        end
        return nil unless pin = read_default_pin
        case chosen = default_project(registry, nil, pin)
        in Tuple  then chosen[0]
        in String then abort "gori run capture: #{chosen}"
        in Nil    then nil
        end
      end

      # Read an operator-named input file, reporting a clean CLI error instead of a
      # backtrace. `File.exists? && !File.directory?` is NOT enough on its own: it passes
      # for a file that exists but cannot be opened (mode 000, an unreadable parent, a
      # foreign-owned path), and it is a TOCTOU window besides — the path can be deleted
      # between the check and the read. `File.read` then raises `File::AccessDeniedError` /
      # `File::NotFoundError`, and `File::Error < IO::Error` is re-raised by `CLI.run` (which
      # absorbs only EPIPE of that class), so it escapes as a backtrace.
      # `run/rewriter.cr`'s `read_stub_response` reads through here for the same guard, rather
      # than keeping the copy it was once credited with and never had: `File.read` on a
      # DIRECTORY raises a bare `IO::Error` from `read(2)` (the `open(2)` succeeds), which a
      # `File::Error` rescue does not catch — so `--response-file=/tmp` reached the operator
      # as a twelve-frame backtrace. The rescue below is `IO::Error` for that reason: it is
      # `File::Error`'s parent, so it still catches everything the narrower one did, plus the
      # errnos that surface only once a byte is asked for.
      #
      # `stdin:` is opt-in rather than the default so this stays a pure robustness change:
      # only the callers that already spelled `-` as stdin keep that meaning, and the flags
      # that used to reject `-` as an unreadable path go on rejecting it.
      #
      # A PATH can name a terminal too — `--request-file /dev/stdin`, `--notes-file /dev/tty`,
      # `/dev/fd/0` — and that road hangs and echoes exactly as `-` does, so the open below is
      # checked with the same guard. It costs no extra open: `File.read` is this open and this
      # `gets_to_end`, so a FIFO blocks where it always blocked and a regular file is
      # unchanged.
      #
      # `noun` names what is being read and `flag` the option the operator typed, so the
      # refusal says "the identity set" and `--identities=-` rather than "the input" and a
      # placeholder. Both have defaults because nine of the eleven callers name a plain file
      # path, where only the terminal sentence can ever use them.
      private def self.read_input_file(path : String, what : String, *, stdin : Bool = false,
                                       noun : String = "input", flag : String? = nil) : String
        if stdin && path == "-"
          return read_stdin_text(STDIN, what, noun, stdin_pipe_hint(what, flag: flag || "-"))
        end
        usage_abort("#{what}: not a readable file: #{path}") if File.directory?(path)
        File.open(path) do |f|
          if err = stdin_terminal_error(f, what: what, noun: noun,
               hint: "#{path} names this terminal. Pass the path of a real file, or pipe the #{noun} in.")
            usage_abort(err)
          end
          f.gets_to_end
        end
      rescue ex : IO::Error
        usage_abort("#{what}: cannot read '#{path}': #{ex.message}")
      end

      # The bytes an operator piped in for an EXPLICIT `--…-stdin` flag, verbatim. Byte-for-byte
      # what `read_input_file` returns for the same content in a file — `IO#gets_to_end` and
      # `File.read` are both an `IO.copy` into a `String::Builder`, so CRLF stays CRLF and text
      # that is not valid UTF-8 (a latin-1 note, a captured body pasted into evidence) arrives
      # as its own octets rather than as U+FFFD. That is P7 besides: these are operator bytes,
      # and gori does not sanitize them.
      #
      # A TERMINAL is refused first (see `stdin_terminal_error`), so the read below is always
      # a pipe, a redirect or a file — the three spellings that do not echo and do end.
      #
      # The rescue is the point of routing through here rather than a bare `io.gets_to_end`.
      # `CLI.run` re-raises any non-EPIPE `IO::Error` and otherwise rescues only
      # `Gori::Error`, so an unreadable stdin — fd 0 closed by a cron/systemd unit, or a
      # `Process.run` with no stdin pipe — reached the operator as a Crystal backtrace. Same
      # guard, and same reason for it, as `read_input_file`'s `File::Error` rescue.
      #
      # `noun` names what is being read in both sentences, so each caller's refusal reads like
      # the flag the operator typed ("the request", "the notes").
      private def self.read_stdin_text(io : IO, what : String, noun : String, hint : String) : String
        if err = stdin_terminal_error(io, what: what, noun: noun, hint: hint)
          usage_abort err
        end
        io.gets_to_end
      rescue ex : IO::Error
        usage_abort "#{what}: cannot read the #{noun} from stdin: #{ex.message}"
      end

      # A secret a `--…-stdin` flag reads instead of argv, where it would sit in the process
      # listing and the shell history (`project network set upstream_auth --password-stdin`,
      # `project env set --value-stdin`): the pipe's bytes minus ONE trailing line ending —
      # `echo "$PASS" |` appends one the operator never typed, and a secret that silently gained
      # a newline fails authentication with nothing pointing at why. Only one: a second is data.
      def self.read_stdin_secret(io : IO, what : String, noun : String, flag : String) : String
        read_stdin_text(io, what, noun, stdin_pipe_hint(what, flag: flag)).chomp
      end

      # The IMPLICIT stdin road's read: no terminal guard — a terminal there means "no source
      # was given", and each caller already answers that with its own usage line — but the
      # same `IO::Error` rescue the explicit doors get. `CLI.run` re-raises any non-EPIPE
      # `IO::Error` and otherwise rescues only `Gori::Error`, so fd 0 closed by a cron or
      # systemd unit (`gori run notes create 0<&-`) reached the operator as a Crystal
      # backtrace on all seven of these while the five flag doors printed a sentence.
      #
      # `noun` names what was being read, so the refusal reads like the command that spoke.
      #
      # Nobody asked for stdin by name here, so a pipe that stays open (a script, an agent's
      # shell) looked like a hung command: after `STDIN_NOTICE_AFTER` it says what it waits for.
      def self.read_stdin_fallback(io : IO, what : String, noun : String, *, err : IO = STDERR,
                                   notice_after : Time::Span = STDIN_NOTICE_AFTER) : String
        waiting = true
        spawn(name: "gori-stdin-notice") do
          sleep notice_after
          listing_notice("#{what}: waiting for the #{noun} on stdin, and stdin has not ended yet", err) if waiting
        end
        io.gets_to_end
      rescue ex : IO::Error
        usage_abort "#{what}: cannot read the #{noun} from stdin: #{ex.message}"
      ensure
        waiting = false
      end

      STDIN_NOTICE_AFTER = 1.second

      # `--target` says where a request goes; what it asks for is the request line's. A path in
      # it was dropped in silence, so `--target https://h/api/login` tested whatever path the
      # request already had. nil when there is no path, or it is the one the request sends.
      def self.target_path_note(target : String?, request : String?) : String?
        return nil unless target
        dropped = after_authority(target.strip)
        return nil if dropped.empty? || dropped == "/"
        # Read the way the send does: past leading blank lines, and an absolute-form target by its
        # path. One that is only the request's own path without the query is no surprise either.
        line = request.try(&.each_line.find { |l| !l.blank? })
        asked = line.try(&.split[1]?).try { |t| after_authority(t) }
        return nil if asked && (dropped == asked || dropped == asked.partition('?')[0])
        "--target sets only the origin: #{CLI::Output.term_line(dropped)} in it is not used, " \
        "and the request keeps its own path"
      end

      # What follows `scheme://host:port`, "" when nothing does. An origin-form target is all path.
      # Scrubbed: the bytes are the operator's, and a regex raises on ones that are not UTF-8.
      private def self.after_authority(target : String) : String
        rest = target.scrub
        return rest if rest.starts_with?('/')
        rest = rest.sub(%r{\A[^/?#]+://}, "")
        rest.index(/[\/?#]/).try { |at| rest[at..] } || ""
      end

      def self.warn_target_path(cmd : String, target : String?, request : String?) : Nil
        target_path_note(target, request).try { |note| listing_notice("#{cmd}: #{note}") }
      end

      # nil when `io` is the pipe/redirect an explicit stdin flag (or a `-` path) asks for;
      # the sentence to `abort` with when it is a TERMINAL instead. Public so a spec can pin
      # both arms — the `abort` above cannot be driven in-process.
      #
      # This REVERSES the rule `--request-stdin` shipped with (#1001): "a flag NAMED by the
      # operator makes blocking until EOF the answer to what they asked for", a `^D` notice,
      # and then the read. A terminal is not a quiet pipe with a human on the other end
      # (#1034), and all three of its differences bite exactly this door:
      #
      #  * The line discipline ECHOES every byte back. The whole raw request — `Cookie`,
      #    `Authorization`, a PII body — lands in the scrollback, and under a PTY-driven
      #    harness in the captured transcript. That is the leak the flag EXISTS to close: it
      #    keeps those same bytes out of the process listing and the shell history.
      #  * `^D` is not EOF. In canonical mode it FLUSHES the pending line, so a request with
      #    no trailing newline takes two — one to deliver the last line, one on the now-empty
      #    line to end the read — and a driver that sends one waits forever.
      #  * `MAX_CANON` caps a line at 1024/4096 bytes, so a long header or a single-line body
      #    is truncated by the terminal before gori is handed an octet.
      #
      # Driving termios is not out of reach — `Termisu::Termios` already puts the operator's
      # pane in raw mode, and its `Terminal::Mode.password` clears ECHO — but it fixes only
      # the FIRST bullet. Canonical mode still flushes on `^D` and still truncates at
      # `MAX_CANON`, and raw mode removes keyboard EOF altogether, so there is no termios
      # setting under which a terminal delivers a byte-exact multi-line request and then ends.
      # A door that cannot be made to work is refused rather than half-built (P0), with the
      # safe spellings named. Nothing a script does changes: a pipe and a `< file` redirect
      # are both non-tty file descriptors and still read byte-for-byte.
      #
      # The refusal is only as good as its `abort`, so this returns the sentence and the
      # CALLER ends the command: `read_stdin_text` is the one door, and `gets_to_end` is
      # unreachable past it.
      #
      # The IMPLICIT stdin roads (`fuzz_source`/`mine_source`/`sequence_source`, `decoder`,
      # `jwt`, `cookie`, `notes`) keep their own `unless STDIN.tty?` guard: theirs is a
      # fallback rather than a flag, and a terminal there means "no source was given", not
      # "the operator asked for this one".
      def self.stdin_terminal_error(io : IO, *, what : String, noun : String,
                                    hint : String) : String?
        return nil unless io.is_a?(IO::FileDescriptor) && io.tty?
        "#{what}: refusing to read the #{noun} from a terminal — a terminal echoes it back " \
        "into the scrollback (a captured PTY transcript with it), and ^D after a partial " \
        "line flushes instead of ending the read. #{hint}"
      end

      # The "and here is the spelling that works" half of that refusal. Every door offers the
      # pipe and the `< FILE` redirect; `file_flag` is the third road, for a flag that has a
      # file-reading sibling. A `-` door passes none — there the path the `-` stands in for IS
      # the alternative — and that is the only difference between the two shapes, so one
      # builder writes both: a refusal that names two of three roads teaches the operator that
      # the third is unsupported.
      #
      # `flag` is NAMED inside both examples rather than left under the `…`. An operator who
      # follows `producer | gori run authorize …` verbatim drops `--identities=-`, and
      # `gori run authorize` without it is not the same command — it replays live traffic
      # against the project's SAVED identity set and reports success; `gori run sequence`
      # without `--tokens -` falls through to the implicit stdin road, where the same bytes
      # become a request template that is then SENT. A hint for a refusal must not be
      # followable into a different command, least of all one that dials a target.
      def self.stdin_pipe_hint(what : String, *, flag : String, file_flag : String? = nil,
                               producer : String = "producer") : String
        tail = file_flag ? "or pass #{file_flag}=FILE." : "or pass the file's path instead of `-`."
        "Pipe it in (`#{producer} | #{what} … #{flag}`), redirect a file " \
        "(`#{what} … #{flag} < FILE`), #{tail}"
      end

      # Opening a non-SQLite file (or a path we can't read) raises deep in the driver;
      # turn that into a clean CLI error instead of an unhandled backtrace.
      # `read_only` for commands that never persist (compare, issues list, a scope load for
      # Outbound). Every CLI store skips idle indexing: the process is short-lived, and an idle
      # indexer next to a capturing TUI is the #752 condition.
      # `long_running` for a subcommand that keeps this handle open across a crawl, a sweep or
      # a stream and writes through it as it goes — see `CLI_BUSY_TIMEOUT_MS` for which.
      private def self.open_store(project : Project, *, read_only : Bool = false,
                                  abort_on_failure : Bool = true,
                                  long_running : Bool = false) : Store
        busy_ms, checkout_s = store_budget(long_running)
        store = Store.open(project.db_path,
          retention_flows: read_only ? Store::RETENTION_UNLIMITED : Settings.retention_flows,
          read_only: read_only,
          background_index: false,
          busy_timeout_ms: busy_ms,
          checkout_timeout_seconds: checkout_s)
        begin
          hydrate_cli_store(store, project, busy_ms)
        rescue ex
          # A failure AFTER the open used to leave this Store alive — its open-lock flock held
          # and its writer fiber parked — while the rescue below decided what to say. Harmless
          # only while every caller exits moments later; `abort_on_failure: false` callers
          # (the post-send writes) carry on, so the handle they never received is closed here.
          store.close
          raise ex
        end
        store
      rescue ex : DB::Error | SQLite3::Exception
        raise ex unless abort_on_failure
        message = open_failure_message(ex, project, read_only)
        refuse message, (open_failure_json(ex, message.lchop("gori run: "), read_only) if json_stdout?)
      rescue ex : Gori::Error
        raise ex unless abort_on_failure
        # Not a database, or one a newer gori wrote.
        abort "gori: #{ex.message.presence || ex.class}", "open_failed", "NO_PROJECT"
      end

      # Whether this process has already checked (and, if over, said) its project's retention cap.
      @@said_over_retention = false

      # Where that notice goes: STDERR, never a `--json` stdout; a spec swaps in an `IO::Memory`,
      # as it does for `default_project_io`.
      class_property over_retention_io : IO? = STDERR

      # A writable open of a project over `retention.max_flows` sweeps the oldest flows once
      # THIS process has added `Store::PRUNE_INTERVAL` of them, which only gori.log recorded.
      # So it is said by the commands that can add that many in one run: `import`, `discover`
      # (at its first stored batch) and `fuzz --record-history`, not by every writable open — a
      # `send` loop, `notes create` or a read that opens writable would warn of a deletion that
      # never comes. Said once per process, in `gori run capture`'s words
      # (`App.over_retention_line`), since one command can open its project more than once.
      private def self.say_over_retention(store : Store) : Nil
        return if @@said_over_retention
        # Set before the count, so a caller per batch (`flush_discover`) pays one `COUNT(*)`.
        @@said_over_retention = true
        return unless (n = store.flows_over_retention) > 0
        @@over_retention_io.try &.puts("gori run: #{App.over_retention_line(n, Settings.retention_flows, capture: false)}")
      end

      # `open_store`, yield, close — the shape nearly every command wants. Returns the block's
      # value. A `return` in the block still closes the store; an `abort` does not (`exit` skips
      # `ensure`), which is what `abort_closing` is for.
      private def self.with_store(project : Project, *, read_only : Bool = false,
                                  long_running : Bool = false, &)
        store = open_store(project, read_only: read_only, long_running: long_running)
        begin
          yield store
        ensure
          store.close
        end
      end

      # Everything a `gori run` store needs loaded into this process before a command reads a
      # token, a rule or a slot out of it. Split from `open_store` so a raise in here closes the
      # store it was hydrating (see the caller).
      private def self.hydrate_cli_store(store : Store, project : Project, busy_ms : Int32) : Nil
        # THE token-grammar reconcile, before anything reads a token out of this store (#env.syntax).
        # `read_only` does not exempt a command: the handle above may be read-only, but the
        # re-spelling writes through its own connection, and `gori run repeater list` is exactly as
        # good a moment to bring a project's stored tokens into this install's grammar as a TUI open
        # is — the alternative is a headless run that reads them under the wrong grammar forever.
        # Reported HERE (STDERR, one line per project) rather than carried: every `gori run`
        # subcommand funnels through this method, so a caller that forgot to report would be silent.
        report_env_syntax_migration(EnvMigration.reconcile(store, project.db_path, project.name,
          busy_timeout_ms: busy_ms))
        # The project's pinned upstream / dial timeouts / capture cap (#538). `bind: false`:
        # not one command routed through here LISTENS — `gori run capture` is the only
        # subcommand that binds and it opens its project through `Session.open` instead — so
        # the two bind keys are deliberately left out and the outbound/capture keys apply. Without this,
        # a project pinned to a jump host was dialled DIRECT by every `gori run` active
        # command, and an imported/replayed body was capped at the global limit.
        Settings.load_project_network(store, bind: false)
        # …and this project's gRPC schema, so `gori run history show --format json` names
        # the fields of a captured gRPC body exactly as the TUI pane does (#823).
        Protobuf::Schemas.load_project(store)
        Env.load_project(store)
        # The project's extract rules become `Env`'s send-time layer here too (#501) — with
        # NO values, because a binding lives in the memory of the gori that observed it and
        # nothing writes one to disk. That is not a gap to paper over: it is what makes a
        # headless send refuse with "unbound session binding $SESSION" instead of the much
        # less useful "unresolved env $SESSION" that an undeclared name would earn. One
        # syntax, one rule, and a refusal that names its gate on every surface.
        # …and the project's SESSION SLOTS alongside them, so a headless send resolves `$NAME`
        # out of the same table structure the TUI does. No slot is ACTIVE here (the pointer is
        # per-process and starts nil — see `SessionSlots`), so `gori run` behaves exactly as it
        # did: unscoped rules, global table, no overlay.
        Env.layer = Bindings.load(store, SessionSlots.load(store))
        layer = Env.layer.as(Bindings)
        # …and the slots' REFRESH runner beside it (#1233), so a `--slot NAME` send whose slot
        # carries a `refresh_before` policy re-authenticates before it goes out — in THIS
        # process's table, which is the only one a `gori run` has. Gated as the CLI gates:
        # `Outbound.cli` over the project's scope, never a send's own `--allow-unscoped`.
        previous = Gori::SessionRefresh.hook.as?(Gori::SessionRefresh::Runner)
        origin = project.db_path
        # A READ-ONLY open (a scope snapshot, `project_outbound`) records through the writable
        # handle an earlier open of the SAME project still holds — `gori run authorize` opens
        # one and then the other, and its refreshes would otherwise be recorded nowhere.
        records = previous.try { |p| p.origin == origin ? p.record_target : nil } if store.read_only?
        runner = Gori::SessionRefresh::Runner.new(store, layer,
          -> { Gori::Outbound.cli(Gori::Scope.load(store), false) },
          verify: @@refresh_verify, records: records, origin: origin).install
        # A refresh that ran on an earlier READ-ONLY open owes History rows and an event; this
        # open writes them if it can, or carries them to the runner it just installed.
        previous.try &.hand_over(store, origin, runner)
        previous.try &.pass_outcomes(runner)
        warn_unwritten_refresh_records
        # …and re-select whatever `--slot` chose, because THIS line just replaced the registry
        # holding the pointer. See `reapply_active_slot`.
        reapply_active_slot
      end

      # `abort` for a refusal raised while `store` is open. `abort` calls `exit`, which skips the
      # caller's `ensure store.close`, so the store is closed HERE — its writer fiber stopped and
      # its open-lock released — before the process goes. nil for a path that opened no project.
      private def self.abort_closing(store : Store?, message : String, kind : String = "invalid_argument",
                                     code : String = "INVALID_ARGUMENT", retryable : Bool = false) : NoReturn
        store.try &.close
        abort message, kind, code, retryable
      end

      # The refusal for an id (or name) a single-document reader could not find. Under `--format
      # json`/`jsonl` stdout also gets the failed-call object `send` prints for a scope block
      # (`failure_json`), coded as MCP codes it (`NOT_FOUND`), so a script reading stdout gets an
      # object instead of nothing. The human line stays on STDERR and the exit stays 1; text
      # mode prints exactly what it always did.
      # A caller with no `format` in reach leaves it to `json_stdout?`, which `format_flag` keeps.
      def self.not_found_abort(prefix : String, reason : String, format : Symbol = (json_stdout? ? :json : :text),
                               store : Store? = nil) : NoReturn
        store.try &.close
        json = format.in?(:json, :jsonl) || json_stdout?
        refuse "#{prefix}: #{reason}", (failure_json(reason, "not_found", "NOT_FOUND") if json)
      end

      # The refusal for a write that would duplicate an existing row (a scope rule's triple, a
      # host override's host). Coded as MCP codes the same refusal (`INVALID_ARGUMENT`, never
      # retryable — it is deterministic), and carrying the row that is already there as
      # `existing_id`, so a script that meant "make sure this exists" can go on with it.
      def self.duplicate_abort(prefix : String, reason : String, existing_id : Int64, format : Symbol,
                               store : Store? = nil) : NoReturn
        store.try &.close
        json = format.in?(:json, :jsonl) || json_stdout?
        refuse "#{prefix}: #{reason}", (failure_json(reason, "duplicate", "INVALID_ARGUMENT", existing_id: existing_id) if json)
      end

      # The refusal for a write that did not commit: a peer gori holds the project's writer slot,
      # or the file (the project's, or settings.json for a global row) is not writable. Coded as
      # MCP codes both (`PROJECT_BUSY`, retryable — see `Tools#busy`). It reads `json_stdout?`
      # instead of taking a `format`, so the command that prints no JSON never prints this one.
      def self.busy_abort(prefix : String, reason : String, store : Store? = nil) : NoReturn
        store.try &.close
        refuse "#{prefix}: #{reason}", (failure_json(reason, "busy", "PROJECT_BUSY", retryable: true) if json_stdout?)
      end

      # `open_store`'s refusal as the failed-call object. A peer's lock clears by itself, so it
      # is the retryable `PROJECT_BUSY`; a file that is not a database, or cannot be written, is
      # what MCP starts unbound over and answers `NO_PROJECT` for.
      def self.open_failure_json(ex : Exception, message : String, read_only : Bool) : String
        if lock_failure_hint(ex.message.to_s, read_only)
          failure_json(message, "busy", "PROJECT_BUSY", retryable: true)
        else
          failure_json(message, "open_failed", "NO_PROJECT")
        end
      end

      # `delete --format json` for a command that takes several ids (always `ids`, also for
      # one, so the command has one shape) and for one that empties a table (`count`).
      def self.deleted_json(ids : Array(Int64)) : String
        {ok: true, deleted: true, ids: ids}.to_json
      end

      def self.deleted_count_json(count : Int64) : String
        {ok: true, deleted: true, count: count}.to_json
      end

      # The `{ok: true, …}` object a `delete --format json` prints: what went, under the key the
      # command named it by (`id`, or `name`/`key` for a named row) — MCP's delete tools'
      # `{id, deleted: true}`, with `failure_json`'s `ok` so one field tells the two apart.
      def self.delete_format_help(key : String = "id") : String
        %(Output: text (default) | json — {"ok":true,"deleted":true,"#{key}":…}, or the NOT_FOUND failure object)
      end

      def self.deleted_json(key : String, value : Int64 | String, *, project_id : String? = nil) : String
        JSON.build do |j|
          j.object do
            j.field "ok", true
            j.field "deleted", true
            j.field key, value
            j.field "project_id", project_id if project_id
          end
        end
      end

      # The `{ok: false, …}` object a failed `--format json` call prints on stdout: the sentence,
      # the coarse kind, the MCP error code and whether a retry may succeed. `delivered` only for
      # a send, where whether bytes left matters; `existing_id` only for a refused duplicate.
      def self.failure_json(reason : String, kind : String, code : String, retryable : Bool = false,
                            delivered : Bool? = nil, existing_id : Int64? = nil) : String
        JSON.build do |j|
          j.object do
            j.field "ok", false
            j.field "error", reason.scrub
            j.field "error_kind", kind
            j.field "error_code", code
            j.field "retryable", retryable
            j.field("delivered", delivered) unless delivered.nil?
            j.field("existing_id", existing_id) if existing_id
          end
        end
      end

      # The one sentence for a project that could not be opened: SQLite's own words (or the
      # non-database fallback) plus `open_failure_hint`'s reason. Public so a caller that
      # survives the failure (`persist_repeater_response`, which must not abort a completed
      # send) reports the SAME accurate reason `open_store`'s abort would have — a read-only
      # file, a non-writable WAL directory, a peer's lock — instead of collapsing every one of
      # them into "busy or unwritable".
      def self.open_failure_message(ex : Exception, project : Project, read_only : Bool = false) : String
        "gori run: cannot open database #{project.db_path}: " \
        "#{ex.message.presence || "not a valid SQLite database (or unreadable)"}" \
        "#{open_failure_hint(ex, project.db_path, read_only)}"
      end

      # The open-time re-spelling, said out loud. STDERR, never STDOUT: `gori run … --format json`
      # is piped into other programs, and a migration notice inside the JSON would break every one
      # of them. One line per project, plus one for the GLOBAL rewrite rules when this process's
      # settings load re-spelled those too — drained here because a `gori run` is the commonest
      # first thing a bare-era install does after an upgrade.
      #
      # `io` is injectable for the same reason every other notice in this file has one: the
      # alternative is a spec that can only assert the report by reading the terminal.
      def self.report_env_syntax_migration(report : EnvMigration::StoreReport?,
                                           io : IO? = STDERR) : Nil
        lines = report.try(&.notices) || [] of String
        Settings.take_env_syntax_global_migration.try { |g| lines << g.line }
        return if lines.empty?
        lines.each { |line| io.try &.puts CLI::Output.term_safe(line) }
      end

      # What to add after SQLite's own sentence, for the two failures that are NOT what the
      # wrapper implies. Everything else keeps the wording it had, which is where a genuinely
      # unreadable or non-SQLite file still lands.
      #
      # A LOCKED project. A write subcommand opens for write and `Store.open` migrates, so a
      # peer holding the write lock (a TUI, a `gori run capture`, an MCP server) fails the open
      # after the configured SQLite busy timeout with the bare words "database is locked" — printed under
      # "cannot open database <path>", which reads as a broken FILE. It is the opposite: the
      # file is fine and the condition clears by itself. Matched on the message, not
      # `SQLite3::Exception#code`, because this rescue also catches the `DB::Error` crystal-db
      # wraps some driver failures in, which carries the text but no code. The strings are
      # SQLite's own C-library constants, not locale-dependent.
      #
      # A READ-ONLY project, which cannot be recognised from the message at all: crystal-sqlite3
      # rescues everything `sqlite3_open_v2` + the pragmas raise and re-raises a bare
      # `DB::ConnectionRefused` — no message, NO cause (lib/sqlite3 connection.cr). So the
      # commonest write failure of all reaches here indistinguishable from a corrupt file, and
      # got told it was one: "not a valid SQLite database (or unreadable)" about a database that
      # is perfectly valid and that the very same operator can still READ. Since the driver
      # destroyed the reason, ask the filesystem for it — but only once the open has ALREADY
      # failed, never as a pre-flight gate, so nothing that works today starts being refused by
      # a `File::Info.writable?` that disagrees with the kernel (ACLs, a foreign mount).
      #
      # `read_only` opens are excluded because for them a non-writable file is not a fault.
      # Public for the reason `two_targets_error` is: its only caller ends in `abort`.
      def self.open_failure_hint(ex : Exception, db_path : String? = nil,
                                 read_only : Bool = false) : String
        msg = ex.message.to_s
        # `read_only` gates BOTH message branches, not just the filesystem tail below. A
        # read-only open can still surface either string — `Store.open` runs its pragmas before
        # `apply_query_only` — and both sentences were wrong for it: "read it with a read-only
        # subcommand" is what the operator just did, and "this subcommand writes" is false.
        if hint = lock_failure_hint(msg, read_only)
          return hint
        end
        if !read_only && (msg.includes?("readonly") || msg.includes?("read-only"))
          return " — this subcommand writes, and the file (or its directory) is not writable."
        end
        path = db_path
        return "" unless path && File.exists?(path)
        # The DIRECTORY, not just the file: a WAL database keeps `-wal` and `-shm` BESIDE it,
        # so SQLite has to create them there — which is why a read-only directory defeats even
        # a `read_only: true` open, while a read-only FILE in a writable directory reads fine.
        # Both were verified on the binary. That asymmetry is the whole reason the two branches
        # below ask different questions.
        dir_writable = File::Info.writable?(File.dirname(path))
        if read_only
          return "" if dir_writable
          return " — the DIRECTORY holding it is not writable, and SQLite's WAL mode must create" \
                 " `-shm`/`-wal` beside the file even to READ it. Copy the project somewhere writable."
        end
        return "" if dir_writable && File::Info.writable?(path)
        " — this subcommand writes, and the file (or its directory) is not writable."
      end

      # "This project", never a name. The sentence hangs off "cannot open database <path>", so
      # the target is already on the line — and the only name available here is
      # `Project#name`, which for a `--db PATH` target `resolve_read_project` synthesises from
      # the path's PARENT DIRECTORY. `gori run notes create --db /tmp/claude-501/mycap.db` was
      # told `project "claude-501" is locked`, and there is no such project.
      #
      # The advice names the workaround the operator can actually take: a read-only
      # subcommand does not need the writer slot, so `history`, `notes` (list), `repeater
      # list` and friends work against the very project a TUI is capturing into. "Close the
      # other instance" is what they already knew.
      private def self.lock_failure_hint(msg : String, read_only : Bool) : String?
        if msg.includes?("is locked")
          return " — this project is locked by another gori (a TUI, a capture, or an MCP server)." \
                 " Nothing is wrong with the file; retry." if read_only
          return " — this project is locked by another gori (a TUI, a capture, or an MCP server)." \
                 " Nothing is wrong with the file: retry, read it with a read-only subcommand, or close the other instance."
        end
        return " — this project's connections are all busy in another gori instance (a TUI, a capture, or an MCP server):" \
               " retry, read it with a read-only subcommand, or close the other instance." \
                if msg.includes?("Could not check out a connection")
        nil
      end

      # Would the search index speed this QL string up? Shape-only: no store, so it is safe to
      # call before `open_store` and decide whether to open for writing (see `Store#index_for`).
      private def self.query_uses_index?(query : String?) : Bool
        return false unless q = query
        return false if q.strip.empty?
        QL.parse(q, scope: QL::SCOPE_SHAPE_ONLY).uses_index?
      rescue
        false
      end

      # Project host overrides for a CLI direct-dial command (fuzz/mine/sequence), loaded when
      # a project is in play — a flow-id reads from one, or --project/--db names one. Returns
      # nil for --request/stdin with no project (nothing to load; global Settings overrides
      # still apply inside Upstream.dial). Snapshots into memory, so the store can close.
      private def self.cli_host_overrides(project_name : String?, db_path : String?, flow_id : Int64?,
                                          repeater_id : Int64? = nil) : Gori::HostOverrides?
        return nil unless flow_id || repeater_id || project_named?(project_name, db_path)
        with_store(resolve_read_project(project_name, db_path), read_only: true) do |store|
          Gori::HostOverrides.load(store)
        end
      rescue
        nil
      end

      # The `Gori::Outbound` decision for a CLI direct-dial command (fuzz/mine/sequence/
      # repeater) — the one seam every active send on every surface passes through, and the
      # gate whose absence once let those tools fire at any host regardless of scope/Sandbox.
      # Loaded on the same trigger as cli_host_overrides (a project is in play).
      #
      # The read connection is handed to the Outbound rather than closed, so the rules keep
      # RELOADING for the length of the run: a mid-run EXCLUDE or Sandbox toggle (from the
      # TUI, or another `gori run project scope add`) stops an in-flight sweep, which the
      # previous start-time snapshot could never do. The caller releases it with
      # `outbound.close` once the command is done.
      #
      # With no project at all (--request/stdin), the result is an explicit
      # Unscoped(NoProject): permissive exactly as before, but a NAMED state instead of the
      # `scope ? ScopedBackend.new(sender, scope) : sender` nil that silently skipped the
      # gate entirely. A scope that fails to load must NOT fail OPEN (unlike overrides'
      # rescue-to-nil): a raise here becomes a clean fail-CLOSED abort — never a raw
      # backtrace, never a silently-unscoped run. (open_store already aborts on a bad DB.)
      private def self.optional_project_outbound(project_name : String?, db_path : String?, flow_id : Int64?,
                                                 allow_unscoped : Bool, repeater_id : Int64? = nil) : Gori::Outbound
        # ONLY fuzz/mine/sequence can genuinely run project-less (--request/stdin). Every
        # other caller reads its subject (a repeater session, a flow) out of a project and
        # must use project_outbound, or an omitted --project would silently drop the gate.
        # `repeater_id` is such a subject too (`fuzz --repeater`), so it forces the scoped path.
        return project_outbound(project_name, db_path, allow_unscoped) if flow_id || repeater_id || project_named?(project_name, db_path)
        # Standalone run: no project context at all, the same condition on which
        # cli_host_overrides skips loading overrides. `resolve_read_project` WOULD still
        # resolve a default project here, so this is the one `gori run` active path where the
        # active project's Sandbox and exclude rules do not apply. Say so on STDERR rather
        # than letting an ungated run look gated — binding a standalone run to the ambient
        # project instead is a product call, tracked as a follow-up on #354.
        STDERR.puts "gori run: no project in play (--request/stdin without --project/--db or $#{DEFAULT_PROJECT_ENV}) — sending UNSCOPED; " \
                    "the active project's scope and Sandbox rules do NOT apply to this run"
        Gori::Outbound.cli(nil, allow_unscoped)
      end

      # The Outbound for a command that ALWAYS has a project in play — `gori run repeater`
      # resolves the most-recently-active project when --project/--db are omitted, so the
      # scope must be loaded from it either way (that default is exactly the case where
      # short-circuiting on "no --project given" would drop Sandbox containment).
      private def self.project_outbound(project_name : String?, db_path : String?,
                                        allow_unscoped : Bool) : Gori::Outbound
        project_outbound(resolve_read_project(project_name, db_path), allow_unscoped)
      end

      # The same gate over a project the caller already resolved, so a command that pins its
      # project once checks scope against THAT project and not a re-resolved most-recent one.
      private def self.project_outbound(project : Project, allow_unscoped : Bool) : Gori::Outbound
        store = open_store(project, read_only: true)
        scope = begin
          Gori::Scope.load(store)
        rescue ex
          failed_abort("gori run: could not load project scope (refusing to send unscoped): #{ex.message}", store)
        end
        # Every caller takes --allow-unscoped, so a refusal worded by the Outbound itself (gRPC
        # reflection, a retest step) names it as the remedy, as `guard_outbound` does.
        outbound = Gori::Outbound.cli(scope, allow_unscoped, owns_store: store)
        outbound.waiver = "--allow-unscoped"
        outbound
      end

      # Up-front (Layer-1) scope gate for the CLI direct-dial tools, with the policy owned
      # by the seam: an unconfigured project stays permissive, a configured one refuses an
      # out-of-scope target unless --allow-unscoped. This is only the soft include boundary;
      # Sandbox mode + explicit exclude rules are still enforced per-request by
      # `Fuzz::Sender`/`Repeater::Sender` regardless of --allow-unscoped. `send` marks a
      # hand-authored send, whose remedy may name the waiver for an exclude (#1694).
      private def self.guard_outbound(outbound : Gori::Outbound, scheme : String, host : String,
                                      target : String, port : Int32, cmd : String, send : Bool = false) : Nil
        verdict = outbound.check_request(scheme, host, target, port)
        return unless verdict.blocked?
        passes = send && outbound.send_passes_exclude?
        outbound.close
        scope_abort(cmd, "#{host} is out of the project scope — " \
                         "#{Gori::Outbound.remedy(verdict, "--allow-unscoped", waiver_passes_exclude: passes)}")
      end

      # ── the active session slot, headless ────────────────────────────────────────────
      #
      # `--slot NAME` is `gori run`'s activate. The TUI picks a slot once and every later send
      # goes out as it; the MCP server does the same across tool calls. A `gori run` process
      # sends and exits, so there is nothing for a persisted pointer to span — and persisting
      # one would be actively wrong (`SessionSlots`: a restored pointer resolves an empty
      # binding table, which is a 401 with no visible cause). The flag carries the same
      # intent at the only scope this surface has.
      #
      # Applied to `Env.layer`'s registry, which is the SAME object `Env.overlay_slot` and
      # `Env.expand_bindings` read — so naming a slot here changes both halves at once (the
      # header overlay AND which table `$NAME` resolves out of) instead of one of them.

      # The refusal for `--slot` with no project in play, which is a different fact from a
      # mistyped name and used to be indistinguishable from one. Mirrors
      # `BIND_FROM_NO_PROJECT`, for the same reason and on the same code path.
      SLOT_NO_PROJECT = "--slot: no project is in play (--request/stdin without --project/--db or $#{DEFAULT_PROJECT_ENV}), " \
                        "so no session slots are loaded — name the project with --project NAME " \
                        "(or --db PATH)"

      # The slot `--slot NAME` selected, remembered for the whole process.
      #
      # It has to be remembered rather than merely applied once, because `open_store`
      # REPLACES `Env.layer` — and with it the slot registry — every time it is called, and a
      # command opens its project more than once: the flow read, the host-override snapshot,
      # and `project_outbound`'s own long-lived connection are three separate opens. A
      # one-shot activation therefore survived only until the next one, which is how
      # `--slot admin` could announce itself and then put no overlay on the wire at all.
      # `open_store` re-applies this, so the selection is independent of how many times a
      # command opens the project and in what order.
      @@active_slot : String? = nil

      # Select the send context for THIS process. Must run after the project is open
      # (`open_store` installs `Env.layer`) and BEFORE anything sends — including
      # `--bind-from`, whose replay fills the tables the rest of the run resolves against.
      private def self.activate_slot(name : String?, cmd : String) : Nil
        return unless name
        slots = Env.layer.as?(Gori::Bindings).try(&.slots)
        abort "#{cmd}: #{SLOT_NO_PROJECT}" if slots.nil?
        unless slots.activate(name)
          known = slots.names
          have = known.empty? ? "this project has no session slots saved" : "it has #{known.join(", ")}"
          not_found_abort(cmd, "--slot: no session slot named #{name.inspect} — #{have}. " \
                               "List them with `gori run session list`")
        end
        @@active_slot = name
        # Said on STDERR, always: which identity a sweep went out as is the single fact that
        # decides how to read its results, and an overlay is invisible in the output otherwise.
        slot = slots.active
        STDERR.puts "slot: sending as #{name}#{slot.try(&.passthrough?) ? " (as captured — no header overlay)" : ""}"
      end

      # Re-select `--slot` on a freshly installed layer. Silent: the name was validated at
      # `activate_slot`, and a later open that cannot honour it (a second `--db` pointing
      # somewhere else) is not a case any command builds today — reporting it here would put
      # a line on STDERR for every internal re-open instead.
      # Said once at exit when a refresh's records never met a writable store — a command that
      # only ever read its project. The refresh itself happened; its record did not.
      @@refresh_exit_note = false

      private def self.warn_unwritten_refresh_records : Nil
        return if @@refresh_exit_note
        @@refresh_exit_note = true
        at_exit do
          if (r = Gori::SessionRefresh.hook.as?(Gori::SessionRefresh::Runner)) && r.deferred?
            STDERR.puts "gori run: a session slot refresh ran, but this command never opened the " \
                        "project for writing, so its History rows and event were not recorded"
          end
        end
      end

      # Upstream TLS verification for a refresh step, which is the command's own `-k`: a send
      # that reaches a self-signed lab target has to be able to log in to it too. Remembered,
      # like `@@active_slot`, because every `open_store` installs a new runner; a command calls
      # this right after parsing, before it opens anything or sends.
      @@refresh_verify = true

      private def self.refresh_verify_upstream(verify : Bool) : Nil
        @@refresh_verify = verify
        Gori::SessionRefresh.hook.as?(Gori::SessionRefresh::Runner).try(&.verify = verify)
      end

      private def self.reapply_active_slot : Nil
        return unless name = @@active_slot
        Env.layer.as?(Gori::Bindings).try(&.slots).try(&.activate(name))
      end

      # ── an overlay that shipped `$NAME` literally, said OUT LOUD ─────────────────────
      #
      # `Env.report_unbound_overlay` records every `$NAME` a slot header sent literally and
      # writes one `Log.warn`; `Env.take_unbound_overlay` is the drain its own doc reserves
      # for "a surface that prints a run summary", because a log line the operator is not
      # tailing is not a report. Nothing drained it, so the failure the mechanism was built
      # to name stayed exactly as silent as before it existed: an Authorize identity written
      # `Authorization: Bearer $SESSION` with nothing bound goes out unauthenticated, draws
      # the same 401 as anonymous, aggregates to `enforced`, and exits 0.
      #
      # ONE sentence, built here, said by every surface that ends in a summary — `gori run
      # authorize`, `gori run repeater send`, `gori run fuzz`, and MCP's `send_request` /
      # `authorize_*` through this same method. The repeated failure shape in this repo is a
      # notice fixed on one surface and left to drift on the other two.
      #
      # An INTERRUPTION and not a refusal, matching the seam it reports (`Env.slot_literals`):
      # the bytes already went out, `$$NAME` is the escape for an operator who meant the
      # literal, and a guard with no exit costs more than the loss it prevents. What this owes
      # the operator is that the result is not read as evidence about an identity that was
      # never sent.
      #
      # `pairs` is `Env.take_unbound_overlay`'s output — {slot name, binding name}, in
      # first-seen order. nil when there is nothing to say, so a bound run stays silent.
      #
      # An `$ENV.X` pair (qualified, `Env::SlotLiteral#env`) is a different failure with no
      # binding remedy, so it takes `Env.slot_env_note`'s sentence instead (#1689).
      #
      # A QUALIFIED `$BIND.X` pair is `Env::SlotLiteral#undeclared`: no rule declares it and the slot
      # does not claim it, so binding first is not the remedy either (`Env.slot_undeclared_note`).
      def self.unbound_overlay_note(pairs : Array({String, String})) : String?
        envs, binds = pairs.partition { |(_, name)| Env.split_qualified(name)[0].try(&.env?) || false }
        undeclared, binds = binds.partition { |(_, name)| !Env.split_qualified(name)[0].nil? }
        notes = [binding_overlay_note(binds),
                 per_slot_overlay_note(envs) { |names| Env.slot_env_note(names) },
                 per_slot_overlay_note(undeclared) { |names| Env.slot_undeclared_note(names) }].compact
        notes.empty? ? nil : notes.join(". ")
      end

      # `unbound_overlay_note` for the binding names alone.
      private def self.binding_overlay_note(pairs : Array({String, String})) : String?
        return nil if pairs.empty?
        # Grouped by SLOT, because the slot is the thing the operator fixes: two identities
        # each missing `$SESSION` are two configurations, not one.
        order = [] of String
        by_slot = Hash(String, Array(String)).new
        pairs.each do |(slot, name)|
          unless by_slot.has_key?(slot)
            order << slot
            by_slot[slot] = [] of String
          end
          by_slot[slot] << name unless by_slot[slot].includes?(name)
        end
        one = pairs.size == 1 && order.size == 1
        first = pairs.first[1]
        String.build do |io|
          io << "session #{one ? "value" : "values"} went out LITERALLY — "
          io << order.join("; ") { |s| "#{s} sent #{Env.token_list(by_slot[s], ns: Env::Namespace::Bind)}" }
          io << ". Nothing bound #{one ? "it" : "them"} in this process (a binding value is "
          io << "memory-only, so every run starts with an empty table), so #{one ? "that" : "those"} "
          io << "request#{one ? "" : "s"} carried the reference itself where the session belongs "
          io << "— #{one ? "its" : "their"} response#{one ? " is" : "s are"} NOT evidence about "
          io << "the identity #{one ? "it names" : "they name"}. Bind first — replay a login under "
          io << "the slot (`--bind-from FLOW-ID` on a `gori run` sweep, a Repeater send, "
          io << "`send_request` over MCP) — or write "
          io << "`#{Env.spell_escaped(first, Env::Namespace::Bind)}` if the literal is what you meant"
          io << bare_spelling_tail(first, one)
        end
      end

      # The block's sentence per slot over that slot's names, or nil when there are no pairs.
      private def self.per_slot_overlay_note(pairs : Array({String, String}), & : Array(String) -> String) : String?
        pairs.map(&.[0]).uniq!.join("; ") do |slot|
          "#{slot}: #{yield pairs.compact_map { |(s, n)| n if s == slot }}"
        end.presence
      end

      # The sentence the NAMESPACED grammar adds, or "" — because under it the likeliest cause is not
      # an empty table at all. A bare `$SESSION` typed into `--identities` or MCP
      # `create_session_slot` (neither of which any migration reaches) is TEXT, and no amount of
      # binding will ever resolve it. Both remedies are named, because this sentence is built from a
      # {slot, name} pair and cannot see which spelling the header actually carried.
      private def self.bare_spelling_tail(first : String, one : Bool) : String
        return "" if Settings.env_syntax.bare?
        ". If #{one ? "it is" : "they are"} spelled the bare way " \
        "(`#{Env.spell(first, Env::Namespace::Bind, Env::Syntax::Bare)}`), this install reads " \
        "#{EnvMigration.spelling(Env::Syntax::Namespaced)} and the remedy is the spelling: write " \
        "`#{Env.spell(first, Env::Namespace::Bind)}`"
      end

      # The `$BIND` references a send or a whole run carried as text (`Env.unresolved_bind`).
      private def self.report_unresolved_bind(cmd : String, names : Array(String)) : Nil
        return if names.empty?
        listing_notice("#{cmd}: sent as text: #{CLI::Output.term_line(names.join(", "))}")
      end

      # Drain and SAY it, for a `gori run` surface that has just printed its summary. Silent
      # when nothing was recorded — a run whose slot resolved is a run with no new line.
      #
      # A FAILED automatic refresh is said first, in `session refresh`'s words: it is usually why
      # the value went out literally, and otherwise only an event row (when writable) records it.
      private def self.report_unbound_slot_overlay(cmd : String) : Nil
        if runner = Gori::SessionRefresh.hook.as?(Gori::SessionRefresh::Runner)
          runner.take_outcomes.each { |o| STDERR.puts "#{cmd}: #{CLI::Output.term_line(o.message)}" unless o.ok || o.manual }
        end
        note = unbound_overlay_note(Env.take_unbound_overlay)
        STDERR.puts "#{cmd}: #{note}" if note
      end

      # ── session bindings, headless ───────────────────────────────────────────────────
      #
      # A session binding lives in the MEMORY of the gori that observed it and is never
      # persisted (`Bindings`: a restored token is stale by construction, and re-extracting
      # costs one request). Only `Repeater::Sender` and the proxy write the table — a sweep
      # deliberately does not, because a response echoing an attack payload back could
      # otherwise rebind the operator's session to it.
      #
      # In the TUI and over MCP that is fine: one process holds a send and the sweep that
      # follows. `gori run` is ONE-SHOT per process and had no command that sends first, so a
      # `$SESSION` in a headless fuzz/mine/sequence template could never acquire a value and
      # every request was refused — 100% of them, against every authenticated target. The
      # refusal said "nothing has extracted it yet", which reads as "wait, or retry".
      #
      # `--bind-from FLOW-ID` is the missing step, and it is deliberately a REPLAY rather than
      # persistence: it puts the deliberate send and the sweep inside one process, which is
      # exactly the shape that already works everywhere else. Persisting the value instead
      # would ship a token minutes-to-days stale into the run and produce the page of 401s the
      # feature exists to remove.

      # The {scheme, host, target} `guard_outbound` judges a `--bind-from` seed by. Named rather
      # than inlined so the decision is spec-able without a live send, the way
      # `repeater_scope_verdict` is for `gori run repeater`. The target comes from
      # `Outbound.request_target` — the one home for reading a request-target off raw bytes,
      # which recovers it from an irregular request line instead of gating an empty path.
      private def self.bind_from_scope_parts(built : Repeater::FlowRequest::Built) : {String, String, String, Int32}
        scheme, host, port = Repeater::FlowRequest.parse_target(built.target)
        {scheme, host, Gori::Outbound.request_target(built.bytes), port}
      end

      # WHY a `--bind-from` seed replay may not go out, or nil to proceed — Layer 2, judged on
      # the SWEEP's terms rather than the Repeater's.
      #
      # The replay travels through `Repeater::Sender`, whose per-send gate is
      # `Outbound#send_block`: Sandbox ALONE, because an EXCLUDE rule deliberately does not stop
      # ONE hand-authored Repeater send — a human replaying a single request has already decided.
      # A `--bind-from` seed is not that request. It is the first send of an automated sweep,
      # issued by the sweep's own invocation, so it takes the sweep's gate — `sweep_block`, which
      # is exactly what `EXCLUDE_SWEEP_ERROR` promises when it says "excludes hold even under
      # --allow-unscoped". Without this, `--allow-unscoped` waived Layer 1 and `send_block`
      # skipped the exclude, so `discover --bind-from N --allow-unscoped` (and `fuzz`/`mine`/
      # `sequence`, which share this helper) replayed the FULL captured request — cookies and
      # Authorization included — to a host the operator had explicitly carved out.
      #
      # Named rather than inlined for the same reason `bind_from_scope_parts` is: the decision
      # is spec-able without a live send.
      #
      # `port` is the seed's OWN dial port, not the sweep's — `bind_from_scope_parts` reads it
      # off the capture's target for the same reason the host comes from there. It reaches the
      # EXCLUDE side, so a carve-out that names a port stops the seed replay too (#884).
      private def self.bind_from_seed_block(outbound : Gori::Outbound, scheme : String,
                                            host : String, target : String, port : Int32) : String?
        outbound.sweep_block(scheme, host, target, port)
      end

      # Replay flow `flow_id` through `Repeater::Sender` — the one extraction source — so its
      # response can fill the binding table before the sweep starts. Aborts on anything that
      # leaves the table unfilled: a seed that silently did nothing would hand the operator
      # back the same 100%-refused run, one flag later.
      private def self.seed_bindings(flow_id : Int64, project_name : String?, db_path : String?,
                                     outbound : Gori::Outbound, insecure : Bool, cmd : String) : Nil
        # open_store also installs the project's extract rules as `Env.layer` (see its
        # comment) — the seed depends on that having happened, which is why it reads the flow
        # through the same helper rather than opening the DB by hand.
        detail, overrides = with_store(resolve_read_project(project_name, db_path), read_only: true) do |store|
          {store.get_flow(flow_id), Gori::HostOverrides.load(store)}
        end
        not_found_abort(cmd, "--bind-from: no flow ##{flow_id}") unless detail
        built = Repeater::FlowRequest.build(detail)
        scheme, host, port = Repeater::FlowRequest.parse_target(built.target)
        bindings = Env.layer.as?(Gori::Bindings)
        # Split from the shared check below only so the compiler can narrow `bindings` for the
        # `values` read further down; `bind_from_blocker(nil)` returns this same sentence.
        abort "#{cmd}: #{BIND_FROM_NO_RULES}" if bindings.nil?
        if err = bind_from_blocker(bindings)
          abort "#{cmd}: #{err}"
        end
        # Layer 1, on the SEED's own host — which is not the sweep's. Each command guards its
        # `--target` with `guard_outbound` before it gets here, but `--bind-from FLOW-ID` names
        # a second, unrelated destination: whatever host that capture was taken from. Without
        # this the seed replayed a full captured request — cookies and all — to an out-of-scope
        # host that the very same invocation would have refused as a `--target`, and only
        # Sandbox (Layer 2, inside `Repeater::Sender`) could stop it. `Outbound` exists so no
        # active request leaves gori without a scope decision; a replay is an active request.
        # `--allow-unscoped` still waives it, exactly as it does for the sweep.
        # Same gap, same shape, and the same fix as #406 gave `gori run repeater`.
        gs, gh, gt, gp = bind_from_scope_parts(built)
        guard_outbound(outbound, gs, gh, gt, gp, "#{cmd}: --bind-from")
        # Layer 2, BEFORE the send rather than leaving it to `Repeater::Sender` — see
        # `bind_from_seed_block` for the exclude this closes.
        if err = bind_from_seed_block(outbound, gs, gh, gt, gp)
          outbound.close
          scope_abort(cmd, "--bind-from: #{err}")
        end
        # `evidence: true` is not conditional here and cannot be: `built` is
        # `Repeater::FlowRequest.build(detail)`, which reads `request_head`/`request_body` and
        # nothing else, and the operator supplied one integer. There is no draft on this path
        # — every byte is a capture — so it is exactly the case `Sender#evidence?` describes.
        #
        # Ordering makes it look harmless and is precisely why it must be set: the binding
        # table is empty at this instant (that is what the replay is FOR), so nothing
        # substitutes today. But `Env.layer` is a per-project global that any surface may have
        # filled — and `--bind-from` is the one command whose contract is "these are somebody
        # else's bytes, sent to mint a token". A seed that spliced an already-held token into
        # the capture would corrupt the very response the run's bindings are read from.
        #
        # The capture's transport, as an automated seed replay takes it (`H3Engine.replay_transport`):
        # an HTTP/3 flow rides HTTP/3 where this build and the route can carry it, HTTP/2 where not.
        seed_http2, seed_http3 = built.http3 ? Repeater::H3Engine.replay_transport("HTTP/3", scheme, host, port) : {built.http2, false}
        sender = Repeater::Sender.new(outbound, scheme: scheme, host: host, port: port,
          verify: !insecure, http2: seed_http2, http3: seed_http3, sni: detail.sni, overrides: overrides,
          evidence: true)
        result = sender.send(built.bytes)
        if err = result.error
          network_abort("#{cmd}: --bind-from: replaying flow ##{flow_id} failed: #{CLI::Output.term_line(err)}", err)
        end
        bound = bindings.values.keys
        if bound.empty?
          failed_abort("#{cmd}: --bind-from: " \
                       "#{bind_from_nothing_bound(bindings, flow_id, result.response.try(&.status))}")
        end
        STDERR.puts "bind-from: flow ##{flow_id} replayed → bound #{CLI::Output.term_line(Env.token_list(bound, ns: Env::Namespace::Bind))}"
        # The seed replay ran with the table still EMPTY — that is what it is for — so the
        # active slot's own `$NAME` went out literally on this one request and
        # `Env.report_unbound_overlay` recorded it. Drained and DROPPED here: the sweep that
        # follows resolves those names, and letting the record survive would put
        # `unbound_overlay_note` on the summary of a run whose bindings are fine. Measured:
        # `--slot idA --bind-from 1` warned about the very `$SESSION` the same line above
        # reports as bound. Anything STILL unbound is re-recorded by the sweep's own sends
        # (`take_unbound_overlay` clears the log throttle with it), so nothing is swallowed.
        Env.take_unbound_overlay
      end

      # WHY a `--bind-from` replay came back with nothing bound — the sentence that decides
      # what the operator does next, and the one place it was measurably wrong.
      #
      # The default arm blames three innocent things (host glob, condition, selector) and is
      # right only when the rule was ASKED and missed. `Bindings#scoped_out` names the other
      # case: an enabled rule that MATCHED but was never asked, because a session slot claims
      # it and no slot is the send context. `gori run session edit idA --rule SESSION` silently
      # broke every existing `--bind-from` playbook that way, and `--clear-rules` silently
      # fixed it — with this sentence sending the operator to re-check a rule that was never
      # the problem, three times over.
      #
      # Both halves can be true at once (one rule scoped out, another asked and missed), so the
      # scoped-out arm names its rules and slots and leaves the generic advice attached.
      # `status` and not the whole `Repeater::Result`, so the sentence has exactly the two
      # inputs it reads and a spec can hold both.
      private def self.bind_from_nothing_bound(bindings : Gori::Bindings, flow_id : Int64,
                                               status : Int32?) : String
        replayed = "flow ##{flow_id} replayed (HTTP #{status || "?"}) but nothing was bound"
        skipped = bindings.scoped_out
        if skipped.empty?
          return "#{replayed} — no extract rule matched its response, so check the rule's " \
                 "host glob, condition and selector with `gori run rewriter extract`"
        end
        # `{rule name, the slots claiming it}` → "$SESSION (claimed by idA)".
        detail = skipped.join(", ") do |(name, slots)|
          "#{Env.token_list([name], ns: Env::Namespace::Bind)} (claimed by #{slots.join(", ")})"
        end
        pick = skipped.first[1].first
        "#{replayed}, and #{skipped.size == 1 ? "the rule that would have bound is" : "the rules that would have bound are"} " \
        "not being asked: #{detail}. A claimed rule is only read when its slot is the send " \
        "context, and this run has no slot active — so the rule was skipped, not missed. Send " \
        "as that identity (`--slot #{pick}`), or give the rule back to the global table " \
        "(`gori run session edit #{pick} --clear-rules`)"
      end

      # Why `--bind-from` cannot bind anything in this project, or nil to go ahead. Shared by
      # `seed_bindings` (which owns the replay) and `preflight_bind_from` (which runs the same
      # test before the plan exists), so the two can never disagree about what "this project
      # has nothing to bind" means.
      #
      # The all-disabled case is called out separately: `declared` filters on `enabled?`, so a
      # project whose only extract rule is switched off used to be told it "declares no extract
      # rules" and to add one — which is both false and the wrong action.
      BIND_FROM_NO_RULES = "--bind-from: this project declares no extract rules, so a replay has " \
                           "nothing to bind — add one with `gori run rewriter extract add`"

      # The refusal for a `--bind-from` run with NO PROJECT in play, which is a different fact from
      # the sentence above and used to be told as that one.
      #
      # `Env.layer` is hydrated by `open_store`, and on the `--request`/stdin path with no
      # --project/--db nothing has opened a project by preflight time (`hydrate_project_env` is
      # skipped, the source is a file, `cli_host_overrides` returns nil without opening). So the
      # layer is nil, `bind_from_blocker(nil)` said "this project declares no extract rules", and
      # that was measurably FALSE — the ambient project may declare several — while sending the
      # operator to `rewriter extract add` to write a rule that already exists. The action they
      # actually need is to NAME the project.
      #
      # Deliberately not fixed by hydrating the ambient project here: binding a standalone run to
      # the ambient project is the product call `optional_project_outbound` defers on #354, and it
      # would also silently pull that project's Sandbox/scope into a run this surface announces as
      # UNSCOPED. One fact, one sentence; the behaviour change stays with #354.
      BIND_FROM_NO_PROJECT = "--bind-from: no project is in play (--request/stdin without " \
                             "--project/--db or $#{DEFAULT_PROJECT_ENV}), so no extract rules are loaded and a replay has " \
                             "nothing to bind — name the project with --project NAME (or --db PATH)"

      private def self.bind_from_blocker(bindings : Gori::Bindings?) : String?
        return BIND_FROM_NO_RULES if bindings.nil?
        return nil unless bindings.declared.empty?
        disabled = bindings.disabled_rule_ids
        return BIND_FROM_NO_RULES if disabled.empty?
        ids = disabled.values.sort!.join(", ")
        "--bind-from: every extract rule in this project is disabled, so a replay has nothing " \
        "to bind — enable one with `gori run rewriter extract enable #{disabled.values.min}` " \
        "(disabled: ##{ids})"
      end

      # The same refusal, hoisted AHEAD of the plan build.
      #
      # `Plan.build`'s unresolved-env check runs first and fires on exactly the template
      # `--bind-from` was passed for (`Authorization: Bearer $TOKEN` with the rule switched
      # off), so the flag was discarded without a word — `seed_bindings` was never reached.
      # This needs only `Env.layer`, which the surface's `open_store` has already hydrated by
      # the time it runs, so it can move ahead of the plan without the store or the outbound.
      private def self.preflight_bind_from(bind_from : Int64?, cmd : String) : Nil
        return unless bind_from
        err = preflight_bind_from_blocker(Env.layer.as?(Gori::Bindings))
        abort "#{cmd}: #{err}" if err
      end

      # Why `--bind-from` cannot bind at PREFLIGHT time, or nil to go ahead. Split from the abort
      # for the same reason `bind_from_blocker` is: a decision reached only through `abort` is
      # untestable by construction, and every spec of it stays green if the line is deleted.
      #
      # The one difference from `bind_from_blocker` is the nil case, and it is the whole fix: a nil
      # layer HERE means no project was ever opened (`Env.layer` is hydrated by `open_store`, which
      # the `--request`/stdin path with no --project/--db never calls), not a project without rules.
      # `bind_from_blocker` keeps its own nil branch on the no-rules sentence because `seed_bindings`
      # reaches it AFTER an `open_store`, where nil is a genuine load failure instead.
      def self.preflight_bind_from_blocker(layer : Gori::Bindings?) : String?
        return BIND_FROM_NO_PROJECT if layer.nil?
        bind_from_blocker(layer)
      end

      # One sentence for every `gori run` tool whose builder refused an env token that
      # resolves to nothing (#519). Shared rather than written per command because, unlike
      # the other plan reasons, this one names no flag of the command's own — the token is
      # the whole fact and the remedy is the same everywhere. `detail` is the builder's
      # prefixed, comma-joined token list (`$SESSION, $TOKEN`).
      # `where` names the thing that carried the token (e.g. " for session #3") and belongs
      # on the FACT, not after the remedy — "...or remove the token for session #3" reads as
      # if the token were the session's.
      private def self.env_unresolved_error(detail : String?, where : String = "") : String
        if note = Env.totp_secret_refusal(detail) { |rest| env_unresolved_error(rest) }
          return "#{note}#{where}"
        end
        refs = (detail || "").split(',').compact_map { |t| Gori::Env.parse_ref?(t) }
        if !refs.empty? && refs.all?(&.ns.gen?)
          # A REGISTERED generator refused here is not a typo and the catalog is no remedy —
          # offering `$GEN.UUID` as the way to fix `$GEN.UUID` says nothing. It reached this
          # message because the value it sits in is resolved BEFORE a request exists (a dial
          # target, an SNI: `Env.unresolved(..., deferred: nil)`), where nothing mints.
          if refs.all? { |r| Env.generator_hint?(r.name) }
            return "#{detail}#{where} #{refs.size == 1 ? "is a generator" : "are generators"} — " \
                   "generators mint at the send seam, in REQUEST text, and this value is resolved " \
                   "before the request is framed, so the token would go out literally. Write the " \
                   "value here, or remove the token"
          end
          names = Env::GENERATOR_HINTS.keys.map { |name| Env.spell(name, Env::Namespace::Gen) }.join(", ")
          return "unresolved generator #{detail}#{where} — use one of #{names}, or remove the token"
        end
        hits, rest = split_disabled_rule_tokens(detail)
        return "unresolved env #{detail}#{where} — set it with `gori run project env set KEY value`, " \
               "or remove the token" if hits.empty?
        names = hits.map { |(name, id)| "#{Env.spell(name, Env::Namespace::Bind)} (extract rule ##{id})" }.join(", ")
        enable = hits.map { |(_, id)| "`gori run rewriter extract enable #{id}`" }.join(", ")
        tail = rest.empty? ? "" : " · #{Env.token_list(rest)} is not declared by any rule — " \
                                  "set it with `gori run project env set KEY value`, or remove the token"
        "#{names}#{where} #{hits.size == 1 ? "is" : "are"} declared by an extract rule that is " \
        "DISABLED, so nothing resolves the token — re-enable with #{enable}, then bind it for " \
        "this run with --bind-from FLOW-ID. Not `gori run project env set`: that persists the " \
        "value into the project, which is what a session binding exists to avoid, and it is " \
        "stale by the next run#{tail}"
      end

      # Split a builder's refused-token list into the names a DISABLED extract rule declares
      # (with its id) and the names nothing declares at all.
      #
      # `Bindings#declared` filters on `enabled?` — deliberately, so that disabling the writer
      # cannot leave a reader injecting a stale value — which means a switched-off rule's name
      # arrives here indistinguishable from a typo. The generic remedy for that is
      # `gori run project env set`, and following it stores a live session token in the project
      # DB: precisely the outcome `bindings.cr` documents itself as preventing ("The rule
      # persists; the value never does"), and stale on the next run. So the two cases have to
      # be told apart before the sentence is chosen.
      #
      # `detail` is the builder's own `Env.token_list` output, so it is parsed back through
      # `Env.parse_ref?` — the inverse of the spelling that produced it, in whichever grammar is
      # in effect.
      #
      # Only a BIND reference can be "declared by a disabled rule". Under the namespaced grammar a
      # `$ENV.*` in the same list is a plain env var, so it goes to `rest` with its namespace
      # intact (`Ref#qualified`, which `token_list` spells back to `$ENV.X` — or to `$X` in bare
      # mode, where the label is not part of the spelling). That is what keeps the
      # "declared by a DISABLED rule" sentence reachable for the names it is actually about.
      private def self.split_disabled_rule_tokens(detail : String?) : {Array({String, Int64}), Array(String)}
        hits = [] of {String, Int64}
        rest = [] of String
        return {hits, rest} unless detail
        ids = Env.layer.as?(Gori::Bindings).try(&.disabled_rule_ids)
        return {hits, rest} unless ids && !ids.empty?
        detail.split(", ").each do |token|
          ref = Env.parse_ref?(token, default_ns: Env::Namespace::Bind)
          unless ref
            rest << token # not a token gori can read back — carry it through verbatim
            next
          end
          if ref.ns.bind? && (id = ids[ref.name]?)
            hits << {ref.name, id}
          else
            rest << ref.qualified
          end
        end
        {hits, rest}
      end

      # The QL `gori run history`/`ls` actually runs, plus the positional terms an explicit
      # `--query` swallowed (nil when none were).
      #
      # `--query` wins over a POSITIONAL query — but NOT over a negation term, and the difference
      # is provenance. A positional is a second spelling of the same argument, so letting the
      # explicit flag win is a choice. A `-path:/b` is not: OptionParser would have aborted it as
      # an unknown option, so `prepare_query_args` reclassified it out of argv on the operator's
      # behalf — and the old `query ||= (positional + neg_terms).join` then threw it away
      # whenever `--query` was also given. Measured with 3 flows: `history 'host:x' '-path:/b'`
      # returned the two that match, `history --query='host:x' '-path:/b'` returned all three.
      # A silently BROADER result set is the one outcome `warn_query_terms` exists to shout
      # about, and the dropped term never reached it either. Spaces are QL's AND, which the
      # positional join already assumed.
      #
      # Returned rather than aborted so the caller owns the message, and named rather than
      # inlined so the precedence is spec-able without a store or a tty.
      def self.compose_history_query(query : String?, positional : Array(String),
                                     neg_terms : Array(String)) : {String?, String?}
        if q = query
          # Parenthesize the flag value when a negation is appended. QL is
          # `NOT > AND > OR`, so `host:a OR host:b -path:/admin` is
          # `host:a OR (host:b AND NOT path:/admin)` — every `/admin` hit on host
          # `a` stays, which is the silently BROADER set this helper exists to
          # prevent. AND-only `--query` is unchanged in meaning: `(host:x) -path:/b`
          # is the same filter as `host:x -path:/b`.
          combined = if neg_terms.empty?
                       q
                     else
                       "(#{q}) #{neg_terms.join(' ')}"
                     end
          {combined, positional.empty? ? nil : positional.join(' ')}
        else
          pq = (positional + neg_terms).join(' ')
          {pq.empty? ? nil : pq, nil}
        end
      end

      # The two warnings every positional-QL surface owes its operator, beside the composer whose
      # `dropped` half feeds the first. Shared because the alternative is what it replaced: the
      # sentence copy-pasted per command (three copies, one word apart) and the SECOND warning
      # present on `history` alone.
      #
      # That second one is the whole reason this is not cosmetic. `compose_history_query`'s own
      # docstring justifies itself with "A silently BROADER result set is the one outcome
      # `warn_query_terms` exists to shout about" — but probe and sitemap only ever ran the
      # invalid-regex half, never `QL.analyze(q).ignored`, so on those two surfaces the thing it
      # exists to shout about went out silent. Measured before/after on all three:
      # `--query='path:/keep size:>bogus'` — a KNOWN field whose value will not compile, so
      # `size_cond` returns nil, `analyze` reports it ignored, the filter collapses to `path:/keep`
      # and the result is broader than asked. `QL::EMPTY` does not catch it, because `path:/keep`
      # compiles fine.
      #
      # An unknown field NAME (`hostt:x`) is NOT this case and must not be expected here: ql.cr's
      # `field_cond` else-branch deliberately free-texts the whole token so a typo "matches nothing
      # real", which means it DID compile and `analyze` rightly does not call it ignored. Negating
      # one (`-hostt:x`) therefore matches every row — a real sharp edge, but it belongs to that
      # design decision in ql.cr, not to this warning.
      def self.warn_dropped_query_terms(cmd : String, dropped : String?) : Nil
        return unless dropped
        STDERR.puts "gori run #{cmd}: --query given, so the positional query term(s) " \
                    "#{dropped.inspect} were ignored"
      end

      # Refuse a query that names a `field:`/`field~` QL does not implement, rather than running
      # it. `ql.cr`'s `field_cond` else-branch free-texts an unknown field's WHOLE token on
      # purpose — `methd:GET` becomes a literal substring search over method/host/path — so a
      # one-shot command answered `no flows match "methd:GET"`, which reads as "the project is
      # empty" and not as "you spelled `method` wrong". A scripted surface gets a SUCCESS status
      # and an empty list out of that; nothing anywhere says a field name was not a field name.
      #
      # Refusal is the DEFAULT here, and the escape hatch is spelled `--lenient` rather than the
      # opt-in being spelled `--strict`, because an opt-in leaves the silent answer as what an
      # operator who has not read this gets. It is also why this is not `warn_query_terms`: that
      # one shouts about a term QL DROPS, which broadens the result and leaves something to look
      # at. This one has nothing to look at.
      #
      # REFUSAL is deliberately not applied to the TUI filter bar: an operator types `meth` on
      # the way to `method:`, and a live filter re-evaluates every keystroke. The DIAGNOSIS is —
      # the bars name the field once the list they produced is empty (`FilterAst.unknown_field`,
      # same sentence, `QL.suggest_field` behind it), so the silence this refusal exists to break
      # is broken there too, without a keystroke ever being rejected.
      #
      # MCP was exempted here on the grounds that its `strict:` argument already offered this.
      # It did not, and could not: an unknown field free-texts, so it COMPILES, so `QL.analyze`
      # files it under `applied` and `strict:` — which reports `ignored` + `invalid_regex` —
      # never saw it. `list_history{query:"methd:GET", strict:true}` returned `[]` with no error
      # on it. MCP now refuses the same way, from `Tools#ql_unknown_field_error`, with `lenient`
      # spelling the escape hatch this flag does.
      def self.refuse_unknown_query_fields(cmd : String, q : String?, lenient : Bool) : Nil
        return if lenient
        (msg = unknown_query_field_error(cmd, q)) && usage_abort(msg, "QUERY_SYNTAX")
      end

      # The sentence `refuse_unknown_query_fields` aborts with, or nil to proceed — split out for
      # the reason `list_leftover_error` is: `abort` is not spec-able, and the DECISION is the
      # half worth pinning.
      #
      # Reports the FIRST unknown field only. A query is usually wrong in one place, and the
      # operator has to re-run either way; naming one field leaves room in the line for the
      # suggestion, which is the part that ends the round trip.
      #
      # `QL.known_field?`, NOT `QL::FIELDS.includes?`: `FIELDS` is the pool a surface OFFERS and
      # QL accepts spellings it does not offer (`res.body`, `req.size` — `QL::FIELD_ALIASES`), so
      # the narrower list would refuse a query QL compiles perfectly.
      def self.unknown_query_field_error(cmd : String, q : String?) : String?
        return nil unless q
        use = QL.fields_used(q).find { |f| !QL.known_field?(f.name) }
        return nil unless use
        # Echoed with the operator it was WRITTEN with, so `body~` does not come back as `body:`.
        bad = "#{use.name}#{use.regex ? '~' : ':'}"
        tail = "run with --lenient to search it as text instead"
        if near = QL.suggest_field(use.name)
          "gori run #{cmd}: unknown query field `#{bad}` — did you mean " \
          "`#{near}#{use.regex ? '~' : ':'}`? (#{tail})"
        elsif FilterAst::ID_FIELDS.includes?(use.name.downcase)
          "gori run #{cmd}: unknown query field `#{bad}` — QL has no `#{use.name}:` field; " \
          "use the flow id argument (e.g. `gori run show <id>`) to select flows by id (#{tail})"
        else
          "gori run #{cmd}: unknown query field `#{bad}` — QL has no such field. " \
          "Fields: #{QL::FIELDS.join(' ')} (#{tail})"
        end
      end

      # The notes a `scope:` query owes an operator on a surface that prints its rows and exits.
      # Both name a state in which the query runs CLEAN and returns NOTHING, which an empty
      # listing cannot distinguish from "no traffic matched" — and the two have different fixes
      # (add scope rules; drop one of the two lenses). Returned rather than printed so the
      # wording is pinned by a spec and a second surface cannot come to word it differently;
      # the TUI's filter bar carries the same two sentences in its one-line form.
      def self.scope_query_notes(q : String, lens : QL::ScopeLens, in_scope : Bool = false) : Array(String)
        return [] of String unless QL.uses_scope?(q)
        notes = [] of String
        unless lens.configured?
          notes << "the query asks about scope, but no scope rules are configured — nothing is " \
                   "in scope, so `scope:in` and `scope:out` match nothing"
        end
        if in_scope
          # Deliberately does not name WHICH spelling goes empty: `--in-scope` narrows flows on
          # `history` and whole HOSTS on `sitemap`/`probe`, and an un-negated `scope:out` is the
          # empty one while `-scope:out` is merely redundant. State the composition, let the
          # spelling follow from it.
          notes << "--in-scope is already narrowing to what is in scope, and the query's `scope:` " \
                   "term applies on top of it (an un-negated `scope:out` is then empty)"
        end
        notes
      end

      #
      # An invalid `~` regex is refused, not warned about: QL's DOC calls it a HARD ERROR and MCP
      # answers it `QUERY_SYNTAX`, because the never-match clause it compiles to makes an empty
      # listing that reads as "nothing matched". `strict` (`--strict`, MCP's `strict:true`)
      # refuses an ignored term the same way. `store` is closed first when the caller has one open.
      def self.warn_query_terms(cmd : String, q : String, strict : Bool = false, store : Store? = nil) : Nil
        if reason = query_terms_error(q, strict)
          usage_abort("gori run #{cmd}: #{reason}", "QUERY_SYNTAX", store)
        end
        # `SCOPE_SHAPE_ONLY`, not the project's real lens: this runs BEFORE the store is opened
        # at every caller (deliberately — `authorize` says out loud that hearing about a bad
        # query should not cost a project open), and the two lenses classify every `scope:` term
        # identically, so the shape-only reading is the same answer without the store. It does
        # assume the caller COMPILES with a lens — every one of them does; a surface that parses
        # without one would drop a `scope:` term and this warning would be the thing that named
        # it, so thread a lens there rather than relaxing this.
        if warning = query_terms_warning(q)
          STDERR.puts "gori run #{cmd}: warning: #{warning}"
        end
      end

      # `warn_query_terms`' warning, or nil for a query that drops nothing — split out so a spec
      # can read it. With no term left the caller refuses the query, so nothing broader is ever
      # listed. A value split off by whitespace is not broader either (`QL.broadening_drops`): it
      # left a free-text term, which this names. It is the ONE place the CLI says so, since every
      # command that prints an empty-listing note has printed this first.
      def self.query_terms_warning(q : String) : String?
        analysis = QL.analyze(q, scope: QL::SCOPE_SHAPE_ONLY)
        ignored = analysis.ignored
        return nil if ignored.empty?
        broadens = !analysis.applied.empty? && !QL.broadening_drops(ignored, q).empty?
        broader = broadens ? ", so the result is BROADER than the query asks for" : ""
        hint = QL.split_value_hint(q).try { |h| " (#{h})" }
        "ignored #{ignored.map(&.inspect).join(", ")} — unrecognized or invalid#{broader}#{hint}"
      end

      # `warn_query_terms`' refusal, or nil to run — split out because `abort` is not spec-able.
      def self.query_terms_error(q : String, strict : Bool = false) : String?
        unless (bad = QL.invalid_regex_terms(q)).empty?
          return "invalid regex in #{bad.map(&.inspect).join(", ")} — it would match nothing, " \
                 "so an empty result would read as \"no matches\" (fix the pattern or drop the term)"
        end
        return nil unless strict
        ignored = QL.analyze(q, scope: QL::SCOPE_SHAPE_ONLY).ignored
        return nil if ignored.empty?
        hint = QL.split_value_hint(q).try { |h| " (#{h})" }
        "--strict refuses #{ignored.map(&.inspect).join(", ")} — unrecognized or invalid, " \
        "so QL would drop it#{hint} (omit --strict to run leniently)"
      end

      # Rewrite query options and collect positional negations before OptionParser sees them.
      # Work only on standalone arguments: a view name can be "-path:/x", and an argument
      # after a separator belongs to the positional list. Required options consume the next
      # token verbatim, even when that token looks like a flag or a separator.
      private def self.prepare_query_args(args : Array(String), positional_negations : Bool = true,
                                          extra_value_flag : String? = nil) : {Array(String), Array(String)}
        negations = [] of String
        options = [] of String
        i = 0
        while arg = args[i]?
          i += 1
          if arg == "--"
            options << arg
            options.concat(args[i..])
            break
          end
          if query_value_option?(arg, extra_value_flag) && (value = args[i]?)
            i += 1
            if arg.in?("-q", "--query")
              options << "--query=#{value}"
            else
              options << arg << value
            end
          elsif arg.starts_with?("-q") && arg != "-q"
            options << "--query=#{arg.lchop("-q").lchop('=')}"
          elsif positional_negations && positional_query_negation?(arg)
            negations << arg
          else
            options << arg
          end
        end
        {negations, options}
      end

      private def self.query_value_option?(arg : String, extra_value_flag : String?) : Bool
        # These query parsers also accept short bundles such as probe's `-aq QL`. The
        # value belongs to the final option only when there are no attached characters.
        arg == "--format" || arg == extra_value_flag || VALUE_FLAGS.includes?(arg) ||
          arg.scrub.matches?(/\A-[ak]+[nq]\z/)
      end

      # Match on a scrubbed copy: PCRE2 raises on invalid UTF-8, but the query keeps the
      # original bytes. Dotted fields (`-resp.body:x`) are part of the positional syntax.
      private def self.positional_query_negation?(arg : String) : Bool
        arg.scrub.matches?(/\A-[A-Za-z]+(?:\.[A-Za-z]+)*[:~]/)
      end

      # Refuse the positionals a LIST command was handed. A `list` takes none, but every
      # `rewriter`/`probe rules` dispatcher routes a first token starting with '-' straight to
      # its list command on the assumption that the rest are list options — so a global flag
      # written BEFORE the verb (`rewriter --project=t1 rm 1`, the ordering every other
      # `gori run` command accepts) discarded the verb AND its id, listed the rules, and exited
      # 0. A destructive mutation that silently no-ops with a SUCCESS status is the failure this
      # file's own header (see the `verb_token?` guards) calls the worst one a scripted surface
      # can have, so it becomes a usage error that names the ordering.
      private def self.refuse_list_leftovers(leftover : Array(String), sub : String,
                                             verbs : String, read_verb : String = "list") : Nil
        (msg = list_leftover_error(leftover, sub, verbs, read_verb)) && usage_abort(msg)
      end

      # The sentence `refuse_list_leftovers` aborts with, or nil to proceed. Split out so the
      # decision AND the message are spec-able — `abort` is not — and now the single seam for
      # twelve call sites, which is what makes `read_verb` belong here rather than in each of them.
      # One DELIBERATE exclusion: `cmd_probe_scan` takes a positional QL query (`gori run probe
      # [QL query]`), so a leftover there is the operator's filter, not a discarded verb. Do not
      # add this to it.
      #
      # `read_verb` is the command's OWN read verb, and a lone one is NOT refused. The guard exists
      # for "a destructive mutation that silently no-ops with a SUCCESS status" (see
      # refuse_list_leftovers above); the read verb is neither destructive nor a no-op — it is
      # precisely what this command was about to do anyway. Without this, the leading-flag route
      # turned every `<cmd> --project=X list` into a usage error, because that route hands the list
      # command its own name as a leftover (`cmd_issues` → `verb_token?("--project=X")` is false →
      # `cmd_issues_list(["--project=X", "list"])`, leftover `["list"]`). The message was
      # self-refuting too: it called `list` an unknown subcommand while listing `list` among the
      # verbs. `gori run project sandbox` passes "status" — the only one of the twelve whose read
      # verb is not spelled `list`. (A leading `--project`/`--db` is now moved past the verbs by
      # `hoist_target_flags`; any other leading flag, `--format=json list`, still takes this route.)
      #
      # Exactly one token, and exactly that word: `issues --project=X list rm 3` still names `list`
      # as the discarded-verb position, because there a real second verb followed it.
      def self.list_leftover_error(leftover : Array(String), sub : String, verbs : String,
                                   read_verb : String = "list") : String?
        return nil if leftover.empty?
        return nil if leftover.size == 1 && leftover[0] == read_verb
        "gori run #{sub}: unknown subcommand '#{leftover[0]}' — global flags go AFTER " \
        "the subcommand (`gori run #{sub} #{leftover[0]} … --project=NAME`). Verbs: #{verbs}"
      end

      # History / probe / sitemap take a positional QL, so `refuse_list_leftovers` cannot sit
      # on their list/scan command — `history host:x` is the operator's filter. A leftover
      # that IS a reserved verb is still the flag-before-verb discard: `history --project=X
      # delete 42` listed instead of deleting, `probe --project=X dismiss 5` scanned with
      # the free-text `dismiss 5`. Same sentence as `list_leftover_error`.
      #
      # A bare first word one typo from a verb (`probe isues`, `history shwo 13`) is refused too,
      # as `issues shwo` is: run as free text it answered with exit 0 and the wrong rows. A typo
      # here is one letter dropped, doubled or swapped with its neighbour (`verb_typo?`), never a
      # letter replaced: that is how a real search word sits next to a verb (`shop`/`show`,
      # `clean`/`clear`). Nor a letter added or dropped at either end: that is a plural, a
      # tense or a stem (`rule`/`rules`, `shown`/`show`, `param`/`params`, `deleted`), so a
      # real typo is an interior edit (`isues`, `parms`). Only verbs of four letters or more,
      # so `tab` is not read as `tag`.
      def self.reserved_query_verb_error(leftover : Array(String), sub : String,
                                         reserved : Array(String), verbs : String) : String?
        first = leftover.first?
        return nil unless first
        return list_leftover_error(leftover, sub, verbs) if reserved.includes?(first)
        return nil unless first.ascii_only? && first.matches?(/\A[a-z][a-z-]*\z/)
        return nil unless near = reserved.find { |v| v.size >= 4 && verb_typo?(first, v) }
        "gori run #{sub}: unknown subcommand '#{first}' — did you mean '#{near}'? " \
        "To search for it, pass -q '#{first}'. Verbs: #{verbs}"
      end

      # `word` is `verb` with one interior letter dropped or added, or two neighbours swapped.
      private def self.verb_typo?(word : String, verb : String) : Bool
        short, long = word.size < verb.size ? {word, verb} : {verb, word}
        if long.size == short.size + 1
          return false if long.starts_with?(short) || long.ends_with?(short)
          (0...long.size).any? { |i| long.delete_at(i) == short }
        elsif word.size == verb.size
          (0...word.size - 1).any? { |i| word[i] == verb[i + 1] && word[i + 1] == verb[i] && word.delete_at(i, 2) == verb.delete_at(i, 2) }
        else
          false
        end
      end

      # An id as gori prints it: every listing and receipt spells it `#58`, so the pasted form is
      # read as the number.
      # Public for the spec: every caller ends in `abort`.
      def self.id_value(v : String) : Int64?
        v.lchop('#').to_i64?
      end

      # One `what` positional naming an id (`rewriter rm <id>`, `intercept get <item-id>`):
      # missing, too many and not-a-number, each refused in the words these commands use.
      private def self.take_id(rest : Array(String), prefix : String, what : String, noun : String) : Int64
        usage_abort "#{prefix}: missing #{what}" if rest.empty?
        usage_abort "#{prefix}: too many arguments (expected one #{what})" if rest.size > 1
        id_value(rest[0]) || usage_abort("#{prefix}: invalid #{noun} '#{rest[0]}'")
      end

      # The `<id>` positional of `retest`/`evidence` verbs: too many, absent, then `parse_id`.
      private def self.require_positional_id(positional : Array(String), cmd : String,
                                             noun : String, parse_cmd : String) : Int64
        usage_abort "#{cmd}: too many arguments (expected one <#{noun}>, got: #{positional.join(" ")})" if positional.size > 1
        v = positional.first?
        usage_abort "#{cmd}: <#{noun}> is required" if v.nil?
        parse_id(v, parse_cmd, "<#{noun}>")
      end

      # An integer id out of a flag value or positional (`--issue`, `<id>`).
      private def self.parse_id(v : String, cmd : String, flag : String) : Int64
        id_value(v) || usage_abort("#{cmd}: invalid #{flag} #{v.inspect} (expected an integer)")
      end

      private def self.take_flow_id(rest : Array(String), sub : String) : Int64
        usage_abort "gori run #{sub}: missing <flow-id>" if rest.empty?
        usage_abort "gori run #{sub}: too many arguments (expected one <flow-id>, got: #{rest.join(" ")})" if rest.size > 1
        parse_flow_id(rest[0], "gori run #{sub}")
      end

      private def self.parse_flow_id(v : String, cmd : String = "gori run") : Int64
        id_value(v) || usage_abort "#{cmd}: invalid flow id '#{v}'"
      end

      private def self.parse_port(v : String) : Int32
        n = v.to_i?
        abort "gori run: invalid --port '#{v}' (expected 0-65535)" unless n && 0 <= n <= 65535
        n
      end

      # `--origin URL` (`sitemap params` / `sitemap export`, #1371) → {host, scheme, port}: one
      # Sitemap root, as `gori run sitemap --format json`'s `origin` prints it. Parsed by
      # `Settings.parse_origin` — http/https and a host required, the scheme's default port
      # filled in — so `https://h` and `https://h:443` name one origin. Refuses a `--host` beside
      # it rather than choosing between two answers. With neither, the host (or nothing) alone.
      private def self.resolve_origin_flag(sub : String, host : String?, origin : String?) : {String?, String?, Int32?}
        return {host, nil, nil} unless raw = origin
        abort "gori run #{sub}: pass --host or --origin, not both (--origin names the host too)" if host
        parts = Settings.parse_origin(raw)
        abort "gori run #{sub}: invalid --origin #{raw.inspect} (expected http(s)://host[:port])" unless parts
        scheme, h, port = parts
        {h, scheme, port}
      end

      private def self.parse_count(v : String, flag : String? = nil) : Int32
        n = v.to_i?
        usage_abort "gori run: invalid #{flag || "count"} '#{v}' (expected a positive integer)" unless n && n > 0
        n
      end

      # A single-valued flag given twice: the parser kept the last one in silence, so
      # `history delete -q A -q B` deleted B's matches. Refused, like a repeated `--project`.
      private def self.once(prev : String?, v : String, flag : String) : String
        usage_abort "gori run: #{flag} is given twice — pass it once" if prev
        v
      end

      # Two flags for one setting that disagree (`--http1 --http2`): refused, not last-wins.
      private def self.agree(prev : Bool?, v : Bool, flags : String) : Bool
        usage_abort "gori run: #{flags} disagree — pass one" if !prev.nil? && prev != v
        v
      end

      # …and for a choice of more than two (`:h1`/`:h2`/`:h3`): the same rule.
      private def self.agree(prev : Symbol?, v : Symbol, flags : String) : Symbol
        usage_abort "gori run: #{flags} disagree — pass one" if !prev.nil? && prev != v
        v
      end

      # The one protocol choice a send names: `--http1`, `--http2` or `--http3`, as `:h1`,
      # `:h2` or `:h3` (nil when none was named). Two different ones are refused by `agree`.
      PROTOCOL_FLAGS = "--http1/--http2/--http3"

      # The transport `{http2, http3}` a send uses: the protocol the operator named, else its
      # seed's (a saved session's columns, a captured flow's version, a curl command's flag).
      # A named protocol overrides the seed in every direction. Never both true: HTTP/3 wins
      # a seed that somehow holds both.
      def self.transport(forced : Symbol?, seed_http2 : Bool, seed_http3 : Bool) : {Bool, Bool}
        case forced
        when :h1 then {false, false}
        when :h2 then {true, false}
        when :h3 then {false, true}
        else          {seed_http2 && !seed_http3, seed_http3}
        end
      end

      # The `[H1]` / `[H2]` / `[H3]` label of a saved session or run.
      def self.protocol_label(http2 : Bool, http3 : Bool) : String
        http3 ? "H3" : (http2 ? "H2" : "H1")
      end

      # "30s" / "5m" / "1h" / bare seconds → a Time::Span.
      private def self.parse_duration(v : String) : Time::Span
        # .scrub for the same reason as `prepare_query_args` above: `--for $'\xff'` is a
        # PCRE2 UTF-8 error, not a match failure, and it escaped to `main`. A scrubbed byte
        # is U+FFFD, which no digit class accepts, so junk still lands on the abort below —
        # which keeps printing the raw `v` the operator typed.
        m = v.scrub.match(/\A(\d+)(s|m|h)?\z/)
        abort "gori run: invalid duration '#{v}' (use e.g. 30s, 5m, 1h)" unless m
        # .to_i? (not .to_i): the regex permits arbitrarily many digits, so a value
        # like 99999999999999999999 would overflow Int32 and crash with an unhandled
        # ArgumentError. Treat an out-of-range duration as a clean usage error.
        n = m[1].to_i? || abort("gori run: --for '#{v}' is out of range")
        abort "gori run: --for must be greater than 0 (got '#{v}')" if n == 0
        # `n.hours` / `n.minutes` build a Span in nanoseconds. An Int32-fitting value
        # like 2562048h still overflows Int64 and wraps to a tiny/negative sleep.
        unit_ns = case m[2]?
                  when "m" then 60_000_000_000_i64
                  when "h" then 3_600_000_000_000_i64
                  else          1_000_000_000_i64
                  end
        abort "gori run: --for '#{v}' is out of range" if n.to_i64 > Int64::MAX // unit_ns
        Time::Span.new(nanoseconds: n.to_i64 * unit_ns)
      end

      # `--wordlist` on mine/discover names ONE list (the plan takes one). A second used to
      # replace the first unsaid; it is refused, pointing at the catalog that merges lists.
      private def self.one_wordlist(prev : String?, v : String, cmd : String) : String
        abort "#{cmd}: --wordlist takes one list — combine several with `gori run wordlist save`" if prev
        v
      end

      # `--format=FMT` and, when `json` is one of `allowed`, its `--json` alias (#1386), on one
      # parser. The alias existed on `notify` alone, so `project list --json` was an unknown
      # option; registering both here is what keeps it on every command that takes `--format`.
      # `spec/cli/run/format_flag_spec.cr` fails on a bare `p.on("--format=…")` that bypasses
      # it. A command whose `--format` does not offer `json` gets no `--json` (it would only
      # ever refuse). `refused` = a {format, note} pair: the note follows the refusal of that
      # one format, naming where it does exist (`RAW_ROUTE`).
      private def self.format_flag(p : OptionParser, allowed : Array(Symbol), help : String,
                                   refused : {Symbol, String}? = nil, &set : Symbol ->) : Nil
        p.on("--format=FMT", help) { |v| set.call(parse_format(v, allowed, refused)) }
        p.on("--json", "Same as --format=json") { set.call(:json) } if allowed.includes?(:json)
      end

      # `-y`/`--yes` on a delete that asks for no confirmation: accepted and ignored, so a script
      # can pass it to every delete (a dozen of them require it). It never adds a requirement.
      private def self.yes_flag(p : OptionParser) : Nil
        p.on("-y", "--yes", "Accepted and ignored (this delete asks no confirmation)") { }
      end

      # A flag that belongs to a sibling command: refused like any unknown one, but naming the
      # command that takes it instead of the nearest spelling here. It has no row in `--help`.
      private def self.sibling_flag(p : OptionParser, prefix : String, flag : String, &hint : String -> String) : Nil
        p.on("#{flag}=VALUE", "") do |v|
          usage_abort "#{prefix}: unknown option: #{flag} — #{hint.call(Output.term_safe(v))}\n" \
                      "Run '#{prefix} --help' for its options."
        end
        p.@flags.pop
      end

      # `--project=NAME` / `--db=PATH`, the two ways a command names its project. A class and
      # not a record because OptionParser fills it in from callbacks.
      class ProjectFlags
        property name : String? = nil
        property db : String? = nil
      end

      # Register the pair, worded for what the command does to the project (`read`, `update`).
      private def self.project_options(p : OptionParser, proj : ProjectFlags, verb : String) : Nil
        p.on("--project=NAME", "Project to #{verb} (#{DEFAULT_PROJECT_HELP})") { |v| proj.name = once(proj.name, v, "--project") }
        p.on("--db=PATH", "Explicit SQLite db file to #{verb}") { |v| proj.db = once(proj.db, v, "--db") }
      end

      # `--sse-events=N` / `--sse-time=SEC` (#1631): when to stop reading an event-stream
      # response. An absent flag takes the command's default, and 0 switches that axis off —
      # the same reading as MCP `sse_max_events` / `sse_max_ms` (`Repeater::StreamBound.resolve`).
      class SseFlags
        property events : Int64? = nil
        property time : Time::Span? = nil

        def bound(default : Repeater::StreamBound) : Repeater::StreamBound?
          Repeater::StreamBound.resolve(events, time, default)
        end
      end

      private def self.sse_options(p : OptionParser, sse : SseFlags, default : Repeater::StreamBound) : Nil
        p.on("--sse-events=N", "Event stream (text/event-stream): stop reading after N events " \
                               "(default #{default.max_events}; 0 = no limit)") { |v| sse.events = parse_nonneg(v, "--sse-events").to_i64 }
        p.on("--sse-time=SEC", "Event stream: stop reading after SEC seconds of streaming " \
                               "(default #{default.max_time.try(&.total_seconds.to_i)}; 0 = no limit)") { |v| sse.time = parse_nonneg(v, "--sse-time").seconds }
      end

      # Build a parser, let the command register its flags, then add the tail every command
      # shares and parse `args`. Returns the positionals, BOTH halves of `unknown_args`: a word
      # after `--` arrives in the second, and dropping it was a bug here once. `-h` is added
      # after the command's own flags, so `--help` still lists it last. `invalid_option` and
      # `missing_option` are not optional: OptionParser's defaults RAISE, straight past
      # `CLI.run` (rescues a broken pipe and Gori::Error) to `main`, which
      # prints a Crystal backtrace instead of a one-line refusal
      # (spec/cli/run/option_parser_missing_option_spec.cr).
      private def self.parse_args(args : Array(String), prefix : String, & : OptionParser ->) : Array(String)
        positional = [] of String
        option_parser(prefix) do |p|
          yield p
          p.unknown_args { |before, after| positional = before + after }
        end.parse(args)
        positional
      end

      # One thing, two names across sibling commands: a parser that has the first also takes the
      # second. Both names mean the same wherever either exists, so neither can be missing from
      # a new command. A flag whose MEANING differs per command (`--header`, `-n`) stays out.
      FLAG_ALIASES = {
        {"--insecure-upstream", "--insecure"},
        {"--request-file", "--request"},
        {"--request", "--request-file"},
        {"--unsafe-methods", "--unsafe"},
        {"--unsafe", "--unsafe-methods"},
        {"--show-values", "--include-sensitive"},
      }

      # `parse_args`'s parser, unparsed, for a command that keeps it whole (to print as its
      # usage, or to sink `unknown_args` its own way). `CLI.option_parser`, with the prefix
      # on the missing-value refusal as every `gori run` message carries it.
      private def self.option_parser(prefix : String, & : OptionParser ->) : OptionParser
        CLI.option_parser(prefix, "#{prefix}: ", on_error: ->(message : String) { usage_abort(message) }) do |p|
          yield p
          FLAG_ALIASES.each { |(flag, name)| CLI.alias_flag(p, name, flag) }
        end
      end

      # A sender's way to the exact response bytes, which only `show` prints (`--format raw`).
      RAW_ROUTE = "exact response bytes: add --record-history, then `gori run show <flow-id> --format raw`"

      private def self.parse_format(v : String, allowed : Array(Symbol), refused : {Symbol, String}? = nil) : Symbol
        sym = format_name(v) || usage_abort "gori run: unknown --format '#{v}'"
        unless allowed.includes?(sym)
          note = refused.try { |(f, n)| " — #{n}" if f == sym }
          usage_abort "gori run: --format #{v} not valid here (use #{allowed.join("|")})#{note}"
        end
        sym
      end

      private def self.format_name(v : String) : Symbol?
        case v.downcase
        when "text"                         then :text
        when "json"                         then :json
        when "jsonl"                        then :jsonl
        when "raw"                          then :raw
        when "har"                          then :har
        when "curl"                         then :curl
        when "python"                       then :python
        when "fetch"                        then :fetch
        when "go"                           then :go
        when "httpie"                       then :httpie
        when "csrf", "csrf-poc", "csrf_poc" then :csrf
        when "transcript"                   then :transcript
        when "paths"                        then :paths
        when "markdown", "md"               then :markdown
        when "sarif"                        then :sarif
        when "nuclei"                       then :nuclei
        when "names"                        then :names
        when "urls"                         then :urls
        end
      end

      private def self.display_body(head : Bytes?, body : Bytes?) : Bytes?
        decode_body(head, body)[0]
      end

      # Decode a Content-Encoding/Transfer-Encoding body for display, returning the
      # bytes plus whether any decoding actually happened. When `true`, the bytes no
      # longer match the message's Content-Encoding/Content-Length headers — the JSON
      # output surfaces this as `body_decoded` so scripts aren't misled. (`--format
      # raw` still emits the exact wire bytes.)
      private def self.decode_body(head : Bytes?, body : Bytes?) : {Bytes?, Bool}
        decoded, _ = Proxy::Codec::ContentDecode.decode(head, body)
        decoded ? {decoded, true} : {body, false}
      end

      private def self.scrub(bytes : Bytes?) : String?
        bytes ? String.new(bytes).scrub : nil
      end

      # How much of a message BODY an output prints — `--headers-only` / `--max-body` (#1119).
      # A 146 KB JSON answer used to be dumped whole into the terminal on every `repeater send`,
      # with redirecting to a file and grepping it as the only way to read the status line.
      #
      # `omit` drops the body and `max` keeps a prefix; both leave a marker naming the full size,
      # because a cut body must never read as a SHORT one. What is capped is the DECODED body the
      # output shows (de-chunked, inflated), so the size in the marker is the one a reader of an
      # uncut dump would have seen. The wire bytes are untouched: this is display only, and a
      # `--record-history` flow or a stored session response still holds the whole message.
      record BodyCap, max : Int32? = nil, omit : Bool = false do
        def whole? : Bool
          max.nil? && !omit
        end

        # How the flag is named in a marker, so the reader knows the cut was asked for.
        def flag : String
          omit ? "--headers-only" : "--max-body"
        end
      end

      # `-d` and `-b` mean what they mean to curl (#1383): `-b` was the BODY here, so a curl
      # user's `-b 'sid=1'` went out as a body on a GET and nothing said so.
      SEND_DATA_HELP = "Request body, as curl's -d: repeat to join with '&'; POST unless -X names a method, and " \
                       "Content-Type: application/x-www-form-urlencoded unless a -H names one. $ENV.KEY tokens " \
                       "expand (see --verbatim)"
      SEND_COOKIE_HELP = "Cookie 'name=value', as curl's -b: repeat to join them into ONE Cookie header. A value " \
                         "with no '=' (a cookie-jar file to curl) is refused"
      # A flow or session replay keeps its captured method, so its `-d` only replaces the body.
      REPLAY_DATA_HELP = "Request body override (curl's -d); the Content-Length is re-framed over it. $ENV.KEY " \
                         "tokens expand (see --verbatim)"
      REPLAY_COOKIE_HELP = "Cookie 'name=value' (curl's -b), replacing the stored Cookie header; repeat to join " \
                           "them into one. A value with no '=' (a cookie-jar file to curl) is refused"
      APPLY_RULES_HELP = "Run the project's enabled Match & Replace rules (REQUEST side) over the request before " \
                         "sending, as the live proxy would (default: off — a direct send is byte-exact)"
      HEADERS_ONLY_HELP = "Print the status line and headers only: the body is replaced by one line naming its " \
                          "size (--format json keeps the body's encoding and size, adds omitted:true)"
      MAX_BODY_HELP = "Print at most BYTES of the decoded body, then a marker naming the full size " \
                      "(--format json: text/base64 hold the prefix, size the total, shown_size the prefix)"

      # nil when the pair is usable; the sentence to refuse with otherwise. One says "no body"
      # and the other "this much body", and quietly honouring either one is a guess about which
      # the operator meant. Split from the abort so a spec can drive it.
      def self.body_cap_error(headers_only : Bool, max_body : Int32?) : String?
        return nil unless headers_only && max_body
        "--headers-only and --max-body cannot be combined — --headers-only prints no body at all"
      end

      private def self.body_cap(headers_only : Bool, max_body : Int32?, prefix : String) : BodyCap
        if err = body_cap_error(headers_only, max_body)
          abort "#{prefix}: #{err}"
        end
        headers_only ? BodyCap.new(omit: true) : BodyCap.new(max: max_body)
      end

      # The first `max` bytes of `bytes`, backed off so the cut never lands inside a UTF-8
      # sequence (at most three continuation bytes): a prefix ending mid-codepoint would render
      # as U+FFFD in text and flip a valid JSON body to `encoding: base64` for no reason the
      # reader could see. A non-UTF-8 body loses at most three bytes of prefix to the same rule,
      # and the marker counts what was actually shown.
      def self.body_prefix(bytes : Bytes, max : Int32) : Bytes
        return bytes if bytes.size <= max
        cut = max
        back = 0
        while back < 3 && cut > 0 && (bytes[cut] & 0xC0_u8) == 0x80_u8
          cut -= 1
          back += 1
        end
        bytes[0, cut]
      end

      # The CLI counterpart of MCP's Serialize.emit_body (src/gori/mcp/serialize.cr)
      # — same object shape ({encoding, size, truncated, text|base64, binary?,
      # wire_truncated?, note?}) so a script gets a consistent contract whether it
      # reads `gori mcp` or `gori run … --format json`. UNCLIPPED unless the operator asked:
      # unlike MCP (which caps at MAX_TEXT/MAX_B64 for an LLM's context window), the CLI is read
      # by a script that expects the whole value, so only `cap` (`--max-body` /
      # `--headers-only`) shortens it. A capped body keeps `size` as the WHOLE decoded size and
      # adds `shown_size` for the prefix; `truncated` is then true, as it is on MCP for any cut.
      private def self.emit_body_json(j : JSON::Builder, field_name : String, head : Bytes?, body : Bytes?,
                                      wire_truncated : Bool, cap : BodyCap = BodyCap.new,
                                      source_size : Int64? = nil, include_sensitive : Bool = true) : Nil
        if body.nil? || body.empty?
          j.field field_name, nil
          return
        end
        decoded, note, complete = Proxy::Codec::ContentDecode.decode_full(head, body)
        bytes = decoded || body
        shown = (max = cap.max) ? body_prefix(bytes, max) : bytes
        cut = shown.size < bytes.size
        valid = Utf8.valid?(shown)
        j.field field_name do
          j.object do
            if valid
              j.field "encoding", "text"
            else
              j.field "encoding", "base64"
              j.field "binary", true
            end
            j.field "size", bytes.size
            # The whole body's wire size when the capture cap cut it — `size` is only what was
            # stored. Same field, same rule as MCP `get_flow`'s body object.
            j.field "source_size", source_size if source_size
            emit_body_payload_json(j, shown, valid, cut, wire_truncated, cap.omit)
            j.field "wire_truncated", true if wire_truncated
            j.field "note", note if note
            # A coding that stopped mid-stream. Distinct from `truncated`/`wire_truncated`,
            # which are about the CAPTURE cap: this one says the decoder never reached the
            # end of the encoded stream, so the text/base64 above is a prefix of what the
            # origin meant to send. Silence here read as "decoded: gzip, all of it".
            j.field "decode_truncated", true unless complete
            # The chunked message's TRAILER fields, which neither the de-chunked body nor the
            # rendered head carries. MCP's shape; the CLI's values stay unredacted unless the
            # caller withholds credentials (`repeater show`, #1809).
            MCP::Serialize.emit_trailers(j, head, body, include_sensitive: include_sensitive)
          end
        end
      end

      # The bytes half of a body object: the text or base64 (with `shown_size` when `--max-body`
      # cut it), or — `--headers-only` — nothing but `omitted`, MCP's `body_mode: none` shape.
      private def self.emit_body_payload_json(j : JSON::Builder, shown : Bytes, valid : Bool, cut : Bool,
                                              wire_truncated : Bool, omit : Bool) : Nil
        if omit
          j.field "omitted", true
          j.field "truncated", wire_truncated
          return
        end
        j.field "shown_size", shown.size if cut
        j.field "truncated", wire_truncated || cut
        if valid
          j.field("text") { j.string(&.write(shown)) }
        else
          j.field "base64", Base64.strict_encode(shown)
        end
      end

      # `body` is the DECODED body (de-chunked/inflated) that the operator reads; `wire_body`
      # is the stored wire form the trailers still live in, and is optional only because a
      # caller with no chunked wire form has nothing to pass. `cap` is `--headers-only` /
      # `--max-body` (see `BodyCap`): the marker it leaves goes on STDOUT, in the body's place,
      # because a script reading the dump has to be able to tell a cut body from a short one.
      # `exact` names the way to the body's exact bytes on THIS command: `history show` has
      # `--format raw`, a send or repeater run only `--format json` (#1708).
      private def self.print_message_text(head : Bytes?, body : Bytes?, wire_body : Bytes? = nil,
                                          cap : BodyCap = BodyCap.new,
                                          exact : String = "--format raw for exact bytes, or view hex",
                                          include_sensitive : Bool = true) : Nil
        # Neutralize ANSI/OSC/CSI escapes in captured (attacker-controlled) head/body
        # before writing to the live terminal; `binary_body?` only sniffs for NUL, so an
        # escape-only payload would otherwise pass through. `--format raw` stays exact.
        STDOUT.puts(CLI::Output.term_safe_multiline(String.new(head || Bytes.empty).scrub).rstrip)
        if body && !body.empty?
          STDOUT.puts ""
          if cap.omit
            STDOUT.puts "[body omitted by --headers-only: #{body.size} bytes]"
          elsif binary_body?(body)
            STDOUT.puts "[binary body, #{body.size} bytes — use #{exact}]"
          else
            shown = (max = cap.max) ? body_prefix(body, max) : body
            STDOUT.puts(CLI::Output.term_safe_multiline(String.new(shown).scrub))
            if shown.size < body.size
              STDOUT.puts "[… truncated by --max-body: showing #{shown.size} of #{body.size} bytes]"
            end
          end
        end
        # The decode note describes the body text, so it goes with it; trailers are header
        # fields the origin sent after the body, and stay under --headers-only too.
        print_decode_note(head, wire_body) unless cap.omit
        print_trailers_text(head, wire_body, include_sensitive)
      end

      # Name the derivation under a body that IS one. The text view prints a de-gzipped,
      # de-chunked body under a head that still says `Content-Encoding: gzip` /
      # `Transfer-Encoding: chunked` / a Content-Length that no longer matches, and said
      # nothing about it — while `--format json` and MCP both emit the same fact as `note`.
      # A truncated stream is the case that matters most: the note is where "(stream
      # truncated)" lands, so text and JSON now agree that the decode did not finish.
      private def self.print_decode_note(head : Bytes?, wire_body : Bytes?) : Nil
        return if wire_body.nil? || wire_body.empty?
        _, note = Proxy::Codec::ContentDecode.decode(head, wire_body)
        return unless note
        STDOUT.puts ""
        STDOUT.puts "[note] #{CLI::Output.term_safe(note)}"
      end

      # Trailers under their own heading, after the body. The decoded text view drops
      # everything past the terminating 0-chunk, so a trailer the origin really sent showed
      # up in neither the head nor the body. Labelled, never merged into the head: whether
      # the far side treats a trailer as a header is the test.
      private def self.print_trailers_text(head : Bytes?, wire_body : Bytes?, include_sensitive : Bool = true) : Nil
        trailers = Proxy::Codec::ContentDecode.trailers(head, wire_body)
        return if trailers.empty?
        STDOUT.puts ""
        STDOUT.puts "--- trailers ---"
        trailers.each do |(name, value)|
          value = Redact.mask(value) if !include_sensitive && Redact.sensitive_header?(name)
          STDOUT.puts(CLI::Output.term_safe_multiline("#{name}: #{value}".scrub))
        end
      end

      # `.scrub` only fixes invalid UTF-8 byte sequences — it does NOT strip control
      # bytes, so a binary body (e.g. a PNG/NUL-laden blob) would otherwise dump raw
      # control bytes (NUL/SUB/ESC/…) straight to the terminal and corrupt it. Sniff
      # for a NUL in the first 8KB, mirroring the TUI's binary-body guard.
      private def self.binary_body?(bytes : Bytes) : Bool
        n = {bytes.size, 8192}.min
        n.times { |i| return true if bytes[i] == 0u8 }
        false
      end

      # Each line through `term_safe`, as `show` prints the same bytes: a diff line is a slice
      # of a captured or remote response, and its ESC/OSC must not reach the terminal raw.
      private def self.print_diff(diff : Array(Repeater::DiffLine)) : Nil
        diff.each { |dl| puts "#{diff_prefix(dl)}#{CLI::Output.term_safe(dl.text)}" }
      end

      # A FOLDED diff (`--context`): the collapsed runs print as their own `@@ … @@` row, in
      # place, so the marker sits where the hidden lines were rather than being appended as a
      # summary the reader has to re-position by hand.
      private def self.print_folded_diff(diff : Repeater::Diff::Projection) : Nil
        diff.each do |f|
          if line = f.line
            puts "#{diff_prefix(line)}#{CLI::Output.term_safe(line.text)}"
          else
            puts "@@ #{f.hidden} unchanged lines @@"
          end
        end
      end

      private def self.diff_prefix(dl : Repeater::DiffLine) : String
        case dl.kind
        in Repeater::DiffKind::Same then " "
        in Repeater::DiffKind::Add  then "+"
        in Repeater::DiffKind::Del  then "-"
        end
      end
    end
  end
end
