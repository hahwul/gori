module Gori::Settings
  # Only the checklist travels with settings. A running screen owns the
  # decision to reveal additional fields, including ones from a profile.
  PRIVACY_FIELDS = {
    "method"        => "Method",
    "host"          => "Host (alias when hidden)",
    "path"          => "Path",
    "query_string"  => "Query string",
    "status"        => "Status code",
    "response_size" => "Response size",
    "duration"      => "Duration",
    "time"          => "Time",
    "protocol"      => "Protocol (PROTO)",
    "source"        => "Source (SRC)",
    "type"          => "Media type (TYPE)",
    "headers"       => "Headers (MIME summary only)",
    "body"          => "Body (size only)",
    "project_name"  => "Project name",
    "notifications" => "Notifications (count only)",
  }
  DEFAULT_PRIVACY_FIELDS = %w[method status response_size duration time protocol source type]

  class_property privacy_fields : Array(String) = DEFAULT_PRIVACY_FIELDS.dup

  private def self.parse_privacy(node : JSON::Any?) : Nil
    if values = node.try(&.as_h?).try(&.["visible_fields"]?).try(&.as_a?)
      names = values.compact_map(&.as_s?)
      self.privacy_fields = PRIVACY_FIELDS.keys.select { |key| names.includes?(key) }
    end
  end

  private def self.reset_privacy : Nil
    self.privacy_fields = DEFAULT_PRIVACY_FIELDS.dup
  end

  private def self.serialize_privacy(j : JSON::Builder) : Nil
    return if privacy_fields == DEFAULT_PRIVACY_FIELDS
    j.field "privacy" do
      j.object { j.field "visible_fields", privacy_fields }
    end
  end
end
