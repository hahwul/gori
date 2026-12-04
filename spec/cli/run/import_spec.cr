require "../../spec_helper"
require "json"

# `gori run import` — which source flag was given, and how the result is reported. The
# source decision is exercised without exiting the spec process.

# Private CLI glue — reopen the module for thin bare-call wrappers (same whitebox trick
# the other CLI specs use).
module Gori::CLI::Run
  def self.import_source_for_spec(sources : Array({Symbol, String})) : {Symbol, String} | String
    import_source(sources)
  end

  def self.import_spooled_for_spec(store : Store, path : String, endpoint : String?) : Import::Result
    import_spooled(store, :graphql, path, endpoint)
  end

  def self.import_result_json_for_spec(kind : Symbol, path : String, result : Import::Result) : String
    import_result_json(kind, path, result)
  end

  def self.import_result_text_for_spec(kind : Symbol, path : String, result : Import::Result) : String
    import_result_text(kind, path, result)
  end
end

describe "gori run import" do
  it "maps each source flag to its {kind, path}" do
    {har: "a.har", urls: "urls.txt", oas: "api.yaml",
     postman: "c.postman_collection.json", insomnia: "i.json", burp: "items.xml",
     wsdl: "service.wsdl", graphql: "schema.json", curl: "-"}.each do |kind, path|
      Gori::CLI::Run.import_source_for_spec([{kind, path}]).should eq({kind, path})
    end
  end

  it "requires exactly one source occurrence, including when a flag is repeated" do
    Gori::CLI::Run.import_source_for_spec([] of {Symbol, String}).as(String).should contain("a source is required")
    Gori::CLI::Run.import_source_for_spec([{:urls, "first.txt"}, {:urls, "second.txt"}])
      .should eq("pass exactly one source (got --urls, --urls)")
    Gori::CLI::Run.import_source_for_spec([{:har, "first.har"}, {:urls, "second.txt"}])
      .should eq("pass exactly one source (got --har, --urls)")
  end

  it "covers every kind Import.import_file dispatches on" do
    # A parser reachable from the TUI but not from `gori run import` is a wiring miss; the
    # flag table and the label table are edited in different files.
    Gori::Import::LABELS.each_key do |kind|
      Gori::CLI::Run.import_source_for_spec([{kind, "f"}]).should eq({kind, "f"})
    end
  end

  it "forwards a GraphQL endpoint through the stdin adapter and preserves CLI provenance" do
    path = File.join(__DIR__, "..", "..", "fixtures", "graphql", "introspection.json")
    with_store do |store|
      result = Gori::CLI::Run.import_spooled_for_spec(store, path, "https://gql.test/query")
      result.count.should eq(5)
      result.notes.join.should contain("skipped 1 subscription")
      store.recent_flows(10).each do |row|
        row.host.should eq("gql.test")
        row.target.should eq("/query")
        row.source_ref.should eq("stdin")
        row.source_surface.should eq(Gori::FlowSource::Surface::Cli)
      end
      expect_raises(Gori::Error, "requires an endpoint") do
        Gori::CLI::Run.import_spooled_for_spec(store, path, nil)
      end
    end
  end

  it "carries kind, path, count and skipped in the JSON result" do
    result = Gori::Import::Result.new(count: 12, skipped: 3)
    json = JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:har, "dump.har", result))
    json["kind"].as_s.should eq("har")
    json["path"].as_s.should eq("dump.har")
    json["count"].as_i.should eq(12)
    json["skipped"].as_i.should eq(3)
  end

  # A curl command's ignored flags ride in the object, and only when there are some — the
  # file formats never produce any, so their JSON is unchanged.
  it "carries a curl import's notes in the JSON result" do
    result = Gori::Import::Result.new(count: 1, attempted: 1, notes: ["ignored (gori sends through its own network settings): -k"])
    json = JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:curl, "-", result))
    json["notes"].as_a.map(&.as_s).should eq(["ignored (gori sends through its own network settings): -k"])
    JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:har, "a.har", Gori::Import::Result.new(count: 1)))
      .as_h.has_key?("notes").should be_false
  end

  it "always reports `skipped` in JSON, even at zero" do
    # A script comparing count vs skipped must not have to special-case a missing key —
    # the text view drops the clause at zero, the machine contract does not.
    json = JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:oas, "a.yaml", Gori::Import::Result.new(count: 1)))
    json["skipped"].as_i.should eq(0)
  end

  it "includes the retry warning in JSON only when an import is short" do
    json = JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:har, "d.har",
      Gori::Import::Result.new(count: 1, attempted: 4)))
    json["partial"].as_s.should contain("Re-importing the whole source would add them again")
    complete = JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:har, "d.har",
      Gori::Import::Result.new(count: 4, attempted: 4)))
    complete["partial"]?.should be_nil
  end

  it "mirrors the TUI toast wording, with a skipped clause only when > 0" do
    clean = Gori::CLI::Run.import_result_text_for_spec(:oas, "api.json", Gori::Import::Result.new(count: 1))
    clean.should eq("imported 1 flow from OpenAPI · api.json")
    skipped = Gori::CLI::Run.import_result_text_for_spec(:urls, "u.txt", Gori::Import::Result.new(count: 5, skipped: 2))
    skipped.should eq("imported 5 flows from URLs · u.txt (2 entries skipped)")
  end

  it "keeps a source filename on one terminal line while preserving it in JSON" do
    result = Gori::Import::Result.new(count: 1)
    path = "export\nfilename.txt"
    text = Gori::CLI::Run.import_result_text_for_spec(:urls, path, result)
    text.should_not contain('\n')
    text.should contain("filename.txt")
    JSON.parse(Gori::CLI::Run.import_result_json_for_spec(:urls, path, result))["path"].as_s.should eq(path)
  end

  it "singularises both counts independently" do
    one = Gori::CLI::Run.import_result_text_for_spec(:har, "d.har", Gori::Import::Result.new(count: 1, skipped: 1))
    one.should eq("imported 1 flow from HAR · d.har (1 entry skipped)")
    many = Gori::CLI::Run.import_result_text_for_spec(:har, "d.har", Gori::Import::Result.new(count: 0, skipped: 4))
    many.should eq("imported 0 flows from HAR · d.har (4 entries skipped)")
  end

  it "names the source with the same label the TUI card uses" do
    # One table (Import::LABELS) feeds the CLI line, the overlay title and the TUI toast, so
    # they cannot drift apart as sources are added.
    {har: "HAR", urls: "URLs", oas: "OpenAPI",
     postman: "Postman", insomnia: "Insomnia", burp: "Burp", wsdl: "WSDL", graphql: "GraphQL"}.each do |kind, label|
      Gori::CLI::Run.import_result_text_for_spec(kind, "f", Gori::Import::Result.new(count: 1))
        .should eq("imported 1 flow from #{label} · f")
      Gori::Tui::ImportOverlay.new(kind).label.should eq(label)
    end
  end

  it "exits 1 after emitting the result when the import did not commit fully (short)" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "import.cr"))
    body = src[/def self\.cmd_import\(.*?\n      end\n/m]
    body.should contain("emit_import_result(kind, path, result, format)")
    body.should contain("exit 1 if result.short?")
    emit_idx = body.index("emit_import_result").not_nil!
    exit_idx = body.index("exit 1 if result.short?").not_nil!
    (exit_idx > emit_idx).should be_true
  end

  it "includes the shortfall note in prose when result is short" do
    result = Gori::Import::Result.new(count: 0, skipped: 0, attempted: 10)
    result.short?.should be_true
    text = Gori::CLI::Run.import_result_text_for_spec(:har, "capture.har", result)
    text.should contain("10 of 10 did NOT commit (store busy or unwritable)")
  end
end

# An importer's refusal quotes the file's own bytes (a WSDL `transport`, an XML element name —
# `&#27;` decodes to ESC), so the CLI prints it and the notes through `term_line`.
describe "gori run import refusal output" do
  it "prints the refusal and the notes terminal-safe" do
    code = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "import.cr"))
    code.should contain("usage_abort \"gori run import: \#{CLI::Output.term_line(result.message.to_s)}\"")
    code.should contain("note: \#{CLI::Output.term_line(n)}")
  end
end
