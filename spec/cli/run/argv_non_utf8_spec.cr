require "../../spec_helper"

# argv is whatever bytes the OS handed us — Crystal builds those Strings without validating
# UTF-8 — and `prepare_query_args` matched a PCRE2 regex straight against them. PCRE2 does not
# fail to match on a bad subject, it RAISES `ArgumentError: Regex match error: UTF-8 error`,
# and `CLI.run` (rescues a broken pipe and Gori::Error) does not catch
# that, so `gori run history $'\xff'` printed a Crystal backtrace out of `main` before any
# store was even opened. Reachable from a plain shell, and realistically from a wrapper script
# interpolating a latin-1 term captured off the wire.
#
# The remedy is the one `read_token_list` in src/gori/cli/run/sequence.cr already uses: scrub
# the SUBJECT of the match, never the value. What gets pushed into the returned arrays is the
# original `a`, so the operator's query bytes reach QL exactly as typed (P7) — the assertions
# below check both halves, because scrubbing the stored value would be the easy wrong fix.
#
# The two sibling sites, `parse_duration` (`--for`) and `parse_numbers` (`--numbers`), took the
# same one-word change, but both end in `abort` on a value that does not match and so cannot be
# exercised in-process; `prepare_query_args` returns, so it carries the behavioural pin.
module Gori::CLI::Run
  def self.prepare_query_args_for_spec(args : Array(String), **options)
    prepare_query_args(args, **options)
  end

  def self.verb_word_for_spec?(sub : String) : Bool
    verb_word?(sub)
  end

  def self.warn_absolute_form_for_spec(target : Store::RuleTarget, part : Store::RulePart, find : String?) : Nil
    warn_absolute_form(target, part, find)
  end
end

private def raw(bytes : Bytes) : String
  String.new(bytes)
end

describe "CLI::Run.prepare_query_args — non-UTF-8 argv" do
  it "classifies an invalid-UTF-8 term instead of raising out of main" do
    junk = raw(Bytes[0xff])
    junk.valid_encoding?.should be_false
    neg, rest = Gori::CLI::Run.prepare_query_args_for_spec([junk])
    neg.should be_empty
    rest.size.should eq(1)
    rest[0].to_slice.should eq(junk.to_slice)
  end

  it "keeps the query term byte-exact — the scrub is the match subject, not the value" do
    # "-host:" + 0xff: a negation term whose VALUE carries the junk byte.
    junk = raw(Bytes[0x2d, 0x68, 0x6f, 0x73, 0x74, 0x3a, 0xff])
    neg, rest = Gori::CLI::Run.prepare_query_args_for_spec([junk])
    rest.should be_empty
    neg.size.should eq(1)
    neg[0].to_slice.should eq(junk.to_slice)
    neg[0].valid_encoding?.should be_false # not silently repaired on its way through
  end

  it "still splits ordinary terms the same way" do
    neg, rest = Gori::CLI::Run.prepare_query_args_for_spec(["host:x", "-path:/b", "-n50", "-k"])
    neg.should eq(["-path:/b"])
    rest.should eq(["host:x", "-n50", "-k"])
  end

  it "preserves a required option value for a command-specific flag or short bundle" do
    negations, args = Gori::CLI::Run.prepare_query_args_for_spec(
      %w[--location -path:/view -aq -path:/query -path:/negation], extra_value_flag: "--location")
    negations.should eq(%w[-path:/negation])
    args.should eq(%w[--location -path:/view -aq -path:/query])
  end

  it "classifies a dotted-field negation as a QL term, not an unknown option" do
    neg, rest = Gori::CLI::Run.prepare_query_args_for_spec(
      ["host:x", "-resp.body:secret", "-req.header:Cookie", "-n50"])
    neg.should eq(["-resp.body:secret", "-req.header:Cookie"])
    rest.should eq(["host:x", "-n50"])
  end
end

# `gori run repeater $'\xff'` and `gori run rewriter add --find $'\xff'` raised out of `main` the
# same way: a regex matched straight against an argv byte. A raw 0xff is a legitimate `--find`
# (P7), so it must reach the rule untouched; only the match subject is scrubbed.
describe "CLI::Run — other regex checks on non-UTF-8 argv" do
  it "reads a non-UTF-8 repeater positional as no subcommand word" do
    Gori::CLI::Run.verb_word_for_spec?(raw(Bytes[0xff])).should be_false
    Gori::CLI::Run.verb_word_for_spec?("bogus").should be_true
    Gori::CLI::Run.verb_word_for_spec?("12").should be_false
  end

  it "checks a non-UTF-8 rewriter --find for an absolute-form line without raising" do
    Gori::CLI::Run.warn_absolute_form_for_spec(Gori::Store::RuleTarget::Request,
      Gori::Store::RulePart::Head, raw(Bytes[0xff])).should be_nil
  end
end
