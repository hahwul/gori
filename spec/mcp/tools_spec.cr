require "../spec_helper"

private class SchemaProbe < Gori::MCP::Tools
  def composite(kind : String, description : String) : JSON::Any
    case kind
    when "objects"       then arrprop(description)
    when "strings"       then strarrprop(description)
    when "array|string"  then arr_or_str_prop(description)
    when "object|string" then jsonprop(description)
    else                      raise "unknown property kind"
    end
  end
end

describe "MCP composite property schemas" do
  shapes = {
    "objects"       => %({"type":"array","description":DESC,"items":{"type":"object"}}),
    "strings"       => %({"type":"array","description":DESC,"items":{"type":"string"}}),
    "array|string"  => %({"description":DESC,"oneOf":[{"type":"array","items":{"type":"string"}},{"type":"string"}]}),
    "object|string" => %({"description":DESC,"oneOf":[{"type":"object"},{"type":"string"}]}),
  }

  it "preserves schema values and encoding for escaped and Unicode descriptions" do
    tools = SchemaProbe.new(nil, true, true)
    ["", "quotes \" and \\ slash\n\t\u0000", "한글 😀", "x" * 8192].each do |description|
      shapes.each do |kind, template|
        expected = template.sub("DESC", description.to_json)
        schema = tools.composite(kind, description)
        schema.should eq(JSON.parse(expected))
        schema.to_json.should eq(expected)
      end
    end
  end

  it "keeps nested properties independent across tools and server instances" do
    first = SchemaProbe.new(nil, true, true)
    second = SchemaProbe.new(nil, true, true)
    shapes.each_key do |kind|
      schema = first.composite(kind, "original")
      fields = schema.as_h
      if items = fields["items"]?
        items.as_h["type"] = JSON::Any.new("changed")
      else
        fields["oneOf"].as_a.first.as_h["type"] = JSON::Any.new("changed")
      end
      [first, second].each do |tools|
        tools.composite(kind, "original").to_json.should eq(shapes[kind].sub("DESC", %("original")))
      end
    end
  end
end
