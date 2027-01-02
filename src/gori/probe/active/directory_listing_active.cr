require "./types"
require "./evidence"
require "./route"
require "./lfi_param_traversal"
require "../passive/directory_listing"
require "../../media_type"

module Gori
  module Probe
    module Active
      # The active complement of the passive `directory_listing`, which reads an index someone already opened.
      # A page loads `/uploads/reports/a.pdf` and nobody asks for `/uploads/reports/`, where a server with
      # directory indexes on lists every other file.
      #
      # One anonymous GET for the directory of a file that was served. A server turns indexes on for a tree,
      # not for one leaf of it, so the path is cut at MAX_DEPTH directories and in front of the first that
      # names a record (`Route.trunk`): a gallery of a thousand pictures is asked about once.
      #
      # The passive rule's own signature confirms it (a title and a second mark of that server's index page),
      # which a catch-all page or an application's list of files does not have, so no control is needed.
      # Findings fold into `directory_listing`.
      class DirectoryListingActive < Rule
        MAX_DEPTH = 3

        def info : RuleInfo
          RuleInfo.new("directory_listing_active", "Directory listing (active)",
            "Requests the directory of a served file, up to three levels deep and once per directory, and confirms the " \
            "server's own index page.",
            Category::INFOLEAK)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          directory(detail).try { |dir| key_string(detail, dir) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          dir = directory(detail) || return nil
          Plan.new(anonymous_get(detail.request_head, dir), [Param.new("path", dir, "")], key_string(detail, dir))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          return [] of Detection unless Gori::MediaType.html_document?(response_content_type(result))
          return [] of Detection unless Passive::DirectoryListing.index?(decoded_text(result))
          dir = plan.params[0].name
          [Detection.new("directory_listing", Category::INFOLEAK, detail.row.host, origin_url(detail.row.url) + dir,
            "Directory listing enabled (auto-generated index)", Store::Severity::Low, "autoindex page at #{dir}"[0, 120], detail.row.id)]
        end

        # The directory to ask for, nil unless a file was served from one below the root.
        private def directory(detail : Store::FlowDetail) : String?
          row = detail.row
          # A browser that has the file already gets a 304 for it.
          return nil unless row.method == "GET" && ((200..299).includes?(row.status || 0) || row.status == 304) && origin_seed?(detail)
          path = path_only(Active.origin_form(Proxy::Codec::Http1.parse_request_line(detail.request_head)[1]))
          return nil unless path.starts_with?('/') && path.valid_encoding? && file?(path, row.content_type)
          media = !TEXT_ASSETS.has_key?(StaticAsset.extension(path) || "")
          kept = Route.trunk(path, media).first(MAX_DEPTH)
          kept.empty? || kept.includes?("..") ? nil : "/#{kept.join('/')}/"
        end

        # A handler with a file's name (`/report.php`) lies in a directory as well; an API path with a dot in its
        # last segment (`/users/a.smith`, `/react/18.2.0`) does not. A 304 does not say which it is.
        private def file?(path : String, type : String?) : Bool
          ext = StaticAsset.extension(path) || return false
          return false unless ext.size <= 5 && ext.each_char.all?(&.ascii_alphanumeric?)
          type.nil? ? ext.each_char.any?(&.ascii_letter?) && !NAMED.matches?(path) : !Gori::MediaType.json?(type) || ext == "json"
        end

        # Directories of what has a dot in its name.
        private NAMED = Utf8.tolerant(/\/(?:api|v\d)\/|\/(?:users?|members?|profiles?|accounts?|domains?|hosts?|sites?)\/[^\/]*\z/i)

        private def key_string(detail : Store::FlowDetail, dir : String) : String
          row = detail.row
          "#{info.id}|#{row.scheme}://#{row.host}:#{row.port}|#{dir}"
        end
      end
    end
  end
end
