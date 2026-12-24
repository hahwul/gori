require "../../spec_helper"

# Sibling `gori run` commands named one thing two ways (`send --request-file`, `fuzz --request`).
# Each such flag now answers to both names, from one table on the parser they all share.
module Gori::CLI::Run
  def self.flag_for_spec(args : Array(String), flag : String) : {String?, String}
    seen = nil
    parser = option_parser("gori run demo") do |p|
      p.on("--other=X", "Not #{flag.partition('=')[0]}") { }
      p.on(flag, "The flag") { |v| seen = v }
    end
    help = parser.to_s
    parser.parse(args)
    {seen, help}
  end

  def self.send_flags_for_spec(args : Array(String)) : String?
    url = nil
    parse_args(args, "gori run send") do |p|
      p.on("--url=URL", "URL") { |v| url = v }
      CLI.alias_flag(p, "--target", "--url")
    end
    url
  end
end

describe "gori run flag aliases" do
  it "takes a sibling command's name for the same flag, value and all" do
    Gori::CLI::Run.flag_for_spec(["--request", "a.http"], "--request-file=FILE")[0].should eq("a.http")
    Gori::CLI::Run.flag_for_spec(["--request=a.http"], "--request-file=FILE")[0].should eq("a.http")
    Gori::CLI::Run.flag_for_spec(["--request-file", "a.http"], "--request=FILE")[0].should eq("a.http")
    {"--insecure-upstream" => "--insecure", "--unsafe" => "--unsafe-methods",
     "--unsafe-methods" => "--unsafe", "--show-values" => "--include-sensitive"}.each do |flag, name|
      Gori::CLI::Run.flag_for_spec([name], flag)[0].should_not be_nil
      Gori::CLI::Run.flag_for_spec([flag], flag)[0].should_not be_nil
    end
    Gori::CLI::Run.send_flags_for_spec(["--target", "http://a.test"]).should eq("http://a.test")
  end

  it "notes the alias on the flag's own help row, and adds no row" do
    help = Gori::CLI::Run.flag_for_spec([] of String, "--request-file=FILE")[1]
    help.lines.count(&.includes?("--request")).should eq(2) # the flag, and the row that names it
    help.should contain("The flag (alias: --request)")
    help.should_not contain("Not --request-file (alias")
  end

  # `p.on` after the parser's own pass would shadow the table, or leave a second help row.
  it "is the only place a command gets one of these pairs from" do
    root = Path[__DIR__].join("../../../src/gori/cli/run").to_posix
    pairs = Gori::CLI::Run::FLAG_ALIASES.to_a.map(&.to_a.sort!).uniq!
    Dir.glob("#{root}/*.cr").each do |path|
      File.read(path).split(/\boption_parser\(|\bparse_args\(/).each do |parser|
        flags = parser.scan(/\.on\((?:"-[^"]+", )?"(--[a-z0-9-]+)/).map(&.[1])
        pairs.each { |pair| (pair & flags).size.should be < 2, "#{File.basename(path)}: #{pair}" }
      end
    end
  end
end
