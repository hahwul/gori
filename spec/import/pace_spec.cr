require "../spec_helper"

# src/gori/import/pace.cr: a parse lets the other fibers run, and ends on a cancel.

private alias Pace = Gori::Import::Pace

private def with_file(body : String, ext : String, &)
  path = File.tempname("gori-import-pace", ext)
  File.write(path, body)
  begin
    yield path
  ensure
    File.delete?(path)
  end
end

private OAS_HEAD = %({"openapi":"3.0.0","servers":[{"url":"http://a.test"}],"paths":{)

# One file per format that parses whole, each long enough to be several slices of work.
private def long_file(kind : Symbol) : String
  n = 30_000
  case kind
  when :urls     then (0...n).join('\n') { |i| "https://a.test/#{i}" }
  when :curl     then (0...n).join('\n') { |i| "curl https://a.test/#{i} -H 'A: b'" }
  when :postman  then %({"info":{"name":"n"},"item":[#{(0...n).join(',') { %({"request":"https://a.test/"}) }}]})
  when :insomnia then %({"_type":"export","resources":[#{(0...n).join(',') { %({"_type":"request","url":"https://a.test/"}) }}]})
  when :oas      then %({"openapi":"3.0.0","servers":[{"url":"http://a.test"}],"paths":{#{(0...n).join(',') { |i| %("/#{i}":{"get":{}}) }}}})
  when :burp     then "<items>#{"<item><url>http://a.test/</url><request>GET / HTTP/1.1\r\n\r\n</request></item>" * n}</items>"
  else
    <<-XML
      <definitions xmlns="http://schemas.xmlsoap.org/wsdl/" xmlns:s="http://schemas.xmlsoap.org/wsdl/soap/"
        xmlns:t="u" targetNamespace="u"><message name="m"/>
        <portType name="p">#{(0...1_500).join { |i| %(<operation name="o#{i}"><input message="t:m"/></operation>) }}</portType>
        <binding name="b" type="t:p"><s:binding transport="http://schemas.xmlsoap.org/soap/http"/>
          #{(0...1_500).join { |i| %(<operation name="o#{i}"><input><s:body use="literal"/></input></operation>) }}</binding>
        <service name="v"><port name="q" binding="t:b"><s:address location="http://a.test/"/></port></service></definitions>
      XML
  end
end

private EXTENSIONS = {urls: ".txt", curl: ".txt", postman: ".json", insomnia: ".json", oas: ".json", burp: ".xml", wsdl: ".wsdl"}

describe Pace do
  it "reads JSON as JSON.parse does, errors included" do
    text = %({"a":[1,-2.5,true,null,{"b":"é\\u0041"}],"a2":[[],{}]})
    Pace.new.json(text).should eq(JSON.parse(text))
    expect_raises(JSON::ParseException) { Pace.new.json(%({"a":)) }
  end

  it "validates the entire collection even where fields are discarded" do
    deep = "[" * 512 + "]" * 512
    invalid = ["[1,:2]", "[1}", %({"bad":}), "9223372036854775808", deep]
    invalid.each do |value|
      %w[request response].each do |key|
        doc = %({"item":[{"#{key}":#{value}}]})
        expect_raises(JSON::ParseException) { Pace.new.collection(doc, "item", %w[request]) }
      end
    end
    expect_raises(JSON::ParseException) { Pace.new.collection("{}{}", "item", %w[request]) }
  end

  it "retains only the requested fields and honors the last duplicate" do
    doc = %({"item":[],"item":[{"ignored":"x","request":"old","request":{"ignored":1}}]})
    Pace.new.collection(doc, "item", %w[request]).should eq(JSON.parse(%({"item":[{"request":{"ignored":1}}]})))
  end

  it "gives other fibers a turn in the middle of one JSON document" do
    turns = 0
    done = false
    spawn do
      until done
        turns += 1
        Fiber.yield
      end
    end
    Pace.new.json("[" + Array.new(400_000, "[1]").join(',') + "]")
    seen = turns
    done = true
    seen.should be > 1
  end
end

describe "Gori::Import parsing beside the proxy" do
  EXTENSIONS.each do |kind, ext|
    # A parse in one call held every proxied connection and the TUI until it was over, and a
    # cancel was not looked at before all of it was.
    it "lets another fiber run while a #{kind} file is parsed, and stops there on a cancel" do
      with_file(long_file(kind), ext) do |path|
        with_store do |store|
          # A yield need not schedule this particular fiber on the first
          # poll. Let the other fiber request cancellation and require the
          # parser to observe it before attempting a write.
          requested = false
          observed = false
          spawn { requested = true }
          result = Gori::Import.import_file(store, kind, path, cancelled: -> { observed = requested })
          observed.should be_true
          result.count.should eq(0)
          result.attempted.should eq(0)
          store.count.should eq(0)
        end
      end
    end
  end
end
