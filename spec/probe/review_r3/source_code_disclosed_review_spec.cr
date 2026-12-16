require "../../spec_helper"
require "../../support/probe_harness"

# Round 3 adversarial review of `source_code_disclosed`. Every example states a claim the rule
# does not meet today, so every example here is expected to FAIL until the rule changes.

private alias Src = Gori::Probe::Passive::SourceCodeDisclosed

private PHP   = "<?php\nrequire_once __DIR__ . '/lib/db.php';\n$pdo = new PDO($dsn, $user, $pass);\n"
private SHELL = "<?php system($_GET['c']); ?>"

private def html(inner : String) : String
  "<!doctype html><html><head><title>Shop</title></head><body>#{inner}</body></html>"
end

private def evidence(ct : String?, body : String, headers = "", req_headers = "") : Array(String?)
  found = [] of String?
  with_store do |store|
    head = "HTTP/1.1 200 OK\r\n#{ct ? "Content-Type: #{ct}\r\n" : ""}#{headers}\r\n"
    detail = probe_capture_flow(store, head, content_type: ct, body: body, req_headers: req_headers)
    found = probe_check(Src.new, detail).map(&.evidence)
  end
  found
end

describe "source_code_disclosed, round 3 review" do
  # FP. PHP sends `text/html` unless told otherwise, so `echo json_encode($x)` is JSON typed
  # as HTML, and json_encode leaves `<` alone. A help string or a stored snippet in that JSON
  # is data in a string, not a template the server failed to run. Shape: knowledge of PHP's
  # default type and of json_encode; the documents are constructions. The inline scan could
  # require the body to open with `<`.
  it "refuses a JSON document PHP served under its default text/html" do
    obj = %({"success":true,"data":{"help":"Add <?php echo do_shortcode('[gallery]'); ?> to your theme."}})
    evidence("text/html; charset=UTF-8", obj).should be_empty
    evidence("text/html; charset=UTF-8", %([{"id":1,"code":"<?php the_content(); ?>"}])).should be_empty
    evidence("text/html; charset=UTF-8", %(cb({"html":"<?php echo 1 ?>"}))).should be_empty
  end

  # FP. `echoed?` reads the request target and body only. A log-poisoning payload rides in
  # User-Agent, Referer or a cookie, and a page that prints one of those back is reflecting
  # the operator's own bytes. Shape: knowledge of the technique; the pages are constructions.
  it "refuses a page that reflects a PHP payload the request carried in a header" do
    evidence("text/html", html("<p>Your browser: #{SHELL}</p>"), req_headers: "User-Agent: #{SHELL}\r\n").should be_empty
    evidence("text/html", html("<p>Back to #{SHELL}</p>"), req_headers: "Referer: https://acme.test/#{SHELL}\r\n").should be_empty
    evidence("text/plain", "#{SHELL}\n", req_headers: "User-Agent: #{SHELL}\r\n").should be_empty
  end

  # FP, the walk loses its place. After `<!--` inside a script, a nested `<script` puts the
  # HTML tokenizer in the double-escaped state, where `</script>` does not end the element;
  # it ends at the `</script>` after `-->`. The walk ends the element at the first `</script>`
  # and reads the rest of the script as markup. Shape: the HTML tokenizer's script-data states
  # (sure); the page is a construction in the old "hide the script from old browsers" style.
  it "refuses a PHP tag inside a script that is still open after a nested end tag" do
    page = html("<script><!--\ndocument.write('<script src=\"a.js\"></script>');\n" \
                "var sample = '<?php echo 1 ?>';\n//--></script>")
    evidence("text/html", page).should be_empty
  end

  # FP, contrived: three places a browser holds the tag as comment or attribute data while
  # the walk believes it is back in markup. A `<!` that is not `<!--` opens a bogus comment
  # running to the next `>`; an end tag may carry attributes, which are parsed and dropped;
  # and a quote inside an unquoted value is data to the tokenizer but opens a value in the
  # walk, which then closes the tag one attribute early. Shape: tokenizer rules (sure); no
  # real page is claimed.
  it "refuses a PHP tag held inside a bogus comment, an end tag or a later attribute" do
    evidence("text/html", html("<!ELEMENT x <?php echo 1 ?>>")).should be_empty
    evidence("text/html", html("<p>x</p title=\"<?php echo 1 ?>\">")).should be_empty
    evidence("text/html", html("<a b=c=\"x d=\"y><?php echo 1 ?>\">l</a>")).should be_empty
  end

  # Known FP (a raw view with neither an attachment header nor a sandbox CSP) that looks cheap
  # to narrow: a static server that fails to run a script sends no Content-Disposition at
  # all, while an application streaming a stored file names it. Shape: memory of GitLab's raw
  # endpoint (`inline`) and Gitea's (`inline; filename=`, next to its sandbox CSP); medium.
  it "refuses a raw view that names the file in an inline Content-Disposition" do
    evidence("text/plain; charset=utf-8", PHP, headers: "Content-Disposition: inline\r\n").should be_empty
    evidence("text/plain; charset=utf-8", PHP, headers: "Content-Disposition: inline; filename=\"index.php\"\r\n").should be_empty
  end
end
