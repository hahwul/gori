require "../spec_helper"

private alias F = Gori::Fuzz

describe "Fuzz::Matcher#spec_error" do
  it "is nil for every valid spelling of a numeric and a status spec" do
    m = F::Matcher.new
    m.match_status = "200, 2xx, >=400, <500, 301-302, =404"
    m.filter_status = "5xx"
    m.match_size = ">100, 1-5, =7, <=9, 42"
    m.match_time = ">=5000"
    m.filter_grpc = "7, 1-16, >0"
    m.match_words = ""       # blank = unconstrained, not an error
    m.filter_lines = "  ,  " # only empty terms = unconstrained
    m.spec_error.should be_nil
  end

  it "names the first term that can never fire, and which dimension it is on" do
    m = F::Matcher.new
    m.match_size = "1500,1O00"
    m.spec_error.not_nil!.should contain("match size spec")
    m.spec_error.not_nil!.should contain("\"1O00\"")

    m = F::Matcher.new
    m.filter_status = "2OO"
    m.spec_error.not_nil!.should contain("filter status spec")
    m.spec_error.not_nil!.should contain("2xx") # the remedy names the class form

    m = F::Matcher.new
    m.match_time = ">= fast"
    m.spec_error.not_nil!.should contain("match time spec")

    m = F::Matcher.new
    m.match_status = ">=abc"
    m.spec_error.should_not be_nil
  end

  it "validates exactly what the compiled predicate would refuse to match" do
    F::Predicate.invalid_num_term("1O00").should eq("1O00")
    F::Predicate.invalid_num_term(">=x").should eq(">=x")
    F::Predicate.invalid_num_term("100-200,>5").should be_nil
    F::Predicate.invalid_status_term("2OO").should eq("2OO")
    F::Predicate.invalid_status_term("2xx,>=4xx,404,200-299").should be_nil
    F::Predicate.invalid_status_term("6xx").should eq("6xx") # no such class
  end

  # `--mc 299-200` ran the whole sweep and matched nothing.
  it "names a range written backwards" do
    F::Predicate.invalid_num_term("1-5,500-100").should eq("500-100")
    F::Predicate.invalid_status_term("404,299-200").should eq("299-200")
    F::Predicate.invalid_status_term("200-200").should be_nil
  end

  # Commas alone name nothing to match: the dimension took them as a rule no response passes.
  it "reads a spec of commas alone as no spec" do
    m = F::Matcher.new
    m.match_status = ","
    m.match_size = " , "
    m.constrained?.should be_false
    m.build(F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice),
      Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "ok".to_slice,
        Gori::Proxy::Codec::Http1.parse_response_head("HTTP/1.1 200 OK\r\n\r\n".to_slice), 1_i64)).matched?.should be_true
    m.match_status = "404"
    m.constrained?.should be_true
  end

  # Commas alone are no rule, so as a stop condition they ended the run at its first answer.
  it "refuses a stop condition that names nothing" do
    {"status:,", "size: , ", "!words:,"}.each do |spec|
      m = F::Matcher.new
      m.stop_condition = F::Matcher.new.tap { |cond| F.apply_stop_term(spec, cond).should be_nil }
      m.spec_error.should eq("stop condition names nothing to stop on")
    end
    m = F::Matcher.new
    m.stop_condition = F::Matcher.new.tap { |cond| F.apply_stop_term("status:500,", cond).should be_nil }
    m.spec_error.should be_nil
  end

  it "reports an invalid UTF-8 status term instead of raising from PCRE2" do
    invalid = String.new(Bytes[0xff])
    F::Predicate.invalid_status_term(invalid).should eq(invalid)
  end
end
