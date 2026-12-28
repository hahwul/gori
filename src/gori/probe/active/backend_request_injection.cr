require "./types"
require "./differential"
require "./evidence"
require "./insertion_points"
require "./paired_rule"
require "./recent"
require "../../miner/types"
require "../../proxy/codec/http1"
require "../../static_asset"
require "../../utf8"

module Gori
  module Probe
    module Active
      # A value that the application pastes into a request of its own to an internal service, without
      # encoding it (server-side parameter pollution, secondary context). Whoever sends it can add or
      # override parameters of that request, cut off the rest of it, or walk to another endpoint.
      #
      # A delimiter of a URL, sent encoded, is just another character of the value to an application that
      # keeps it as data: no record is called `7&gq…=1`. In a pasted URL it ENDS the value, and the
      # service still sees `7`:
      #
      #   in a query          `/lookup?id=7&gq…=1`    an unknown parameter more
      #   at the end of a     `/users/7#gq…=1`        a fragment, which is not sent
      #     path              `/users/7?gq…=1`        a query
      #   inside a path       `/users/7/./orders`     a segment that means "here"
      #
      # So the page must stay as captured behind the delimiter, and change behind text that ends nothing.
      # The two values differ in one character. This is what tells the flaw from a parameter nobody reads,
      # `parseInt("7&…")`, a filter that strips punctuation, a search that splits words at it, and a page
      # that is the same for every path: to all of those both characters are one kind, for at least one of
      # the three kinds of inert text. At the end of a path both `#` and `?` have to end the value. One of
      # them alone is what a MySQL comment does, or a `split('?')`.
      #
      # The first delimiter that leaves the page alone is the one asked further, each step only while the
      # ones before it hold:
      #
      #   [delimiter, inert, inert, delimiter, delimiter, inert, captured ×3]
      #
      # Every other order is turned round, since an endpoint that alternates by itself (two nodes behind a
      # balancer, a toggle, a flood limit) would otherwise strike the three inert legs and no other.
      #
      # Targets are parameters, and the last path segment where that is an id (any, when AGGRESSIVE): a
      # router that decodes `/orders/7%23…` hands the application the same kind of value. The segment is
      # asked with `#` and `?` only, since the server itself may resolve a `/.` in its own path. So is the
      # name of a file, where a lookup that stays in its directory resolves it as well
      # (`LfiParamTraversal` asks about those). A value that is a URL or a path is not asked, as its
      # delimiters are meant to work.
      #
      # Medium, and "possible": the page shows that a delimiter works inside the value, not what the
      # service behind it allows to be changed. An application that parses the value as a URL itself, or
      # splits it at `&`, or opens a file or directory of that name, answers the same.
      class BackendRequestInjection < Rule
        MAX_PROBE_PARAMS            =  3
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # What a delimiter tried on a target looks like: the text sent in each round, and the inert text
        # beside it. `%s` is the canary and the round, which make a URL that no cache has seen.
        record Context, name : String, delimiters : {String, String, String}, inert : {String, String, String}

        # A filter that passes the delimiter and the canary behind it passes the letter too, one that
        # keeps `[\w-]` drops the mark, a parser of host names ends at the slash, and one that drops dots
        # and slashes drops the three dots, which are a name like any other in a URL.
        CONTEXTS = {
          Context.new("& adds a parameter", {"%26%s", "%26%s", "%26%s"}, {"%21%s", "x%s", "-%s"}),
          Context.new("# and ? end the path", {"%23%s", "%3F%s", "%23%s"}, {"%21%s", "x%s", "%2F%s"}),
          Context.new("/. is resolved as a path", {"%2F.", "%2F.%2F.", "%2F.%2F.%2F."},
            {"%2F-", "%2Fx%2Fx", "%2F..."}),
        }
        END_OF_PATH = {1}
        # The inert text that asks the service for another route, behind the first two that ask it for
        # another record.
        OTHER_ROUTE = {1, 2}

        ROUNDS   = 3
        CONTROLS = 3
        # Where the captured requests are among the requests of a target, behind the rounds of each context.
        CAPTURED = CONTEXTS.size * 2 * ROUNDS
        LEGS     = CAPTURED + CONTROLS
        # The first delimiters, the rest of the rounds of one of them, and the captured requests.
        MOST_SENT         = CONTEXTS.size - 1 + 2 * ROUNDS + CONTROLS
        MOST_SENT_IN_PATH = 2 * ROUNDS + CONTROLS

        # Stands for a request that is not asked of a target.
        NOT_ASKED = Bytes.empty

        PATH = "path"

        # A value whose own delimiters mean something.
        URL_LIKE = /[\/?&#]/
        # What a file name ends in, beside media and archives. Not any short word: `john.smith`,
        # `acme.com` and `v1.beta` are names of something else.
        DOCUMENT_EXT = Set{"pdf", "doc", "docx", "docm", "xls", "xlsx", "xlsm", "ppt", "pptx", "odt", "ods", "odp", "rtf",
                           "txt", "csv", "tsv", "md", "epub", "ics", "vcf", "eml", "json", "xml", "rss", "yml", "yaml",
                           "toml", "ini", "cfg", "conf", "log", "bak", "sql", "db", "dat", "html", "htm", "xhtml", "svg",
                           "css", "scss", "js", "mjs", "ts", "map", "wasm", "php", "jsp", "asp", "aspx", "tpl", "tmpl",
                           "py", "sh", "exe", "msi", "dll", "apk", "pem", "crt", "mpg", "mpeg", "3gp", "wma", "zst"}

        def info : RuleInfo
          RuleInfo.new("backend_request_injection", "Backend request injection",
            "Appends an encoded &, #, ? or /. to each query, form or JSON parameter and # or ? to an id at the end of the " \
            "path; flags a value that a URL delimiter ends while another character there changes the page.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          2..1 + MOST_SENT * MAX_PROBE_PARAMS + MOST_SENT_IN_PATH
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          method, path, slots, in_path = targets(detail, opts) || return nil
          key_string(detail, method, path, slots, in_path)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          method, path, slots, in_path = targets(detail, opts) || return nil
          captured = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          params = slots.map { |slot| Param.new(slot.loc.label, slot.name, Miner::Canary.fresh, minted: true) }
          followups = slots.each_with_index.flat_map do |(slot, i)|
            contexts = file_name?(slot.value.scrub) ? {0, 1} : {0, 1, 2}
            legs(captured, params[i].canary, contexts) do |suffix|
              InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix)}])
            end
          end.to_a
          if in_path
            params << Param.new(PATH, path.rpartition('/')[2], canary = Miner::Canary.fresh, minted: true)
            query = split_target(Proxy::Codec::Http1.parse_request_line(captured)[1])[1]
            followups.concat(legs(captured, canary, END_OF_PATH) do |suffix|
              rebuild_target(captured, nil, "#{path}#{suffix}#{"?#{query}" unless query.empty?}")
            end)
          end
          Plan.new(captured, params, key_string(detail, method, path, slots, in_path), followups, shared: 1)
        end

        private def file_name?(value : String) : Bool
          return false if value.includes?('@')
          ext = StaticAsset.extension(value) || return false
          DOCUMENT_EXT.includes?(ext) || StaticAsset::MEDIA_EXT.includes?(ext) || StaticAsset::ARCHIVE_EXT.includes?(ext)
        end

        # The requests of one target: the rounds of each context, and the captured request.
        private def legs(captured : Bytes, canary : String, contexts : Tuple, & : String -> Bytes) : Array(Bytes)
          out = Array(Bytes).new(LEGS, NOT_ASKED)
          contexts.each do |context|
            ROUNDS.times do |round|
              text = CONTEXTS[context]
              ending = "#{canary}%3D#{round + 1}"
              out[leg(context, round)] = yield text.delimiters[round].sub("%s", ending)
              out[leg(context, round, inert: true)] = yield text.inert[round].sub("%s", ending)
            end
          end
          CONTROLS.times { |i| out[CAPTURED + i] = uncached(captured) }
          out
        end

        # Where a request of a context is among those of its target: each odd round is turned round.
        private def leg(context : Int32, round : Int32, inert : Bool = false) : Int32
          2 * ROUNDS * context + 2 * round + (inert == round.even? ? 1 : 0)
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size == 1 && !(Evidence.complete?(results[0]) && (200..299).includes?(probe_status(results[0])))
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          at = results.size - 1
          return true if plan.followups[at].empty?
          target, leg = at.divmod(LEGS)
          found = context(plan, results, target)
          return found.nil? || !holds?(plan, results, target, found, ROUNDS) if leg >= CAPTURED
          context, step = leg.divmod(2 * ROUNDS)
          return !found.nil? if step.zero?
          return true unless context == found && holds?(plan, results, target, context, step // 2)
          return false if step.even?
          # The second of a round, after what the first one has to show.
          (step // 2).even? ? !like?(plan, results, target, leg - 1) : !moved?(plan, results, target, leg - 1)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          hits = plan.params.each_index.compact_map do |target|
            context = context(plan, results, target) || next
            {target, context} if holds?(plan, results, target, context, ROUNDS) && steady?(plan, results, target, context)
          end.to_a
          return [] of Detection if hits.empty?
          names = hits.map do |(target, context)|
            param = plan.params[target]
            where = param.location == PATH ? "path segment" : "#{param.location} param"
            "#{where} `#{param.name.scrub}` (#{CONTEXTS[context].name})"
          end
          target, context = hits.min_by(&.[1])
          [Detection.new("backend_request_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible backend request injection (URL delimiter acts inside a value)", Store::Severity::Medium,
            names.join(", ")[0, 120], detail.row.id, leg: at(target, leg(context, 0)))]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # {METHOD, path, slots, whether the path is a target} of a request that was served.
        private def targets(detail : Store::FlowDetail, opts : Options) : {String, String, Array(InsertionPoints::Slot), Bool}?
          return nil unless detail.row.status.try { |status| (200..299).includes?(status) }
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE).try(&.[1]) || [] of InsertionPoints::Slot
          slots = slots.reject { |slot| URL_LIKE.matches?(slot.value.scrub) }
          in_path = path_target?(detail, s.path, opts)
          {s.method, s.path, slots, in_path} unless slots.empty? && !in_path
        end

        private def path_target?(detail : Store::FlowDetail, path : String, opts : Options) : Bool
          last = path.rpartition('/')[2]
          return false if last.empty? || static_file?(detail)
          opts.aggressive || fold_ids(last) != last
        end

        private def key_string(detail : Store::FlowDetail, method : String, path : String,
                               slots : Array(InsertionPoints::Slot), in_path : Bool) : String
          key = InsertionPoints.dedup_key("backend_request_injection", detail, method, fold_ids(path), slots)
          in_path ? "#{key}|#{PATH}" : key
        end

        # Where leg `leg` of target `target` is in `results`.
        private def at(target : Int32, leg : Int32) : Int32
          1 + LEGS * target + leg
        end

        # The delimiter that left the page alone when it was first asked.
        private def context(plan : Plan, results : Array(Repeater::Result), target : Int32) : Int32?
          CONTEXTS.each_index.find { |context| like?(plan, results, target, leg(context, 0)) }
        end

        # Whether the page of leg `leg` is the captured one.
        private def like?(plan : Plan, results : Array(Repeater::Result), target : Int32, leg : Int32) : Bool
          result = results[at(target, leg)]? || return false
          Evidence.complete?(result) && page(plan, result).same?(page(plan, results[0]))
        end

        # The page of an inert leg that is not the captured one. A 502 counts: it is what an application
        # answers when the service behind it refuses.
        private def moved?(plan : Plan, results : Array(Repeater::Result), target : Int32, leg : Int32) : Differential::Page?
          result = results[at(target, leg)]? || return nil
          return nil if !Evidence.complete?(result) || PairedRule::TRANSIENT_STATUSES.includes?(probe_status(result))
          other = page(plan, result)
          other if Differential::Baseline.moved?(page(plan, results[0]), other)
        end

        # Whether each of the first `rounds` rounds told the delimiter from the inert text.
        private def holds?(plan : Plan, results : Array(Repeater::Result), target : Int32, context : Int32, rounds : Int32) : Bool
          first = nil
          (0...rounds).all? do |round|
            next false unless like?(plan, results, target, leg(context, round))
            unlike = moved?(plan, results, target, leg(context, round, inert: true)) || next false
            same = page(plan, results[at(target, leg(context, round))])
            known = known(plan, results, same)
            first ||= unlike
            known.oracle?(same, unlike) && ({context, round} == OTHER_ROUTE || refused_alike?(known, first, unlike))
          end
        end

        # One answer to every inert text: a refusal each time, in whatever words and with whichever
        # status, or one other page.
        private def refused_alike?(known : Differential::Baseline, first : Differential::Page, again : Differential::Page) : Bool
          return !again.same_outcome?(known.page) unless first.same_outcome?(known.page)
          known.one_answer?(first, again)
        end

        # Whether the captured request still gets its page.
        private def steady?(plan : Plan, results : Array(Repeater::Result), target : Int32, context : Int32) : Bool
          controls = results[at(target, CAPTURED), CONTROLS]? || return false
          return false unless controls.size == CONTROLS && controls.all? { |r| Evidence.answered?(r) }
          unlike = moved?(plan, results, target, leg(context, 0, inert: true)) || return false
          same = page(plan, results[at(target, leg(context, 0))])
          known(plan, results, same).held?(controls.map { |r| page(plan, r) }, unlike)
        end

        # The captured page, and whether a second answer that shows it has its very shape.
        private def known(plan : Plan, results : Array(Repeater::Result), same : Differential::Page) : Differential::Baseline
          base = page(plan, results[0])
          Differential::Baseline.new(base, same.same_shape?(base))
        end

        private def page(plan : Plan, result : Repeater::Result) : Differential::Page
          text = decoded_text(result)
          canaries = plan.params.map(&.canary)
          sent, echo = ECHOES.fetch(canaries) { {Utf8.tolerant(/#{canaries.join('|')}/i), echo(canaries)} }
          text = SILENT.fetch({text, canaries}) { text.gsub(echo, "") } if sent.matches?(text)
          Differential.answer(probe_status(result), result.head, text)
        end

        private ECHOES = Recent(Array(String), {Regex, Regex}).new(4)
        private SILENT = Recent({String, Array(String)}, String).new(8)

        # What was appended, as a page prints it: one character, encoded in any way or replaced, the
        # canary, and the digit behind another such character. A search page names the term it found
        # nothing for, and else both values would be told apart by that alone.
        private def echo(canaries : Array(String)) : Regex
          Utf8.tolerant(/(?:#{CHARACTER}|x)?(?:#{canaries.join('|')})(?:(?:#{CHARACTER})[123](?![0-9]))?/i)
        end

        CHARACTER = "%(?:25)*+[0-9A-F]{2}|&(?:amp;)?#?[0-9A-Za-z]{1,8};|\\\\u[0-9A-F]{4}|\\\\x[0-9A-F]{2}|[^0-9A-Za-z\\s]"
      end
    end
  end
end
