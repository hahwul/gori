require "../../spec_helper"

private alias TextSieve = Gori::Probe::Passive::TextSieve

private def literals(pattern : Regex) : Array(Array(String))
  TextSieve.literals(pattern).map(&.map { |literal| String.new(literal) })
end

private def admits?(pattern : Regex, text : String) : Bool
  TextSieve.read(text).admits?(TextSieve.needs(pattern))
end

describe Gori::Probe::Passive::TextSieve do
  it "reads what a match must contain off the pattern" do
    {
      /\bxapp-\d-[A-Z]+/                 => [["xapp-"]],
      /PHP (?:Fatal error|Warning):/     => [["Fatal error", "Warning"], ["PHP "]],
      /pat-(?<=\bglpat-)[0-9a-z]{20}/    => [["glpat-"], ["pat-"]],
      /abcd|efghi/                       => [["abcd", "efghi"]],
      /abcd(?=.{0,9}vwxyz)/              => [["vwxyz"], ["abcd"]],
      /\.php(?:<\/b>)? on line (\d+)/    => [[" on line "], [".php"]],
      /"file"\s*:\s*"[^"]+"/             => [["\"file\""]],
      /(?-i:abcd)/                       => [["abcd"]],
      /a{5}bcde/                         => [["bcde"]],
      /a{x}bcde/                         => [["a{x}bcde"]],
      /[\]a-c]defg[^]]/                  => [["defg"]],
      /\\u0026key/                       => [["\\u0026key"]],
      / (?:AKIA|ASIA) [0-9A-Z]{16} /x    => [["AKIA", "ASIA"]],
      /\(\s*\K(location)(?=\s*\))/       => [["location"]],
      /(\w)abcd\1efghi/                  => [["efghi"], ["abcd"]],
      /abcd(?!efgh\)|[)(])(?<!ijkl)mnop/ => [["abcd"], ["mnop"]],
      /abcd/i                            => [["abcd"]],
      /(?i:abcd)/                        => [["abcd"]],
      /(?<name>abcd)/                    => [["abcd"]],
      /인증 ?번호|验证码/                       => [["인증", "验证码"]],
    }.each { |pattern, needed| {pattern.source, literals(pattern)}.should eq({pattern.source, needed}) }
  end

  it "asks for nothing that a match can do without" do
    {
      /abcde?/      => [["abcd"]],
      /abcde*fghi/  => [["abcd"], ["fghi"]],
      /abcd+efgh/   => [["abcd"], ["efgh"]],
      /abcde{0,3}/  => [["abcd"]],
      /abcd{2}efgh/ => [["abcd"], ["efgh"]],
      /abcd++efgh/  => [["abcd"], ["efgh"]],
      /(?:abcd)?ef/ => [] of Array(String),
      /(?:abcd)*/   => [] of Array(String),
      /abcd|\d/     => [] of Array(String),
      /(?:abcd|)ef/ => [] of Array(String),
      /abc/         => [] of Array(String),
      /abcé?/       => [] of Array(String),
      /abcdé?/      => [["abcd"]],
      /abcé+f/      => [["abcé"]],
      /(?i:ab)cdef/ => [["cdef"]],
      # Syntax it does not know.
      /(?i)abcd/           => [] of Array(String),
      /abcd\x41/           => [] of Array(String),
      /(?'name'abcd)/      => [] of Array(String),
      /abcé/i              => [] of Array(String), # `É` is told apart by another bit
      /abcd # a comment/x  => [] of Array(String),
      /abcd (?:efgh) ?/x   => [] of Array(String),
      /[[:alpha:]]abcd/    => [] of Array(String),
      /abc\é?/             => [] of Array(String),
      /ab{ 0,3 }cde/       => [] of Array(String),
      /ab{2 }cde/          => [] of Array(String),
      /[\Q]abcd[\E]/       => [] of Array(String),
      /[\c]abcd]/          => [] of Array(String),
      /(a)?(?(1)abcd|efg)/ => [] of Array(String),
    }.each { |pattern, needed| {pattern.source, literals(pattern)}.should eq({pattern.source, needed}) }
  end

  it "admits a text with the literal, wherever it stands" do
    pattern = /key-[0-9]{4}/
    ["key-1234", "x key-1234", "é key-1234\u{1F600}", "#{"ab " * 100_000}key-1234"].each { |text| admits?(pattern, text).should be_true }
    ["", "k", "ke", "key", "a page of plain words", "yek-1234"].each { |text| admits?(pattern, text).should be_false }
    admits?(/\d+/, "").should be_true # nothing to ask for
    # What the last text held is forgotten.
    TextSieve.read("key-1234")
    admits?(pattern, "nothing").should be_false
  end

  it "finds a literal at every offset of a text of every length" do
    (0..20).each do |before|
      (0..8).each { |after| TextSieve.read("#{"." * before}key-7#{"." * after}").may?(/key-\d/).should be_true, "#{before} before, #{after} after" }
    end
  end

  # Only one text is kept, and the script rules share the sieve of theirs.
  it "admits everything once another text was read" do
    first = TextSieve.read("a page of plain words")
    first.may?(/key-[0-9]{4}/).should be_false
    TextSieve.read("another")
    first.may?(/key-[0-9]{4}/).should be_true
  end

  # The views a script rule scans have blanks where the text has comments and strings.
  it "asks only for the words of a literal with a blank in it" do
    TextSieve.read("document/**/write(").may?(/document write\(/).should be_true
    TextSieve.read("document/**/write(").may?(/document write\(.*innerHTML/).should be_false
    TextSieve.read("document.open()").may?(/document write\(/).should be_false
    TextSieve.read("nothing").may?(/is at it/).should be_true # no word of it is long enough
    TextSieve.read("nothing").may?(/document write\(|at it/).should be_true
  end

  it "takes a letter in either case" do
    {"<SCRIPT src", "<script src", "<Script src"}.each { |text| admits?(/<script\b/i, text).should be_true, text }
    admits?(/<script\b/i, "<style src").should be_false
    # So it also lets these past, which only costs the scan.
    admits?(/AKIA[0-9A-Z]{16}/, "slovakia").should be_true
  end

  it "knows the characters of other scripts" do
    admits?(/인증 ?번호/, "인증번호는 482913").should be_true
    admits?(/인증 ?번호/, "인증서").should be_false
    admits?(/인증 ?번호/, "비밀번호").should be_false
  end

  # Past `LONG` the runs go to a table of their own, which the next short text leaves as it is.
  it "finds a literal in a long text, and nothing of it in the next" do
    long = "#{"ab " * 100_000}key-1234"
    long.bytesize.should be > TextSieve::LONG
    TextSieve.read(long).may?(/key-[0-9]{4}/).should be_true
    TextSieve.read(long).may?(/yek-[0-9]{4}/).should be_false
    TextSieve.read("a page").may?(/key-[0-9]{4}/).should be_false
    TextSieve.read("ab " * 100_000).may?(/key-[0-9]{4}/).should be_false
  end

  # Of the body tables, only patterns with a prefix of three letters or fewer are left to PCRE.
  it "knows a literal of nearly every pattern of the body tables" do
    patterns = Gori::Probe::Passive::Secrets.patterns.map { |entry| {entry[0], entry[1], entry[-1]} } +
               Gori::Probe::Passive::BodyLeaks.error_signatures.map { |entry| {entry[0], entry[1], entry[-1]} }
    blind = patterns.select(&.[2].empty?).map(&.[1])
    blind.size.should be <= 16, blind.join(", ")
    patterns.each do |(pattern, label, _)|
      plain = pattern.source.gsub(/\\(?=[^A-Za-z0-9])/, "")
      TextSieve.literals(pattern).flatten.each { |literal| plain.includes?(String.new(literal)).should be_true, "#{label}: #{String.new(literal)}" }
    end
  end
end
