require "./rule"
require "../../json_spans"

module Gori
  module Probe
    module Passive
      # A response body that IS the output of an operations or diagnostics endpoint (category
      # "infoleak"): a Prometheus scrape, Go's pprof index or expvar, nginx `stub_status`,
      # PHP-FPM status, Apache `server-status`, a Spring Boot Actuator index, a JVM heap dump.
      # Each one is recognised by the machine format its software emits, never by the path: a
      # `/metrics` that answers HTML is not one, and a pprof index mounted elsewhere still is.
      #
      # Fires on a 2xx response whose body opens with the kind's own shape, under the type that
      # software sends:
      #   * Prometheus: `text/plain` with a `version=` parameter, or `application/openmetrics-text`,
      #     opening on `# HELP`/`# TYPE`, where, within 64 lines of sample-shaped lines and
      #     comments, a sample after a `# TYPE name <type>` line is that metric (or its
      #     `_bucket`/`_sum`/`_count`/… series) with a numeric value;
      #   * Go pprof index: the `<html><head><title>/debug/pprof/</title>` opening that
      #     `net/http/pprof` writes byte for byte, plus its "full goroutine stack dump" link;
      #   * Go expvar: a JSON object opened `{\n"` (the handler's own layout) whose top level holds
      #     a `cmdline` array and a `memstats` object;
      #   * nginx `stub_status`: its exact four lines and nothing else, or Tengine's variant with
      #     the extra `request_time` column;
      #   * PHP-FPM status: its first five plain-text lines, or its `?json` form, in the order
      #     php-fpm writes them;
      #   * Apache `server-status`: both its `<title>Apache Status</title>` and its
      #     `<h1>Apache Server Status for` heading in the first KiB of an HTML page, or the `?auto`
      #     text form (httpd 2.4's server name then `ServerVersion: Apache/`, or 2.2's opening
      #     `Total Accesses:`/`BusyWorkers:` line) with its `BusyWorkers`/`IdleWorkers` pair and a
      #     `Scoreboard:` line;
      #   * Spring Boot Actuator index: a JSON object whose only member is `_links`, whose `self`
      #     link carries `"templated":false` (Spring Boot 2+ writes it on every link; Spring
      #     HATEOAS omits it when false), listing at least two known endpoint ids, Spring Cloud's
      #     included, at `self.href + "/" + id`, one of them beyond the `health` and `info` a
      #     default install exposes;
      #   * Spring Boot Actuator request history, mappings, beans, conditions, threads, loggers and metrics:
      #     the opening members of each, under the media type only an actuator sends
      #     (`application/vnd.spring-boot.actuator…`). `env` and `configprops` are `exposed_config`'s;
      #   * HAProxy statistics: its `<title>` in the first KiB of an HTML page and its "Statistics
      #     Report for pid" line, or the header line of the `;csv` form;
      #   * Apache `server-info`: its `<title>` and `<h1>` in the first KiB;
      #   * JVM heap dump: the HPROF magic at byte 0 (`JAVA PROFILE 1.0.x`, NUL, an identifier
      #     size of 4 or 8).
      #
      # Refuses: an HTML page quoting any of these (it fails the type or the opening bytes), a
      # HAL API whose `_links` are not actuator ids, a cut-short JSON document, a non-2xx page that
      # echoes the path, a raw file a code host serves (`Content-Disposition: attachment` or a
      # `sandbox` CSP), a Prometheus-looking file under plain `text/plain` (a raw view carries no
      # `version=`) unless its path ends in `/metrics`, and a default actuator index listing only
      # `health`/`info`.
      #
      # "Complete" is per kind. The JSON kinds need the whole document, so a capture cut by the
      # body cap is refused. Prometheus and the HTML and text kinds are confirmed from their
      # opening lines, which a cap cannot cut. A heap dump is always larger than the cap, so its
      # magic alone decides, and only it ignores the download headers: a heap dump is the finding
      # however it is served.
      #
      # Known misses: an exporter that sends plain `text/plain` on another path, a Prometheus
      # page that opens on a sample instead of `# HELP`/`# TYPE`, expvar output larger than the
      # body cap, a gzip-wrapped heap dump without `Content-Encoding`, PHP-FPM's `?html`/`?xml`
      # forms, Go's goroutine text dumps, the pprof profiles themselves, and an actuator index
      # exposing a single endpoint (a links-only HAL root looks the same), and Spring Boot 1.x's
      # discovery page (its links sit at the root, not under `self`, and it predates the
      # `templated` member). Apache `server-status`
      # is also asked for by the active `exposed_files_active`, which reports it here.
      # A public code host or paste site serving that fixture as a raw view is not the
      # operator's deployment: `code_host?` leaves those hosts alone. A self-hosted forge is
      # an ordinary host and is still reported.
      #
      # P6: this reads every texty 2xx body. Dispatch is on the first byte after an optional BOM
      # and whitespace, so a body that is none of these costs one comparison, and an HTML page
      # (the `<` branch) a scan of its first KiB.
      class OpsEndpoint < Rule
        record Kind, label : String, severity : Store::Severity

        # Severity follows what the endpoint hands over. A heap dump holds the process's memory,
        # live credentials and session tokens included. pprof and expvar print the command line
        # (flags often carry secrets) and pprof serves full goroutine stacks and on-demand CPU
        # profiles that load the process. server-status lists client addresses and request lines.
        # An actuator index past `health`/`info` maps endpoints that are reachable; one that adds
        # only metrics endpoints rates as the metrics page it points at. Metrics and FPM status
        # describe the deployment; stub_status is five counters.
        PROMETHEUS = Kind.new("Prometheus metrics", Store::Severity::Low)
        PPROF      = Kind.new("Go pprof index", Store::Severity::Medium)
        EXPVAR     = Kind.new("Go expvar", Store::Severity::Medium)
        NGINX      = Kind.new("nginx stub_status", Store::Severity::Info)
        PHP_FPM    = Kind.new("PHP-FPM status", Store::Severity::Low)
        APACHE     = Kind.new("Apache server-status", Store::Severity::Medium)
        ACTUATOR   = Kind.new("Spring Boot Actuator index", Store::Severity::Medium)
        # An index whose endpoints beyond `health`/`info` are all in ACTUATOR_METRICS_IDS.
        ACTUATOR_METRICS = Kind.new("Spring Boot Actuator index", Store::Severity::Low)
        HEAP_DUMP        = Kind.new("JVM heap dump", Store::Severity::High)
        # Every backend with its address and state; the module list with the paths of the configuration.
        HAPROXY     = Kind.new("HAProxy statistics", Store::Severity::Medium)
        APACHE_INFO = Kind.new("Apache server-info", Store::Severity::Medium)

        # The history leaves the `Cookie` and `Authorization` headers out unless it was told to keep them.
        REQUESTS             = Kind.new("Spring Boot Actuator request history", Store::Severity::Medium)
        REQUESTS_CREDENTIALS = Kind.new("Spring Boot Actuator request history with credentials", Store::Severity::High)
        class_getter kept_credentials : Regex { Utf8.tolerant(/"(?:cookie|authorization)"\s*:\s*\[\s*"[^"*]/i) }

        # What an actuator endpoint opens on.
        class_getter actuator_answers : Array({Regex, Kind}) do
          name = %q("(?:[^"\\]|\\.){1,255}"\s*:\s*)
          [
            {/\A\s*\{\s*"(?:exchanges|traces)"\s*:\s*\[/, REQUESTS},
            {/\A\s*\{\s*"contexts"\s*:\s*\{\s*#{name}\{\s*"mappings"\s*:/, Kind.new("Spring Boot Actuator mappings", Store::Severity::Medium)},
            {/\A\s*\{\s*"contexts"\s*:\s*\{\s*#{name}\{\s*"beans"\s*:\s*\{\s*#{name}\{\s*"(?:aliases|scope|type)"/,
             Kind.new("Spring Boot Actuator beans", Store::Severity::Medium)},
            {/\A\s*\{\s*"contexts"\s*:\s*\{\s*#{name}\{\s*"positiveMatches"\s*:/, Kind.new("Spring Boot Actuator conditions", Store::Severity::Medium)},
            {/\A\s*\{\s*"threads"\s*:\s*\[\s*\{\s*"threadName"/, Kind.new("Spring Boot Actuator thread dump", Store::Severity::Medium)},
            {/\A\s*\{\s*"levels"\s*:\s*\[[^\]]{0,255}\]\s*,\s*"loggers"\s*:/, Kind.new("Spring Boot Actuator loggers", Store::Severity::Medium)},
            # Their names alone, each of which is the path of its values.
            {/\A\s*\{\s*"names"\s*:\s*\[\s*"[\w.\-]{1,100}"/, Kind.new("Spring Boot Actuator metrics", Store::Severity::Low)},
          ].map { |(opening, kind)| {Utf8.tolerant(opening), kind} }
        end

        TITLE = "Operations or diagnostics endpoint exposed"

        def info : RuleInfo
          RuleInfo.new("ops_endpoint_exposed", "Operations endpoint exposed",
            "Detects operations and diagnostics output served to clients by its machine format: " \
            "Prometheus metrics, Go pprof and expvar, nginx stub_status, PHP-FPM status, Apache " \
            "server-status and server-info, HAProxy statistics, Spring Boot Actuator endpoints, and " \
            "JVM heap dumps.",
            Category::INFOLEAK)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          return unless text = ctx.body_text
          return unless kind = OpsEndpoint.kind(text, ctx.ct_low) || plain_metrics(ctx, text)
          return if OpsEndpoint.code_host?(ctx.host)
          return if kind != HEAP_DUMP && OpsEndpoint.user_file?(resp.headers)
          acc << Detection.new("ops_endpoint_exposed", Category::INFOLEAK, ctx.host, ctx.url,
            TITLE, kind.severity, kind.label, ctx.fid)
        end

        # An exporter that writes the format itself and sends it as mere text or names no type, at the path a
        # scraper asks for by default.
        private def plain_metrics(ctx : Context, text : String) : Kind?
          return nil unless ctx.ct_low.nil? || Gori::MediaType.essence(ctx.ct_low).in?("text/plain", "application/octet-stream")
          PROMETHEUS if ctx.req.target.partition('?')[0].ends_with?("/metrics") && OpsEndpoint.prometheus?(text)
        end

        # Which endpoint `text` is the output of, judged by its format and `ct_low` (the
        # Content-Type, downcased). Shared with the active `exposed_files_active` and `ops_endpoints_active`.
        def self.kind(text : String, ct_low : String?) : Kind?
          if ct_low.try(&.starts_with?(ACTUATOR_TYPE)) && (answer = actuator_answers.find(&.[0].matches?(text)))
            return answer[1] == REQUESTS && kept_credentials.matches?(text) ? REQUESTS_CREDENTIALS : answer[1]
          end
          kind = format_of(text)
          return kind if kind && sent_as?(kind, ct_low)
          APACHE if plain?(ct_low) && apache_auto?(text)
        end

        ACTUATOR_TYPE = "application/vnd.spring-boot.actuator"

        def self.prometheus?(text : String) : Bool
          b = text.to_slice
          prometheus?(b, lead(b))
        end

        # The endpoint whose format the body has, by its first byte.
        private def self.format_of(text : String) : Kind?
          b = text.to_slice
          i = lead(b)
          case b[i]?
          when '#'.ord then hash_kind(b, i)
          when '{'.ord then json_kind(text, b, i)
          when 'A'.ord then NGINX if OpsEndpoint.nginx_status.matches?(text)
          when 'p'.ord then PHP_FPM if OpsEndpoint.fpm_text.matches?(text)
          when 'J'.ord then HEAP_DUMP if i == 0 && hprof?(b)
          when '<'.ord then html_kind(text, b, i)
          end
        end

        private def self.hash_kind(b : Bytes, i : Int32) : Kind?
          return PROMETHEUS if prometheus?(b, i)
          HAPROXY if starts_at?(b, i, HAPROXY_CSV)
        end

        # The Content-Type that endpoint's software sends.
        private def self.sent_as?(kind : Kind, ct_low : String?) : Bool
          json = Gori::MediaType.json_document?(ct_low)
          case kind
          when PROMETHEUS                         then prometheus_type?(ct_low)
          when EXPVAR, ACTUATOR, ACTUATOR_METRICS then json
          when PHP_FPM                            then json || plain?(ct_low)
          when NGINX                              then plain?(ct_low)
          when HAPROXY                            then plain?(ct_low) || Gori::MediaType.html_document?(ct_low)
          when PPROF, APACHE, APACHE_INFO         then Gori::MediaType.html_document?(ct_low)
          else                                         true
          end
        end

        # Hosts whose job is serving somebody's repository or paste as a raw file. A fixture
        # there is the site doing that, not an operations endpoint of the host under test.
        # A suffix match covers the raw subdomains; a look-alike that merely contains the name
        # does not.
        CODE_HOSTS = %w[
          github.com githubusercontent.com gitlab.com bitbucket.org
          pastebin.com paste.ee dpaste.com dpaste.org
        ]

        def self.code_host?(host : String) : Bool
          name = host.downcase.rchop('.')
          return false if name.starts_with?('[') || name.count(':') > 1
          name = name.split(':', 2)[0]
          CODE_HOSTS.any? { |known| name == known || name.ends_with?(".#{known}") }
        end

        # A response that declares itself a downloaded or sandboxed user file: what a code host's
        # raw view or a file share sends, and what no status endpoint sends.
        def self.user_file?(headers : Proxy::Codec::HeaderList) : Bool
          return true if headers.get_all("Content-Disposition").any?(&.lstrip.downcase.starts_with?("attachment"))
          headers.get_all("Content-Security-Policy").any? do |v|
            v.split(';').any? { |d| d.strip.downcase.split(' ', 2)[0] == "sandbox" }
          end
        end

        # Anchored at the first byte and bounded, so a body that is not one fails at once.
        class_getter nginx_status : Regex { Utf8.tolerant(/\AActive connections: \d{1,20} ?\nserver accepts handled requests(?:\n ?\d{1,20} \d{1,20} \d{1,20}| request_time\n ?\d{1,20} \d{1,20} \d{1,20} \d{1,20}) ?\nReading: \d{1,20} Writing: \d{1,20} Waiting: \d{1,20} ?\n?\z/) }
        class_getter fpm_text : Regex { Utf8.tolerant(/\Apool:[ \t]+\S[^\n]{0,255}\nprocess manager:[ \t]+(?:static|dynamic|ondemand)\nstart time:[ \t]+\S[^\n]{0,63}\nstart since:[ \t]+\d{1,20}\naccepted conn:[ \t]+\d{1,20}\n/) }
        class_getter fpm_json : Regex { Utf8.tolerant(/\A\{"pool":"[^"\\]{1,256}","process manager":"(?:static|dynamic|ondemand)","start time":\d{1,20},"start since":\d{1,20},"accepted conn":\d{1,20},/) }

        # mod_status `?auto`: the worker pair and the scoreboard, each on its own line. Newer
        # 2.4 releases print a graceful-worker count between the pair.
        class_getter auto_workers : Regex { Utf8.tolerant(/(?:\A|\n)BusyWorkers: \d{1,10}\n(?:GracefulWorkers: \d{1,10}\n)?IdleWorkers: \d{1,10}\n/) }
        class_getter auto_scoreboard : Regex { Utf8.tolerant(/\nScoreboard: [_SRWKDCLGI.]{1,65535}(?:\n|\z)/) }
        AUTO_OPENINGS = {"Total Accesses: ".to_slice, "BusyWorkers: ".to_slice}
        AUTO_VERSION  = "ServerVersion: Apache/".to_slice

        PPROF_HEAD  = "<html>\n<head>\n<title>/debug/pprof/</title>".to_slice
        PPROF_DUMP  = %(<a href="goroutine?debug=2">full goroutine stack dump</a>)
        APACHE_HEAD = {"<title>Apache Status</title>".to_slice, "<h1>Apache Server Status for ".to_slice}
        INFO_HEAD   = {"<title>Server Information</title>".to_slice, "Apache Server Information</h1>".to_slice}
        HTML_WINDOW = 1024

        HAPROXY_CSV  = "# pxname,svname,".to_slice
        HAPROXY_HEAD = "<title>Statistics Report for HAProxy".to_slice
        class_getter haproxy_report : Regex { Utf8.tolerant(/<h2>Statistics Report for pid \d/) }

        PROMETHEUS_TYPES = {"counter", "gauge", "histogram", "summary", "untyped",
                            "unknown", "info", "stateset", "gaugehistogram"}
        SERIES_SUFFIXES = {"_bucket", "_sum", "_count", "_total", "_created", "_info", "_gcount", "_gsum"}

        # Every endpoint id Spring Boot ships, and Spring Cloud's.
        ACTUATOR_IDS = Set{"auditevents", "beans", "caches", "conditions", "configprops", "env",
                           "flyway", "health", "heapdump", "httpexchanges", "httptrace", "info",
                           "integrationgraph", "jolokia", "liquibase", "logfile", "loggers",
                           "mappings", "metrics", "prometheus", "quartz", "sbom",
                           "scheduledtasks", "sessions", "shutdown", "startup", "threaddump",
                           "gateway", "refresh", "restart", "pause", "resume", "features",
                           "serviceregistry", "busrefresh", "busenv", "bus-refresh", "bus-env",
                           "bindings", "channels", "archaius", "hystrix.stream"}
        ACTUATOR_DEFAULT_IDS = {"health", "info"}
        ACTUATOR_METRICS_IDS = {"metrics", "prometheus"}

        HPROF_MAGIC = "JAVA PROFILE 1.0.".to_slice

        # Where the content starts: past a UTF-8 BOM and ASCII whitespace.
        def self.lead(b : Bytes) : Int32
          i = b.size >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF ? 3 : 0
          while i < b.size && b[i].unsafe_chr.ascii_whitespace?
            i += 1
          end
          i
        end

        private def self.plain?(ct_low : String?) : Bool
          ct_low.nil? || Gori::MediaType.essence(ct_low) == "text/plain"
        end

        # A Prometheus client names its format version in the type; a raw `.txt` does not.
        private def self.prometheus_type?(ct_low : String?) : Bool
          return false unless ct_low
          type = Gori::MediaType.essence(ct_low)
          return true if type == "application/openmetrics-text"
          return false unless type == "text/plain"
          ct_low.split(';').skip(1).any? do |parameter|
            name, eq, value = parameter.partition('=')
            !eq.empty? && name.strip == "version" && !value.strip.empty?
          end
        end

        # The first line is `# HELP` or `# TYPE`, every other line is a comment or a sample, and
        # some sample is the metric the last `# TYPE` line declared. Reads at most 64 lines.
        private def self.prometheus?(b : Bytes, i : Int32) : Bool
          return false unless starts_at?(b, i, "# HELP ".to_slice) || starts_at?(b, i, "# TYPE ".to_slice)
          declared = nil
          64.times do
            break if i >= b.size
            line, i = line_at(b, i)
            next if line.empty?
            if line[0] == '#'.ord
              declared = type_name(line) || declared
              next
            end
            return false unless sample?(line)
            return true if declared && sample_of?(line, declared)
          end
          false
        end

        # The line starting at `i` without its CR LF, and where the next one starts.
        private def self.line_at(b : Bytes, i : Int32) : {Bytes, Int32}
          nl = b.index('\n'.ord.to_u8, i) || b.size
          line = b[i, nl - i]
          line = line[0, line.size - 1] if line.size > 0 && line[-1] == '\r'.ord
          {line, nl + 1}
        end

        # Any metric's sample: its name, labels and a numeric value.
        private def self.sample?(line : Bytes) : Bool
          j = 0
          while j < line.size && (line[j].unsafe_chr.ascii_alphanumeric? || line[j] == '_'.ord || line[j] == ':'.ord)
            j += 1
          end
          metric_name?(line[0, j]) && sample_of?(line, line[0, j])
        end

        # mod_status `?auto` output: an opening line of its own (2.2) or a server name and then
        # `ServerVersion: Apache/` (2.4), followed by the worker pair and the scoreboard.
        private def self.apache_auto?(text : String) : Bool
          b = text.to_slice
          first = b[0, {b.size, 257}.min].index('\n'.ord.to_u8) || return false
          return false unless AUTO_OPENINGS.any? { |o| starts_at?(b, 0, o) } || starts_at?(b, first + 1, AUTO_VERSION)
          OpsEndpoint.auto_workers.matches?(text) && OpsEndpoint.auto_scoreboard.matches?(text)
        end

        # `name` from `# TYPE name <type>`, or nil.
        private def self.type_name(line : Bytes) : Bytes?
          return unless starts_at?(line, 0, "# TYPE ".to_slice)
          rest = line[7..]
          sp = rest.index(' '.ord.to_u8) || return
          name = rest[0, sp]
          return unless metric_name?(name) && PROMETHEUS_TYPES.includes?(String.new(rest[sp + 1..]))
          name
        end

        private def self.metric_name?(name : Bytes) : Bool
          return false if name.empty? || name[0].unsafe_chr.ascii_number?
          name.all? { |c| ch = c.unsafe_chr; ch.ascii_alphanumeric? || ch == '_' || ch == ':' }
        end

        # `name[suffix][{labels}] value[ timestamp]` with a numeric value.
        private def self.sample_of?(line : Bytes, name : Bytes) : Bool
          return false unless starts_at?(line, 0, name)
          i = name.size
          if i < line.size && line[i] == '_'.ord
            suffix = SERIES_SUFFIXES.find { |s| starts_at?(line, i, s.to_slice) } || return false
            i += suffix.bytesize
          end
          i = skip_labels(line, i) if i < line.size && line[i] == '{'.ord
          return false unless i < line.size && line[i] == ' '.ord
          value = line[i + 1..]
          value = value[0, value.index(' '.ord.to_u8) || value.size]
          !value.empty? && !String.new(value).to_f?.nil?
        end

        # Past the `}` closing a label set opened at `i`, honouring quoted values; the line's end
        # when it never closes.
        private def self.skip_labels(line : Bytes, i : Int32) : Int32
          quoted = false
          i += 1
          while i < line.size
            c = line[i]
            if quoted
              i += 1 if c == '\\'.ord
              quoted = false if c == '"'.ord
            elsif c == '"'.ord
              quoted = true
            elsif c == '}'.ord
              return i + 1
            end
            i += 1
          end
          line.size
        end

        private def self.json_kind(text : String, b : Bytes, i : Int32) : Kind?
          return PHP_FPM if i == 0 && OpsEndpoint.fpm_json.matches?(text)
          return (expvar?(b) ? EXPVAR : nil) if i == 0 && starts_at?(b, 0, "{\n\"".to_slice)
          actuator(text, b, i)
        end

        private def self.expvar?(b : Bytes) : Bool
          return false unless members = JsonSpans.shallow_members(b, 1024)
          members.any? { |(k, s, _)| k == "cmdline".to_slice && b[s] == '['.ord } &&
            members.any? { |(k, s, _)| k == "memstats".to_slice && b[s] == '{'.ord }
        end

        private def self.actuator(text : String, b : Bytes, i : Int32) : Kind?
          j = i + 1
          while j < b.size && b[j].unsafe_chr.ascii_whitespace?
            j += 1
          end
          return unless starts_at?(b, j, %("_links").to_slice)
          root = JSON.parse(text).as_h? || return
          return unless root.size == 1 && (links = root["_links"]?.try(&.as_h?))
          own = links["self"]?.try(&.as_h?) || return
          return unless own["templated"]?.try(&.as_bool?) == false
          actuator_kind(links, own["href"]?.try(&.as_s?) || return)
        rescue JSON::ParseException
          nil
        end

        # The ids listed at `base/id`: at least two, one beyond the default pair; Low when the
        # rest are all metrics endpoints.
        private def self.actuator_kind(links : Hash(String, JSON::Any), base : String) : Kind?
          ids = links.keys.select { |id| ACTUATOR_IDS.includes?(id) && href(links[id]) == "#{base}/#{id}" }
          extra = ids.reject { |id| ACTUATOR_DEFAULT_IDS.includes?(id) }
          return if ids.size < 2 || extra.empty?
          extra.all? { |id| ACTUATOR_METRICS_IDS.includes?(id) } ? ACTUATOR_METRICS : ACTUATOR
        end

        private def self.href(link : JSON::Any?) : String?
          link.try(&.as_h?).try(&.["href"]?).try(&.as_s?)
        end

        private def self.html_kind(text : String, b : Bytes, i : Int32) : Kind?
          return PPROF if starts_at?(b, i, PPROF_HEAD) && text.includes?(PPROF_DUMP)
          window = b[0, {b.size, HTML_WINDOW}.min]
          return APACHE if APACHE_HEAD.all? { |needle| find?(window, needle) }
          return APACHE_INFO if INFO_HEAD.all? { |needle| find?(window, needle) }
          HAPROXY if find?(window, HAPROXY_HEAD) && OpsEndpoint.haproxy_report.matches?(text)
        end

        private def self.hprof?(b : Bytes) : Bool
          n = HPROF_MAGIC.size
          return false unless b.size >= n + 6 && starts_at?(b, 0, HPROF_MAGIC)
          b[n].unsafe_chr.ascii_number? && b[n + 1] == 0 && b[n + 2] == 0 && b[n + 3] == 0 &&
            b[n + 4] == 0 && (b[n + 5] == 4 || b[n + 5] == 8)
        end

        private def self.starts_at?(b : Bytes, i : Int32, needle : Bytes) : Bool
          i + needle.size <= b.size && b[i, needle.size] == needle
        end

        private def self.find?(window : Bytes, needle : Bytes) : Bool
          first = needle[0]
          (0..window.size - needle.size).any? { |j| window[j] == first && window[j, needle.size] == needle }
        end
      end
    end
  end
end
