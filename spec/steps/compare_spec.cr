require "../support/unit"
require "../../src/gori/steps/compare"

private def reply(body : String, status : Int32? = 200, head : String = "") : Gori::Steps::Reply
  Gori::Steps::Reply.new(status, "HTTP/1.1 #{status} X\r\n#{head}\r\n".to_slice, body.to_slice)
end

private def changes(a : Gori::Steps::Reply, b : Gori::Steps::Reply?, v : Gori::Steps::Reply) : Array(String)
  Gori::Steps::Reference.new(a, b).compare(v).changes.map(&.summary)
end

describe Gori::Steps::Reference do
  describe "a JSON body" do
    it "leaves out what the two normal runs disagree on and reports the rest" do
      ref = Gori::Steps::Reference.new(reply(%({"order":"ord-81","paid":true})), reply(%({"order":"ord-92","paid":true})))
      ref.unsteady.should eq(["order"])
      found = ref.compare(reply(%({"order":"ord-103","paid":false})))
      found.changes.map(&.summary).should eq(["paid: true → false"])
      found.changes.first.rows.should eq([{'-', "paid: true"}, {'+', "paid: false"}])
      ref.compare(reply(%({"paid":true,"order":"ord-7"}))).same?.should be_true
    end

    it "reports a moving value that turns into another kind of value" do
      a, b = reply(%({"order":"ord-81"})), reply(%({"order":"ord-92"}))
      changes(a, b, reply(%({"order":null}))).should eq([%(order: "ord-81" → null)])
      changes(a, b, reply(%({"order":"denied"}))).should eq([%(order: "ord-81" → "denied")])
      changes(a, b, reply(%({}))).should eq([%(- order: "ord-81"), "+ $: {}"])
    end

    it "takes a clock for a clock, whatever minute it shows" do
      a = reply(%({"at":"2026-12-23T10:00:01Z","n":1}))
      b = reply(%({"at":"2026-12-23T10:00:02Z","n":1}))
      changes(a, b, reply(%({"at":"2026-12-24T11:59:59.120Z","n":1}))).should be_empty
      # The same in both normal runs, so it does not move by itself: another account's date.
      changes(a, a, b).should eq([%(at: "2026-12-23T10:00:01Z" → "2026-12-23T10:00:02Z")])
    end

    it "does not pair the rows of a list that grows on every run" do
      a = reply(%({"orders":[{"id":1}],"total":5}))
      b = reply(%({"orders":[{"id":2},{"id":1}],"total":5}))
      ref = Gori::Steps::Reference.new(a, b)
      ref.compare(reply(%({"orders":[{"id":3},{"id":2},{"id":1}],"total":0}))).changes.map(&.summary).should eq(["total: 5 → 0"])
    end

    it "names a member in the path grammar Retest reads" do
      found = changes(reply(%({"a b":{"c":[1]}})), nil, reply(%({"a b":{"c":[2]}})))
      found.should eq([%($["a b"].c[0]: 1 → 2)])
    end
  end

  describe "a text body" do
    it "learns the shape of the lines that move" do
      page = ->(token : String, line : String) { reply("<html>\n<input name=csrf value=\"#{token}\">\n<p>#{line}</p>\n") }
      a, b = page.call("8f3a11", "Paid"), page.call("77bc02", "Paid")
      ref = Gori::Steps::Reference.new(a, b)
      ref.unsteady.should eq(["1 body line"])
      ref.compare(page.call("0d9e41", "Paid")).same?.should be_true
      ref.compare(page.call("0d9e41", "Not paid")).changes.map(&.summary).should eq(["- <p>Paid</p> + <p>Not paid</p>"])
    end

    it "splits a page served as one line at its tags" do
      filler = "<b>x</b>" * 60
      a = reply("#{filler}<i>order 81</i><p>Paid</p>")
      b = reply("#{filler}<i>order 92</i><p>Paid</p>")
      changes(a, b, reply("#{filler}<i>order 95</i><p>Unpaid</p>")).should eq(["- <p>Paid + <p>Unpaid"])
    end

    it "does not let a body that is one random token hide a refusal" do
      a, b = reply("8f3a11"), reply("77bc02")
      changes(a, b, reply("19aa40")).should be_empty
      changes(a, b, reply("denied")).should eq(["- 8f3a11 + denied"])
    end

    it "compares a page that replaced a JSON answer as text" do
      changes(reply(%({"ok":true})), nil, reply("<h1>Login</h1>")).should eq([%(- {"ok":true} + <h1>Login</h1>)])
    end
  end

  it "compares a binary body as a whole" do
    a = Gori::Steps::Reply.new(200, nil, Bytes[1, 0, 2])
    found = Gori::Steps::Reference.new(a).compare(Gori::Steps::Reply.new(200, nil, Bytes[1, 0, 3]))
    found.changes.size.should eq(1)
    found.note.to_s.should contain("compared as a whole")
    Gori::Steps::Reference.new(a, Gori::Steps::Reply.new(200, nil, Bytes[1, 0, 4]))
      .compare(Gori::Steps::Reply.new(200, nil, Bytes[1, 0, 3])).same?.should be_true
  end

  describe "the head" do
    it "reports the status, where a redirect goes, and which cookies are set" do
      a = reply("", 302, "Location: /order/81\r\nSet-Cookie: sid=1; Path=/\r\nDate: x\r\n")
      b = reply("", 302, "Location: /order/92\r\nSet-Cookie: sid=2; Path=/\r\nDate: y\r\n")
      changes(a, b, reply("", 302, "Location: /order/95\r\nSet-Cookie: sid=3\r\n")).should be_empty
      changes(a, b, reply("", 302, "Location: /login\r\n")).should eq(["Location: /order/81 → /login", "- Set-Cookie: sid"])
      changes(a, b, reply("", 403)).first.should eq("HTTP status: 302 → 403")
    end

    it "accepts either status when the normal run gave both" do
      a, b = reply("", 200), reply("", 409)
      changes(a, b, reply("", 409)).should be_empty
      changes(a, b, reply("", 500)).should eq(["HTTP status: 200 → 500"])
    end
  end

  it "counts the rest behind the first change" do
    found = Gori::Steps::Reference.new(reply(%({"a":1,"b":1,"c":1}))).compare(reply(%({"a":2,"b":2,"c":2})))
    found.summary.should eq("a: 1 → 2 (+2 more)")
  end
end
