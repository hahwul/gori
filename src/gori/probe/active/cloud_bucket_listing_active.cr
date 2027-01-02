require "digest/crc32"
require "./types"
require "./breaker"
require "./evidence"
require "./recent"
require "./route"
require "../passive/cloud_bucket_listing"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # The active complement of the passive `cloud_bucket_listing`. A page loads one object of a bucket, and
      # whether the bucket lists all the others to anyone is a second permission that no page ever asks about.
      #
      # Where the answer says that object storage gave it (S3 and what speaks its protocol, Google Cloud
      # Storage, Azure Blob, Alibaba OSS, Firebase Storage), one anonymous GET asks for the first few names. The
      # bucket is the host or the first directory, as the provider spells it; on a host of the site's own it may
      # be either, and then a second one goes out. The passive rule's reading of the document confirms it, and
      # findings fold into its issue. Once per bucket; the root of a host that refused is not asked again for
      # each of its directories.
      #
      # Known miss: a CDN in front that removes the storage's headers.
      class CloudBucketListingActive < Rule
        # How many names are asked for: enough to prove it.
        NAMES = 3

        def info : RuleInfo
          RuleInfo.new("cloud_bucket_listing_active", "Public cloud bucket listing (active)",
            "Where an answer came from S3, GCS, Azure Blob, OSS or Firebase Storage, asks the bucket once and without " \
            "credentials for its first names; confirmed by the listing itself.",
            Category::INFOLEAK)
        end

        # A bucket behind a host of its own is at the root of it, or below the first directory where a proxy
        # passes that on.
        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          targets(detail).try { |to| key_string(detail, to) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          to = targets(detail) || return nil
          key = key_string(detail, to)
          to = to[1..] if to.size > 1 && REFUSED.includes?({Breaker.origin(detail.row), to[0]})
          requests = to.map { |target| anonymous_get(detail.request_head, target) }
          Plan.new(requests[0], to.map { |target| Param.new("path", target, "") }, key, requests[1..])
        end

        # Origin and what it was asked for.
        REFUSED = Remembered({String, String}).new

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          !listed(plan, results.size - 1, results.last).nil?
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          if (root = results.first?) && plan.params.size > 1 && Evidence.answered?(root) && listed(plan, 0, root).nil?
            REFUSED << {Breaker.origin(detail.row), plan.params[0].name}
          end
          results.each_with_index do |result, leg|
            label = listed(plan, leg, result) || next
            return [Detection.new("cloud_bucket_listing", Category::INFOLEAK, detail.row.host, origin_url(detail.row.url) + plan.params[leg].name,
              "Cloud storage bucket lists its objects anonymously", Store::Severity::Medium, label, detail.row.id, leg: leg)]
          end
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def listed(plan : Plan, leg : Int32, result : Repeater::Result) : String?
          Passive::CloudBucketListing.listing(decoded_text(result), plan.params[leg].name) if Evidence.complete?(result) && probe_status(result) == 200
        end

        # Hosts whose first directory is the bucket (an endpoint of the provider, with or without a region), and
        # those that have it in their name.
        PATH_STYLE = begin
          region = "[a-z]{2}(?:-[a-z]+)+-\\d"
          /\A(?:s3(?:-external-1|(?:-fips)?[.-](?:dualstack\.)?#{region})?\.amazonaws\.com(?:\.cn)?|s3(?:\.[a-z0-9-]+)?\.(?:wasabisys|backblazeb2)\.com|[a-z]{3}\d\.digitaloceanspaces\.com|#{region}\.linodeobjects\.com|storage\.(?:googleapis|cloud\.google)\.com)\z/i
        end
        OWN_HOST = /\.(?:amazonaws\.com(?:\.cn)?|googleapis\.com|aliyuncs\.com|digitaloceanspaces\.com|wasabisys\.com|backblazeb2\.com|linodeobjects\.com|r2\.dev)\z/i
        FIREBASE = /\A\/v0\/b\/[^\/?]+\/o(?=\/|\?|\z)/
        # The JSON API of Google Cloud Storage.
        GCS_API = /\A(?:\/download)?\/storage\/v1\/b\/([^\/?]+)\/o\//

        S3_LIST = "?list-type=2&max-keys=#{NAMES}"

        # What to ask for, nil where no object storage answered.
        private def targets(detail : Store::FlowDetail) : Array(String)?
          return nil unless (head = detail.response_head) && origin_seed?(detail)
          path = path_only(Active.origin_form(Proxy::Codec::Http1.parse_request_line(detail.request_head)[1]))
          return nil unless path.starts_with?('/') && path.valid_encoding?
          host = detail.row.host.scrub.downcase
          if host == "firebasestorage.googleapis.com"
            return FIREBASE.match(path).try { |m| ["#{m[0]}?maxResults=#{NAMES}"] }
          end
          targets(host, path, Proxy::Codec::Http1.parse_response_head(head).headers)
        end

        private def targets(host : String, path : String, headers : Proxy::Codec::HeaderList) : Array(String)?
          server = headers.get?("Server").to_s.downcase
          parts = path.split('/', remove_empty: true)
          first = parts.size > 1 || path.ends_with?('/') ? parts.first? : nil
          if headers.get?("x-ms-blob-type") || server.starts_with?("windows-azure-blob")
            return first.try { |container| ["/#{container}?restype=container&comp=list&maxresults=#{NAMES}"] }
          end
          return nil unless STORAGE_HEADERS.any? { |name| headers.get?(name) } || STORAGE_SERVERS.any? { |name| server.starts_with?(name) }
          return first.try { |bucket| [below(GCS_API.match(path).try(&.[1]) || bucket)] } if PATH_STYLE.matches?(host) || server.starts_with?("minio")
          OWN_HOST.matches?(host) ? [below(nil)] : [below(nil), second(host, path, first)].compact
        end

        # Below the first directory of a host of the site's own. An endpoint by its name has a bucket there,
        # whatever that is called.
        private def second(host : String, path : String, first : String?) : String?
          first = Route.trunk(path, media: true).first? unless ENDPOINT.matches?(host)
          first.try { |dir| below(dir) }
        end

        private def below(bucket : String?) : String
          bucket ? "/#{bucket}/#{S3_LIST}" : "/#{S3_LIST}"
        end

        ENDPOINT = /\As3[.-]/

        STORAGE_HEADERS = {"x-amz-id-2", "x-amz-bucket-region", "x-rgw-object-type", "x-goog-generation", "x-goog-stored-content-length", "x-oss-request-id"}
        STORAGE_SERVERS = {"amazons3", "minio", "aliyunoss"}

        # A bucket with a directory for each user is asked about in a few of them.
        private def key_string(detail : Store::FlowDetail, to : Array(String)) : String
          row = detail.row
          place = to.size > 1 ? "#{to[0]}~#{Digest::CRC32.checksum(to[1]) % SAMPLES}" : to[0]
          "#{info.id}|#{row.scheme}://#{row.host}:#{row.port}|#{place}"
        end

        SAMPLES = 64
      end
    end
  end
end
