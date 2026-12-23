require "json"
require "../raw_json"

module Gori::Steps
  # A JSON body as `path => value`, with the tree its paths hang on.
  class JsonFacts
    # Values read out of one body.
    MAX_VALUES = 20_000
    # The longest path kept. Every value holds its own, so one long member name over an array
    # would be copied for each element of it.
    MAX_PATH = 1024

    getter values = {} of String => String
    # More values than that, or a longer path: a path that is not here may still be in the body.
    getter? cut = false
    @full = false
    # Every path to what holds it and the name it has there. The body itself is "".
    @nodes = {} of String => {String, String}
    @lists = Set(String).new
    # The names each path holds.
    @names = Hash(String, Array(String)).new { |hash, path| hash[path] = [] of String }

    # `renamed` has, per object whose members are named anew on every run (`{"carts":{"81":…}}`),
    # the names that stay. Any other member there is read as `*`.
    def initialize(root : JSON::Any, @renamed : Hash(String, Set(String)) = {} of String => Set(String))
      read(root, "")
    end

    # The document, or nil when the body is not one.
    def self.parse(text : String?) : JSON::Any?
      return nil unless text && text.lstrip.starts_with?(/[{\[]/)
      RawJson.parse(text)
    rescue JSON::ParseException
      nil
    end

    def has?(path : String) : Bool
      path.empty? || @nodes.has_key?(path)
    end

    def list?(path : String) : Bool
      @lists.includes?(path)
    end

    def names(path : String) : Array(String)
      @names.fetch(path) { [] of String }
    end

    # What `other` lacks, as `{holder, path}`: each at its outermost, so a missing object is one
    # entry and not one per value in it.
    def missing_from(other : JsonFacts) : Array({String, String})
      @nodes.compact_map { |path, (holder, _)| {holder, path} if !other.has?(path) && other.has?(holder) }
    end

    private def read(node : JSON::Any, path : String) : Nil
      return if @full
      if (hash = node.as_h?) && !hash.empty?
        read_object(hash, path)
      elsif (list = node.as_a?) && !list.empty?
        @lists << path
        list.each_with_index { |value, i| hold(value, path, i.to_s, "#{path.presence || "$"}[#{i}]") }
      elsif @values.size >= MAX_VALUES
        @cut = @full = true
      else
        @values[path.presence || "$"] = node.to_json
      end
    end

    private def read_object(hash : Hash(String, JSON::Any), path : String) : Nil
      stay = @renamed[path]?
      moving = 0
      hash.each do |name, value|
        if stay && !stay.includes?(name)
          moving += 1
          at = "*#{moving if moving > 1}"
          hold(value, path, name, path.empty? ? at : "#{path}.#{at}")
        else
          hold(value, path, name, JsonFacts.member(path, name))
        end
      end
    end

    private def hold(value : JSON::Any, holder : String, name : String, path : String) : Nil
      return @cut = true if path.bytesize > MAX_PATH
      @nodes[path] = {holder, name}
      @names[holder] << name
      read(value, path)
    end

    # `path` in the grammar `JsonPath` reads, so a change can become a Retest assertion.
    protected def self.member(path : String, name : String) : String
      if !name.empty? && name.each_char.all? { |c| c.ascii_alphanumeric? || c == '_' || c == '-' }
        return path.empty? ? name : "#{path}.#{name}"
      end
      quote = name.includes?('"') ? '\'' : '"'
      "#{path.presence || "$"}[#{quote}#{name}#{quote}]"
    end
  end
end
