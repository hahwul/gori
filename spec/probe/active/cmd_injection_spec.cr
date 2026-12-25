require "html"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "cmd_injection"

private def query_q(req : String) : String
  target = req.lines.first.split(' ')[1]
  pair = target.partition('?')[2].split('&').find(&.starts_with?("q=")) || return ""
  URI.decode_www_form(pair[2..])
end

private def page_flow(store, target = "/diag?q=hi")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target)
end

private def origin(status = "200 OK", &block : String -> String)
  ProbeSimOrigin.new(->(req : String) { {status, "Content-Type: text/html\r\n", block.call(query_q(req))} })
end

private def run_with(o, target = "/diag?q=hi") : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store { |store| out = probe_run_only(ID, page_flow(store, target), o) }
  out
end

{% unless flag?(:win32) %}
  # A real /bin/sh running `template` with the parameter spliced in, stdout and stderr returned.
  private def shell(template : String, value : String) : String
    io = IO::Memory.new
    Process.run("/bin/sh", ["-c", template.sub("V", value)], output: io, error: io)
    "<pre>#{io}</pre>"
  end
{% end %}

# cmd.exe's reading of `cmd /c ping V`: `&` separates commands, `echo` prints its text and CRLF,
# `set /a` prints the value with no newline, anything else prints nothing.
private def cmd_exe(value : String) : String
  String.build do |io|
    ("ping " + value).split('&').each do |c|
      c = c.strip
      if c.starts_with?("echo ")
        io << c[5..] << "\r\n"
      elsif m = c.match(/\Aset \/a (\d+)\*(\d+)\z/)
        io << m[1].to_i64 * m[2].to_i64
      end
    end
  end
end

private def resp(body : String, status = 200, error : String? = nil) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, error ? nil : body.to_slice, nil, 1_i64, error)
end

