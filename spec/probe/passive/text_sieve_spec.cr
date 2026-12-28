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
      /abc|defg/                         => [["abc", "defg"]],
      /abc(?=.{0,9}wxyz)/                => [["wxyz"], ["abc"]],
      /\.php(?:<\/b>)? on line (\d+)/    => [[" on line "], [".php"]],
      /"file"\s*:\s*"[^"]+"/             => [["\"file\""]],
      /(?-i:abcd)/                       => [["abcd"]],
      /a{5}bcde/                         => [["bcde"]],
      /a{x}bcde/                         => [["a{x}bcde"]],
      /[\]a-c]defg[^]]/                  => [["defg"]],
      /\\u0026key/                       => [["\\u0026key"]],
      / (?:AKIA|ASIA) [0-9A-Z]{16} /x    => [["AKIA", "ASIA"]],
      /(\w)abc\1defg/                    => [["defg"], ["abc"]],
      /abcd(?!efgh\)|[)(])(?<!ijkl)mnop/ => [["abcd"], ["mnop"]],
    }.each { |pattern, needed| {pattern.source, literals(pattern)}.should eq({pattern.source, needed}) }
  end

  it "asks for nothing that a match can do without" do
    {
      /abcd?/       => [["abc"]],
      /abcd*efg/    => [["abc"], ["efg"]],
      /abcd+efg/    => [["abcd"], ["efg"]],
      /abcd{0,3}/   => [["abc"]],
      /abcd{2}efg/  => [["abcd"], ["efg"]],
      /abcd++efg/   => [["abcd"], ["efg"]],
      /(?:abcd)?ef/ => [] of Array(String),
      /(?:abcd)*/   => [] of Array(String),
      /abcd|\d/     => [] of Array(String),
      /(?:abcd|)ef/ => [] of Array(String),
      /ab/          => [] of Array(String),
      /abcd/i       => [] of Array(String),
      /(?i:abcd)/   => [] of Array(String),
      /(?i:ab)cdef/ => [["cdef"]],
      # Syntax it does not know.
      /(?i)abcd/           => [] of Array(String),
      /abcd\x41/           => [] of Array(String),
      /(?<name>abcd)/      => [] of Array(String),
      /abcd # a comment/x  => [] of Array(String),
      /abcd (?:efgh) ?/x   => [] of Array(String),
      /[[:alpha:]]abcd/    => [] of Array(String),
      /abcé?/              => [] of Array(String),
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

  # Of the body tables, only patterns with a prefix of two letters or none are left to PCRE.
  it "knows a literal of nearly every pattern of the body tables" do
    patterns = Gori::Probe::Passive::Secrets.patterns.map { |entry| {entry[0], entry[1], entry[-1]} } +
               Gori::Probe::Passive::BodyLeaks.error_signatures.map { |entry| {entry[0], entry[1], entry[-1]} }
    blind = patterns.select(&.[2].empty?).map(&.[1])
    blind.size.should be <= 4, blind.join(", ")
    patterns.each do |(pattern, label, _)|
      plain = pattern.source.gsub(/\\(?=[^A-Za-z0-9])/, "")
      TextSieve.literals(pattern).flatten.each { |literal| plain.includes?(String.new(literal)).should be_true, "#{label}: #{String.new(literal)}" }
    end
  end
end
