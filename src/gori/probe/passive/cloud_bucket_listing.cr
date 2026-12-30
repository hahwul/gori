require "./rule"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # A cloud storage bucket that lists its objects to an anonymous request (category
      # "infoleak"). Reading one object can be intended; LISTING is a separate permission
      # (`s3:ListBucket`, Azure container `blob` vs `container` access, GCS `storage.objects.list`)
      # and granting it to everyone hands over the bucket's whole inventory: backups, exports,
      # uploads, other tenants' files.
      #
      # Two signals, both required:
      #   * the response IS a listing: the document opens with S3's `<ListBucketResult` (also what
      #     GCS's XML API, MinIO, R2 and Spaces emit), Azure's `<EnumerationResults`, or GCS's JSON
      #     `{"kind": "storage#objects"`, and carries at least one object entry;
      #   * the request was ANONYMOUS: no `Authorization` header and no pre-signed query
      #     (SigV4 `X-Amz-Signature`/`X-Amz-Credential`, GCS `X-Goog-Signature`, an Azure SAS
      #     `sig=`). The operator's own SDK traffic through the proxy is signed, and an
      #     authenticated listing is the API working as designed.
      #
      # Refused look-alikes: a signed or pre-signed listing, an empty bucket, an `AccessDenied` or
      # `NoSuchBucket` error document (the latter is `subdomain_takeover`'s), and a docs page that
      # shows a `<ListBucketResult>` sample (the root is anchored at the start of the body).
      class CloudBucketListing < Rule
        def info : RuleInfo
          RuleInfo.new("cloud_bucket_listing", "Public cloud bucket listing",
            "Flags an S3, GCS or Azure Blob bucket that lists its objects to an anonymous request.",
            Category::INFOLEAK)
        end

        # The listing root, anchored at the start of the body (after an optional BOM and XML
        # declaration), so an ordinary body fails on its first bytes.
        class_getter root : Regex do
          Utf8.tolerant(/\A(?:\x{FEFF})?\s*(?:<\?xml[^>]{0,200}\?>\s*)?<(ListBucketResult|ListVersionsResult|EnumerationResults)\b|\A\s*\{\s*"kind"\s*:\s*"storage#objects"/)
        end

        # An object, or the folder a delimited listing answers with instead.
        class_getter s3_entry : Regex { Utf8.tolerant(/<(?:Contents|Version|DeleteMarker)>\s*<Key>|<CommonPrefixes>\s*<Prefix>/) }
        class_getter azure_entry : Regex { Utf8.tolerant(/<Blobs>\s*<Blob(?:Prefix)?>/) }
        # Firebase Storage's own listing, whose rules leave `list` open.
        class_getter firebase : Regex do
          Utf8.tolerant(/\A\s*\{\s*"prefixes"\s*:\s*\[[^\]]{0,4096}\]\s*,\s*"items"\s*:\s*\[\s*\{\s*"name"\s*:\s*"(?:[^"\\]|\\.){1,1024}"\s*,\s*"bucket"\s*:/)
        end
        # A bucket with nothing but folders in it, which any interface answers with that hands a listing on. So the
        # address has to be the service's.
        class_getter firebase_folders : Regex { Utf8.tolerant(/\A\s*\{\s*"prefixes"\s*:\s*\[\s*"[^"\\]{1,1024}\/"[^\]]{0,4096}\]\s*,\s*"items"\s*:\s*\[\s*\]/) }
        class_getter firebase_target : Regex { /\A(?:https?:\/\/[^\/?#]++)?\/v0\/b\/[^\/?]++\/o\/?(?:\?|\z)/ }
        class_getter gcs_entry : Regex { Utf8.tolerant(/"items"\s*:\s*\[\s*\{|"prefixes"\s*:\s*\[\s*"/) }

        # SigV4 / GCS V4 names, then the V2 access-key names MinIO, Ceph, Spaces and GCS still accept, then
        # Alibaba's and Tencent's.
        SIGNED_QUERY = {"x-amz-signature".to_slice, "x-amz-credential".to_slice,
                        "x-goog-signature".to_slice, "x-goog-credential".to_slice,
                        "awsaccesskeyid".to_slice, "googleaccessid".to_slice,
                        "ossaccesskeyid".to_slice, "x-oss-signature".to_slice, "q-signature".to_slice}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && resp.status == 200
          return unless (text = ctx.body_text) && (label = CloudBucketListing.listing(text, ctx.req.target))
          return if signed?(ctx)
          acc << Detection.new("cloud_bucket_listing", Category::INFOLEAK, ctx.host, ctx.url,
            "Cloud storage bucket lists its objects anonymously", Store::Severity::Medium, label, ctx.fid)
        end

        # Which provider's listing a body is, with at least one entry. Shared with `cloud_bucket_listing_active`.
        # `target` is what was asked for.
        def self.listing(text : String, target : String) : String?
          unless m = root.match(text)
            return "Firebase Storage list" if firebase.matches?(text) || (firebase_folders.matches?(text) && firebase_target.matches?(Utf8.subject(target)))
            return
          end
          case m[1]?
          when "ListBucketResult"   then "S3-compatible ListBucketResult" if s3_entry.matches?(text)
          when "ListVersionsResult" then "S3-compatible ListVersionsResult" if s3_entry.matches?(text)
          when "EnumerationResults" then "Azure Blob EnumerationResults" if azure_entry.matches?(text)
          else                           "GCS JSON object list" if gcs_entry.matches?(text)
          end
        end

        private def signed?(ctx : Context) : Bool
          return true if ctx.req.headers.get?("Authorization")
          target = ctx.req.target
          return false unless qi = target.byte_index('?')
          query = target.to_slice[qi + 1..]
          SIGNED_QUERY.any? { |k| AsciiBytes.contains_ci?(query, k) } || sas?(target.byte_slice(qi + 1))
        end

        # An Azure SAS token carries its signature in a `sig` parameter.
        private def sas?(query : String) : Bool
          query.split('&').any?(&.starts_with?("sig="))
        end
      end
    end
  end
end
