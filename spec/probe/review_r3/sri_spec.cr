require "../../spec_helper"
require "../../support/probe_harness"

# Round-3 adversarial review of the `fonts.googleapis.com` exemption in the `sri` rule. Each
# example states the behaviour the rule SHOULD have; the ones marked FAILS are the findings.

private def r3_sri(store, body : String) : Array(String?)
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", body: body)
  probe_check(Gori::Probe::Passive::Sri.new, detail).map(&.evidence)
end

describe "review r3: sri (Google Fonts exemption)" do
  # The exemption's reason is that the CSS is negotiated per User-Agent. That is a property of
  # the stylesheet endpoints (`/css`, `/css2`, `/icon`), not of the host: a `<script src>` there
  # is not User-Agent CSS and can be pinned or not like any other third-party script. The host
  # serves no JavaScript that I know of, so this is about the exemption being wider than its
  # stated reason, not about a known exposure.
  it "FAILS (FN): still reports a <script> loaded from the exempt host" do
    with_store do |store|
      r3_sri(store, %(<script src="https://fonts.googleapis.com/loader.js"></script>))
        .should eq(["fonts.googleapis.com"])
    end
  end

  # A browser ends the authority of an http(s) URL at a backslash (WHATWG URL, authority state),
  # so this script is fetched from evil.test and `@fonts.googleapis.com/x.js` is its path. The
  # rule ends the authority only at `/ ? #`, drops what it takes for userinfo and is left with
  # the exempt host. Before the exemption the tag was at least reported (under the wrong name);
  # now a third-party script is dropped without a row. Hostile markup only, hence low weight.
  it "FAILS (FN): still reports a script whose real host hides behind a backslash userinfo" do
    with_store do |store|
      r3_sri(store, %(<script src="https://evil.test\\@fonts.googleapis.com/x.js"></script>))
        .should_not be_empty
    end
  end

  it "keeps the exemption for the stylesheet endpoints (passes)" do
    with_store do |store|
      r3_sri(store, %(<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Inter">) +
                    %(<link rel="stylesheet" href="https://fonts.googleapis.com/icon?family=Material+Icons">))
        .should be_empty
    end
  end
end
