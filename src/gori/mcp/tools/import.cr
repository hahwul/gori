require "json"
require "../../store"
require "../../import"

module Gori
  module MCP
    class Tools
      # Bulk-import flows into the project's History from a HAR export, a URL list, an
      # OpenAPI/Swagger spec, a Postman or Insomnia collection, a Burp item export, or a
      # WSDL 1.1 service description, or curl commands — the MCP counterpart of `gori run import`. `path` is
      # resolved on the MCP SERVER's filesystem (same trust boundary as send_request/repeater
      # — this process runs locally alongside the agent).
      KINDS = {
        "har"      => :har,
        "urls"     => :urls,
        "oas"      => :oas,
        "postman"  => :postman,
        "insomnia" => :insomnia,
        "burp"     => :burp,
        "wsdl"     => :wsdl,
        "graphql"  => :graphql,
        "curl"     => :curl,
      }

      @[Tool("import_flows", gated: true, agent_action: true, permission: "write", open_world: false, destructive: false)]
      private def import_flows(h) : Result
        kind_s = str(h, "kind").try(&.strip.downcase).presence
        # ABSENT and WRONG are two different mistakes, and only one of them is a value to
        # look at again. "invalid 'kind'" for an argument that was never sent reads as a
        # rejected value, which is the sentence an agent answers by re-spelling the one it
        # did send — `path` one line below has always said this correctly.
        unless kind_s
          return err("missing required 'kind' (expected #{KINDS.keys.join("|")})",
            "INVALID_ARGUMENT", field: "kind")
        end
        unless kind = KINDS[kind_s]?
          return err("invalid 'kind' #{kind_s.inspect} (expected #{KINDS.keys.join("|")})",
            "INVALID_ARGUMENT", field: "kind")
        end
        result = import_source(h, kind, kind_s)
        return result if result.is_a?(Result)
        # import_file RAISES when the parse yields zero flows, so it only returns here with
        # ≥1 flow to insert. A count of 0 therefore means the batch write was rolled back
        # (store busy/locked) — NOT an empty import — so surface it as retryable rather than
        # reporting a silent "imported 0".
        return busy("import parsed flows but persisted none (store busy or unwritable); retry") if result.count == 0
        Result.new(JSON.build do |j|
          j.object do
            j.field "kind", kind_s
            str(h, "path").try(&.strip).presence.try { |path| j.field "path", path }
            j.field "count", result.count
            j.field "attempted", result.attempted
            j.field "skipped", result.skipped
            # The import writes in chunks, so a roll-back part-way leaves the earlier ones
            # committed. Named rather than implied, so an agent does not read a short count as
            # a complete import of a smaller file.
            result.shortfall_note.try { |note| j.field "partial", note }
            # A curl command's flags the import could not carry (transport options, a path curl
            # would have collapsed) — named, so an agent does not assume they took effect.
            j.field "notes", result.notes unless result.notes.empty?
          end
        end)
      rescue ex : Gori::Error
        err(ex.message || "import failed", "INVALID_ARGUMENT", field: ex.as?(ArgError).try(&.field))
      end

      # Run the import from whichever source the call named — a `path` on the server's
      # filesystem, or the source itself as `text`: an agent holds a copied curl command, a HAR
      # it fetched or a URL list it built as a string, and writing it to a file first only to
      # name that file would be a detour (`Import.import_text`). A refused combination comes
      # back as the error `Result`.
      private def import_source(h, kind : Symbol, kind_s : String) : Import::Result | Result
        path = path_str(h, "path").try(&.strip).presence
        # Blank is absent, as `path` above: a client filling every property sends `text: ""`
        # and `endpoint: ""`, whatever the kind.
        text = str(h, "text").presence
        endpoint = str(h, "endpoint").presence
        return err("endpoint applies only to GraphQL imports", "INVALID_ARGUMENT", field: "endpoint") if endpoint && kind != :graphql
        return err("pass 'path' or 'text', not both", "INVALID_ARGUMENT", field: "text") if text && path
        return Import.import_text(store, kind, text, Gori::FlowSource::Surface::Mcp, endpoint: endpoint) if text
        if path && gori_private_file?(Path[path].expand(home: true).to_s)
          return err("refusing to import gori's settings file or one inside gori's home (#{Paths.home_dir}), which holds " \
                     "every project's database. Put the file in another directory, or pass its content as 'text'",
            "INVALID_ARGUMENT", field: "path")
        end
        return Import.import_file(store, kind, path, Gori::FlowSource::Surface::Mcp, endpoint: endpoint) if path
        err("missing required 'path' or 'text'", "INVALID_ARGUMENT", field: "path")
      end

      # The tools/list schemas for the import tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_import_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "import_flows",
          "Bulk-import flows into History (format in `kind`; OpenAPI/Swagger use local refs " \
          "only; graphql reads introspection JSON and requires endpoint; subscriptions are skipped). Source as `path` (read from the MCP SERVER's filesystem, same trust boundary " \
          "as send_request) or `text`. For curl, one flow per request; transport flags like " \
          "-k/-x/-L are ignored and listed in `notes`. Only `har` and `burp` carry responses; " \
          "the rest import request templates only. NOT deduplicated: re-importing adds the flows " \
          "again, and `notes` warns when this project already holds flows from a file of the " \
          "same name." do |s|
          s.field "kind", enumprop("the source format to read", KINDS.keys), required: true
          s.field "path", strprop("filesystem path to the source file (this or 'text')")
          s.field "endpoint", strprop("GraphQL only: URL for the generated POST request templates (required for graphql)")
          s.field "text", strprop("the source document itself instead of a file")
          s.requires_one_of "path", "text"
        end
      end
    end
  end
end
