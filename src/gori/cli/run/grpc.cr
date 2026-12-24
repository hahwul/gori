require "../../protobuf/reflection"
require "../../discover/url"

# `gori run grpc` — the gRPC schema lens from the command line (#823/#827).
#
# `reflect` is the OUTBOUND half: it asks a target's `grpc.reflection.v1[alpha]` service for
# its descriptors and caches them in the project, so every flow on that target renders through
# real field names. It runs when the operator types it and never otherwise (P4), and it goes
# through the same `Gori::Outbound` gate every other active `gori run` command does — an
# out-of-scope target is refused before the dialer is reached.
#
# `schema` and `forget` touch nothing outside the project DB.
module Gori
  module CLI
    module Run
      @[Subcommand("grpc", help: [
        {"grpc reflect <url>", "Fetch a gRPC target's .proto descriptors by server reflection (ACTIVE) and cache them"},
        {"grpc schema", "What .proto schema this project loaded, and where each piece came from"},
        {"grpc forget", "Drop a cached reflection result (by target, or --all)"},
      ])]
      private def self.cmd_grpc(args : Array(String)) : Nil
        case sub = args.first?
        when "reflect"      then cmd_grpc_reflect(args[1..])
        when "schema"       then cmd_grpc_schema(args[1..])
        when "forget", "rm" then cmd_grpc_forget(args[1..])
        else
          # The read is the default — `gori run grpc` and `gori run grpc --project=x` both
          # print what is loaded, the same shape `gori run links` uses. A first token that
          # LOOKS like a verb and is not one still aborts, so a typo'd `gori run grpc reflekt`
          # says so rather than quietly listing (see `verb_token?`).
          abort "gori run grpc: unknown subcommand '#{sub}' (reflect, schema, forget/rm)" if verb_token?(sub)
          cmd_grpc_schema(args)
        end
      end

      private def self.cmd_grpc_reflect(args : Array(String)) : Nil
        db_path : String? = nil
        project_name : String? = nil
        allow_unscoped = false
        insecure = false
        timeout : Time::Span? = nil
        format = :text

        url = one_positional(args, "gori run grpc reflect", "URL") do |p|
          p.banner = "Usage: gori run grpc reflect URL\n\n" \
                     "Ask a gRPC target's server-reflection service for its descriptors and cache\n" \
                     "them in the project. `grpc.reflection.v1` is tried first, `v1alpha` second.\n" \
                     "The cache is what every later flow on this target renders through — nothing\n" \
                     "re-fetches on its own.\n\n" \
                     "URL is the target origin: https://api.test:443 (the path is ignored)."
          p.on("--project=NAME", "Project to use (#{DEFAULT_PROJECT_HELP})") { |v| project_name = once(project_name, v, "--project") }
          p.on("--db=PATH", "Explicit SQLite db file") { |v| db_path = once(db_path, v, "--db") }
          p.on("--allow-unscoped", "Send even when the target is outside the project scope") { allow_unscoped = true }
          p.on("-k", "--insecure-upstream", "Do not verify the upstream TLS certificate") { insecure = true }
          p.on("--timeout=SECONDS", "Per-operation timeout (default: the project's io timeout)") do |v|
            timeout = grpc_timeout(v) || abort("gori run grpc reflect: invalid --timeout '#{v}'")
          end
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)

        raw = url
        abort "gori run grpc reflect: a target URL is required (e.g. https://api.test:443)" if raw.nil? || raw.empty?
        parts = Gori::Discover::Url.parse(raw) ||
                abort("gori run grpc reflect: '#{raw}' is not an http(s) URL with a host")

        # The gate first, and its store separately from the one the cache is written through:
        # `project_outbound` hands its READ connection to the Outbound so the scope keeps
        # reloading, and that connection cannot take the write.
        #
        # The project is resolved ONCE: the scope that gates the fetch and the project the
        # schema is cached into must be the same one, not two reads of "most recently active".
        project = resolve_read_project(project_name, db_path)
        outbound = project_outbound(project, allow_unscoped)
        # Routed as `repeater send` and `send` route: by the resolved project's overrides, named
        # or defaulted — a defaulted one used to dial real DNS and cache that answer into it.
        overrides = (with_store(project, read_only: true) { |store| Gori::HostOverrides.load(store) } rescue nil)
        client = Gori::Protobuf::Reflection::Client.new(outbound,
          scheme: parts.scheme, host: parts.host, port: parts.port,
          verify: !insecure, timeout: timeout, overrides: overrides)
        outcome = begin
          client.fetch
        ensure
          outbound.close
        end

        if outcome.refused?
          # Same exit code and the same wording shape as every other Layer-1/2 refusal on
          # this surface: the refusal is the answer, not an error in gori.
          scope_abort("gori run grpc reflect", outcome.error.to_s)
        end

        # The WRITE store is opened only when there is something to save. A failed fetch must
        # not take the project's writer lock (#752: an idle writer next to a capturing gori is
        # the condition worth avoiding), and there is nothing to write on that path anyway.
        committed = true
        if (set = outcome.descriptor_set) && outcome.ok?
          with_store(project) do |store|
            committed = Gori::Protobuf::Schemas.adopt(store, client.target, outcome.service,
              outcome.services.size, outcome.files, set)
          end
        end

        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "target", client.target
              j.field "ok", outcome.ok?
              j.field "service", outcome.service
              j.field "version", outcome.version
              j.field "services", outcome.services
              j.field "files", outcome.files
              j.field "saved", outcome.ok? && committed
              j.field "schema", Gori::Protobuf::Schemas.status
              j.field "notes", outcome.notes
              j.field "error", outcome.error
            end
          end)
        else
          if err = outcome.error
            # The notes go to STDERR alongside the failure, not swallowed: "3 of 4 symbols
            # answered NOT_FOUND" is what turns "returned no descriptors" into something the
            # operator can act on.
            # Service names, notes and errors carry the remote server's own text.
            outcome.notes.each { |n| STDERR.puts "  ! #{CLI::Output.term_safe(n)}" }
            failed_abort("gori run grpc reflect: #{CLI::Output.term_safe(err)}")
          end
          puts "#{client.target} · #{outcome.version} · #{outcome.services.size} service(s) · #{outcome.files} descriptor file(s)"
          outcome.services.each { |s| puts "  #{CLI::Output.term_safe(s)}" }
          outcome.notes.each { |n| puts "  ! #{CLI::Output.term_safe(n)}" }
          puts "schema: #{CLI::Output.term_line(Gori::Protobuf::Schemas.status)}"
          puts "  ! not saved (project busy); it reverts when you reopen this project" unless committed
        end
        # The cached reflection is this one-shot process's only lasting effect, so a write that
        # did not commit fails the command (as `probe --persist` does), whatever it fetched.
        exit(outcome.ok? && committed ? 0 : 1)
      end

      # A positive timeout that Time::Span can represent, or nil for a clean usage refusal.
      # `String#to_f?` accepts NaN and infinities, and `Float64#seconds` raises OverflowError
      # for those and for a finite value outside Time::Span's range. That exception otherwise
      # escapes both CLI rescue layers and prints a Crystal backtrace for ordinary argv.
      def self.grpc_timeout(v : String) : Time::Span?
        n = v.to_f?
        return nil unless n && n.finite? && n > 0
        span = n.seconds
        span > Time::Span.zero ? span : nil
      rescue OverflowError
        nil
      end

      private def self.cmd_grpc_schema(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        leftover = parse_args(args, "gori run grpc schema") do |p|
          p.banner = "Usage: gori run grpc [schema]\n\n" \
                     "What .proto schema this project has loaded, and where each piece came from —\n" \
                     "a descriptor-set file, or a reflection fetch against a target.\n\n" \
                     "Or run with a subcommand:\n" \
                     "  gori run grpc reflect URL   fetch descriptors by server reflection (ACTIVE)\n" \
                     "  gori run grpc forget TARGET drop a cached reflection result (`rm` is accepted)"
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        # The flag-first route (`gori run grpc --project=X reflect …`) hands the READ command
        # the verb it discarded. Refusing it is what keeps a mutation from no-op'ing with a
        # success status — the twelfth-plus caller of the seam that exists for exactly that.
        refuse_list_leftovers(leftover, "grpc", "reflect, schema, forget/rm", "schema")

        # `open_store` already published this project's schema (`Schemas.load_project`), so
        # what is printed here is exactly what every other surface renders through.
        store = open_store(resolve_read_project(proj.name, proj.db), read_only: true)
        reflections = Gori::Protobuf::Schemas.reflections(store)
        store.close

        sources = Gori::Protobuf::Schemas.sources
        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "spec", Gori::Protobuf::Schemas.spec
              j.field "status", Gori::Protobuf::Schemas.status
              j.field "sources" do
                j.array do
                  sources.each do |src|
                    j.object do
                      j.field "origin", src.origin.to_s.downcase
                      j.field "path", src.path
                      j.field "messages", src.messages
                      j.field "methods", src.methods
                      j.field "error", src.error
                    end
                  end
                end
              end
              j.field "reflections" do
                j.array do
                  reflections.each do |r|
                    j.object do
                      j.field "target", r.target
                      j.field "service", r.service
                      j.field "fetched_at", r.fetched_at
                      j.field "services", r.services
                      j.field "files", r.files
                      j.field "bytes", r.descriptor.size
                    end
                  end
                end
              end
            end
          end)
          return
        end

        spec = Gori::Protobuf::Schemas.spec
        puts "descriptor path: #{spec.empty? ? "(#{Gori::Paths.protos_dir})" : CLI::Output.term_line(spec)}"
        puts "schema: #{CLI::Output.term_line(Gori::Protobuf::Schemas.status)}"
        if sources.empty?
          puts "no sources loaded"
          return
        end
        sources.each do |src|
          origin = src.origin.reflection? ? "reflection" : "file"
          if err = src.error
            puts "  #{Output.term_line("#{origin} #{src.path}: #{err}")}"
          else
            puts "  #{Output.term_line("#{origin} #{src.path}: #{src.messages} message(s), #{src.methods} rpc(s)")}"
          end
        end
      end

      private def self.cmd_grpc_forget(args : Array(String)) : Nil
        db_path : String? = nil
        project_name : String? = nil
        all = false
        format = :text

        target = one_positional(args, "gori run grpc forget", "TARGET") do |p|
          p.banner = "Usage: gori run grpc forget TARGET | --all\n\n" \
                     "Drop a cached reflection result. TARGET is the value `gori run grpc schema`\n" \
                     "prints (scheme://host:port). Nothing else is touched — a descriptor-set FILE\n" \
                     "is unloaded by clearing the path in Project settings."
          yes_flag(p)
          p.on("--project=NAME", "Project to use (#{DEFAULT_PROJECT_HELP})") { |v| project_name = once(project_name, v, "--project") }
          p.on("--db=PATH", "Explicit SQLite db file") { |v| db_path = once(db_path, v, "--db") }
          p.on("--all", "Forget every cached reflection target") { all = true }
          format_flag(p, [:text, :json], %(Output: text (default) | json — {"ok":true,"deleted":true,"target":…} ) +
                                         %((--all: "count":N), or the NOT_FOUND / PROJECT_BUSY failure object)) { |f| format = f }
        end

        chosen = target
        if all
          abort "gori run grpc forget: pass a TARGET or --all, not both" if chosen
        else
          abort "gori run grpc forget: a TARGET (or --all) is required" if chosen.nil? || chosen.empty?
        end

        committed = with_store(resolve_read_project(project_name, db_path)) do |store|
          known = Gori::Protobuf::Schemas.reflections(store).map(&.target)
          if (t = chosen) && !known.includes?(t)
            # A typo'd target must not print "forgotten" — that reads as "the schema is gone"
            # while the lens is still in place.
            not_found_abort("gori run grpc forget", "no cached reflection for '#{t}'#{known.empty? ? "" : " (have: #{known.join(", ")})"}", format)
          end
          saved = Gori::Protobuf::Schemas.forget(store, chosen)
          grpc_forget_report(store, chosen, known.size, saved, format)
          saved
        end
        exit 1 unless committed
      end

      # What `grpc forget` prints. The text path prints its result and then says it was not
      # saved; `--json` gets the one answer instead — the forget only happened in this process.
      private def self.grpc_forget_report(store : Store, target : String?, known : Int32, saved : Bool,
                                          format : Symbol) : Nil
        if format == :json
          busy_abort("gori run grpc forget", "not saved (project busy); it comes back when you reopen this project", store) unless saved
          puts target ? deleted_json("target", target) : deleted_count_json(known.to_i64)
          return
        end
        puts target ? "forgot #{target}" : "forgot #{known} reflected target(s)"
        puts "schema: #{CLI::Output.term_line(Gori::Protobuf::Schemas.status)}"
        puts "  ! not saved (project busy); it comes back when you reopen this project" unless saved
      end
    end
  end
end