describe A::CmdInjection do
  rule = A::CmdInjection.new

  describe "fires" do
    {% unless flag?(:win32) %}
      {
        "an unquoted argument the command echoes"           => "echo report: V",
        "an unquoted argument the command never prints"     => "true V",
        "a double-quoted argument the command echoes"       => %(echo "V"),
        "a double-quoted argument the command never prints" => %(test -n "V"),
        "a single-quoted argument the command never prints" => "test -n 'V'",
        "a single-quoted argument the command echoes"       => "echo 'V'",
        "an argument inside a longer pipeline"              => "printf %s V | wc -c",
      }.each do |context, template|
        it "on a real /bin/sh with #{context}" do
          dets = run_with(origin { |v| shell(template, v) })
          dets.map(&.code).should eq(["cmd_injection"])
          dets.first.severity.should eq(Gori::Store::Severity::Critical)
          dets.first.evidence.should eq("q")
        end
      end
    {% end %}

    {% unless flag?(:win32) %}
      it "reaches each sh context through the form written for it" do
        x, y = 3301, 4507
        payload = A::CmdInjection.payload("gqabcdef01", x, y)
        forms = ->(template : String) do
          out = shell(template, "hi" + payload)
          A::CmdInjection::FORMS.select do |f|
            c = "gqabcdef01#{f}"
            i = out.index(c)
            j = i && out.index(c, i + c.size)
            !!(i && j && out[(i + c.size)...j].includes?((x * y).to_s))
          end
        end
        {"true V", "echo report: V"}.each { |t| forms.call(t).should contain('n') }
        {"true V", "echo report: V"}.each { |t| forms.call(t).should contain('u') }
        forms.call(%(test -n "V")).should eq(['d'])
        forms.call("test -n 'V'").should eq(['s'])
      end
    {% end %}

    it "on cmd.exe, through set /a" do
      run_with(origin { |v| "<pre>#{cmd_exe(v)}</pre>" }).map(&.code).should eq(["cmd_injection"])
    end

    it "on cmd.exe output rendered with <br> line breaks" do
      run_with(origin { |v| "<div>#{cmd_exe(v).gsub("\r\n", "<br>")}</div>" }).map(&.code).should eq(["cmd_injection"])
    end

    it "on cmd.exe output inside JSON, as one string and as an array of lines" do
      run_with(origin { |v| {output: cmd_exe(v)}.to_json }).map(&.code).should eq(["cmd_injection"])
      run_with(origin { |v| {lines: cmd_exe(v).split("\r\n")}.to_json }).map(&.code).should eq(["cmd_injection"])
    end

    it "names only the injectable parameter" do
      {% unless flag?(:win32) %}
        o = ProbeSimOrigin.new(->(req : String) {
          {"200 OK", "", shell("echo V", query_q(req)) + "<p>other: " + HTML.escape(req.lines.first) + "</p>"}
        })
        run_with(o, "/diag?a=1&q=hi&z=2").map(&.evidence).should eq(["q"])
      {% end %}
    end
  end

  it "reads past the page's own copy of the value" do
    sent = ""
    page = origin do |v|
      sent = v
      marks = v.scan(/(gq[0-9a-f]{8}n)\$\(\((\d+)\*(\d+)\)\)/).first
      out = "#{marks[1]}#{marks[2].to_i64 * marks[3].to_i64}#{marks[1]}"
      "<input value=\"#{HTML.escape(v)}\"><pre>#{out}</pre>"
    end
    run_with(page).size.should eq(1), sent
    echo = origin { |v| "<input value=\"#{HTML.escape(v)}\"><p>#{HTML.escape(v)}</p>" }
    run_with(echo).should be_empty
  end

  describe "refuses" do
    it "a verbatim or HTML-escaped reflection of the payload" do
      run_with(origin { |v| "<p>#{v}</p>" }).should be_empty
      run_with(origin { |v| "<p>#{HTML.escape(v)}</p>" }).should be_empty
    end

    {% unless flag?(:win32) %}
      it "a shell that ran the payload, answered with a 5xx" do
        run_with(origin("500 Internal Server Error") { |v| shell("echo V", v) }).should be_empty
      end
    {% end %}

    it "a product outside the canary region, a product in either leg only, and an errored send" do
      with_store do |store|
        detail = page_flow(store)
        plan = rule.plan(detail).not_nil!
        prod = plan.params.find!(&.location.==(A::CmdInjection::PRODUCTS))
        c = plan.params.first.canary + "u"
        pa, pb = prod.name, prod.canary
        rule.detections_all(plan, [resp("#{pa} #{c}x#{c}"), resp("#{pb} #{c}x#{c}")], detail).should be_empty
        rule.detections_all(plan, [resp("#{c}#{pa}#{c}"), resp("#{c}x#{c}")], detail).should be_empty
        rule.detections_all(plan, [resp("#{c}x#{c}"), resp("#{c}#{pb}#{c}")], detail).should be_empty
        rule.detections_all(plan, [resp("#{c}#{pa}#{c}"), resp("#{c}#{pa}#{c}")], detail).should be_empty
        rule.detections_all(plan, [resp("#{c}#{pa}#{c}"), resp("", error: "connection reset")], detail).should be_empty
        rule.detections_all(plan, [resp("#{c}#{pa}#{c}"), resp("#{c}#{pb}#{c}", 503)], detail).should be_empty
        rule.detections_all(plan, [resp("#{c}#{pa}#{c}"), resp("#{c}#{pb}#{c}")], detail).size.should eq(1)
      end
    end

    it "never sends a product, only its operands" do
      with_store do |store|
        detail = page_flow(store)
        20.times do
          plan = rule.plan(detail).not_nil!
          prod = plan.params.find!(&.location.==(A::CmdInjection::PRODUCTS))
          prod.name.should_not eq(prod.canary)
          prod.name.size.should eq(8)
          {plan.request, plan.followups[0]}.each do |req|
            text = String.new(req)
            text.should_not contain(prod.name)
            text.should_not contain(prod.canary)
            query_q(text).should_not contain(prod.name)
            query_q(text).should_not contain(prod.canary)
          end
        end
      end
    end

    it "an origin that evaluates any a*b in place, a calculator rather than a shell" do
      calc = origin { |v| "<p>" + v.gsub(/(\d+)\*(\d+)/) { "#{$1.to_i64 * $2.to_i64}" } + "</p>" }
      run_with(calc).should be_empty
    end

    it "an origin that evaluates the parenthesised ((a*b)) in place, leaving the $ behind" do
      calc = ProbeSimOrigin.new(->(req : String) {
        target = req.lines.first.split(' ')[1]
        pair = target.partition('?')[2].split('&').find(&.starts_with?("q=")) || ""
        v = URI.decode_www_form(pair.lchop("q="))
        {"200 OK", "Content-Type: text/html\r\n", "<p>" + v.gsub(/\(\((\d+)\*(\d+)\)\)/) { "#{$1.to_i64 * $2.to_i64}" } + "</p>"}
      })
      with_store do |store|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: "/calc?q=1")
        probe_run_only("cmd_injection", detail, calc).should be_empty
      end
    end

    it "an origin evaluating template expressions (ssti's polyglot cannot satisfy this rule)" do
      engine = origin { |v| "<p>" + v.gsub(/\{\{(\d+)\*(\d+)\}\}|\$\{(\d+)\*(\d+)\}/) { "#{($1? || $3).to_i * ($2? || $4).to_i}" } + "</p>" }
      run_with(engine).should be_empty
    end

    {% unless flag?(:win32) %}
      it "and its own payload cannot satisfy ssti on a real shell" do
        with_store do |store|
          probe_run_only("ssti", page_flow(store), origin { |v| shell("echo V", v) }).should be_empty
        end
        run_with(origin { |v| shell("echo V", v) }).map(&.code).should eq(["cmd_injection"])
      end
    {% end %}
  end

  describe "budget" do
    it "sends the second product only after the first one came back" do
      with_store do |store|
        inert = origin { |v| "<p>#{v}</p>" }
        probe_run_only("cmd_injection", page_flow(store), inert).should be_empty
        inert.wire.size.should eq(1)
        shelled = origin { |v| cmd_exe(v) }
        probe_run_only("cmd_injection", page_flow(store), shelled).size.should eq(1)
        shelled.wire.size.should eq(2)
      end
    end

    it "covers every parameter in one request per product, GET by default" do
      with_store do |store|
        plan = rule.plan(page_flow(store, "/diag?a=1&b=2&q=3")).not_nil!
        (plan.followups.size - plan.standby.size).should eq(1)
        plan.params.count(&.location.!=(A::CmdInjection::PRODUCTS)).should eq(3)
        rule.requests_per_flow.should eq(1..12)
        post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/diag?q=1", method: "POST")
        rule.plan(post).should be_nil
        rule.plan(post, A::Options.new(allow_unsafe: true)).should_not be_nil
      end
    end

    it "appends to the value instead of replacing it" do
      with_store do |store|
        plan = rule.plan(page_flow(store)).not_nil!
        query_q(String.new(plan.request)).should start_with("hi&echo ")
      end
    end

    it "keys dedup_key exactly as plan does" do
      with_store do |store|
        ["/s?q=1", "/s?a=1&b=2", "/s"].each do |t|
          d = page_flow(store, t)
          rule.dedup_key(d).should eq(rule.plan(d).try(&.dedup_key))
        end
      end
    end
  end
end
