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

    it "tells a list that grew from a row that gained a field" do
      a = reply(%({"rows":[{"price":5},{"price":7}]}))
      b = reply(%({"rows":[{"price":5,"warning":"low"},{"price":7}]}))
      ref = Gori::Steps::Reference.new(a, b)
      ref.unsteady.should eq(["rows[0].warning"])
      ref.compare(reply(%({"rows":[{"price":5},{"price":0}]}))).changes.map(&.summary).should eq(["rows[1].price: 7 → 0"])
    end

    it "pairs objects that are named by a new id on every run" do
      doc = ->(id : Int32, total : Int32) { reply(%({"carts":{"#{id}":{"id":#{id},"total":#{total}}}})) }
      ref = Gori::Steps::Reference.new(doc.call(81, 5), doc.call(82, 5))
      ref.unsteady.should eq(["carts.*.id"])
      ref.compare(doc.call(83, 5)).same?.should be_true
      ref.compare(doc.call(83, 0)).changes.map(&.summary).should eq(["carts.*.total: 5 → 0"])
    end

    it "does not pair a map from ids that grows, and still sees what is not an id" do
      a, b = reply(%({"u1":{"n":1}})), reply(%({"u1":{"n":1},"u2":{"n":2}}))
      changes(a, b, reply(%({"u1":{"n":1},"u2":{"n":2},"u3":{"n":3}}))).should be_empty
      changes(a, b, reply(%({"error":"login"}))).should eq([%(+ error: "login")])
    end

    it "compares long values whole, and shows where they part" do
      long = "a" * 600
      found = changes(reply(%({"html":"#{long}Paid"})), nil, reply(%({"html":"#{long}Unpaid"})))
      found.should eq([%(html: …#{"a" * 40}Paid" → …#{"a" * 40}Unpaid")])
    end

    it "says when a body has more values than it reads" do
      rows = (0..Gori::Steps::JsonFacts::MAX_VALUES).join(',')
      found = Gori::Steps::Reference.new(reply("[#{rows}]")).compare(reply("[#{rows},1]"))
      found.same?.should be_true
      found.note.to_s.should contain("first #{Gori::Steps::JsonFacts::MAX_VALUES} values")
    end

    # Each value holds its own path: 450 KB of name over 20,000 values took 5 GB.
    it "leaves out what is under a name too long to keep, and says so" do
      name = "k" * (Gori::Steps::JsonFacts::MAX_PATH + 1)
      facts = Gori::Steps::JsonFacts.new(Gori::Steps::JsonFacts.parse(%({"#{name}":[1,2],"paid":true})).not_nil!)
      facts.values.should eq({"paid" => "true"})
      facts.cut?.should be_true
      found = Gori::Steps::Reference.new(reply(%({"#{name}":[1,2],"paid":true})))
        .compare(reply(%({"#{name}":[1,3],"paid":false})))
      found.changes.map(&.summary).should eq(["paid: true → false"])
      found.note.to_s.should contain("paths up to #{Gori::Steps::JsonFacts::MAX_PATH} bytes")
    end

    it "compares a body in another charset byte for byte" do
      doc = ->(n : Int32, word : Bytes) do
        Gori::Steps::Reply.new(200, nil, IO::Memory.new.tap { |io| io << %({"msg":"#{n} ); io.write(word); io << %("}) }.to_slice)
      end
      received, refused = Bytes[0xc1, 0xa2, 0xbc, 0xf6], Bytes[0xbd, 0xc7, 0xc6, 0xd0]
      a, b = doc.call(1081, received), doc.call(1082, received)
      changes(a, b, doc.call(1083, received)).should be_empty
      changes(a, a, doc.call(1081, refused)).should eq([%(msg: "1081 \\xC1\\xA2\\xBC\\xF6" → "1081 \\xBD\\xC7\\xC6\\xD0")])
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

    it "does not take a total for another order number" do
      page = ->(order : Int32, total : String) { reply("<tr>\n<td>#{order}</td>\n<td>#{total}</td>\n</tr>") }
      a, b = page.call(1081, "90.00"), page.call(1082, "90.00")
      changes(a, b, page.call(1083, "90.00")).should be_empty
      changes(a, b, page.call(1083, "0.00")).should eq(["- <td>90.00</td> + <td>0.00</td>"])
      # With a row more, too: the moving line is looked for and the rest is not.
      changes(a, b, reply("<p>Sale</p>\n<tr>\n<td>1083</td>\n<td>0.00</td>\n</tr>"))
        .should eq(["+ <p>Sale</p>", "- <td>90.00</td> + <td>0.00</td>"])
    end

    it "lets a list on a page grow, and still reads its rows" do
      page = ->(rows : Array({Int32, String}), total : String) do
        body = rows.join { |(id, state)| "<tr>\n<td>ord-#{id}</td>\n<td>#{state}</td>\n</tr>\n" }
        reply("<table>\n#{body}</table>\n<p>#{total}</p>")
      end
      old = [{80, "Paid"}, {79, "Paid"}]
      a, b = page.call([{81, "Paid"}, *old], "90"), page.call([{82, "Paid"}, {81, "Paid"}, *old], "90")
      now = [{84, "Paid"}, {83, "Paid"}, {82, "Paid"}, {81, "Paid"}, *old]
      changes(a, b, page.call(now, "90")).should be_empty
      changes(a, b, page.call(now, "0")).should eq(["- <p>90</p> + <p>0</p>"])
      now[0] = {84, "Unpaid"}
      changes(a, b, page.call(now, "90")).should eq(["+ <td>Unpaid</td>"])
    end

    it "compares a long page that moves at both ends" do
      page = ->(n : Int32, middle : String) do
        rows = (0..4_000).map { |i| "<li>row #{i}</li>" }
        rows[2_000] = middle
        reply("<meta csrf=#{n}>\n#{rows.join('\n')}\n<p>built #{n}</p>")
      end
      ref = Gori::Steps::Reference.new(page.call(81, "Paid"), page.call(92, "Paid"))
      ref.unsteady.should eq(["2 body lines"])
      ref.compare(page.call(95, "Paid")).same?.should be_true
      ref.compare(page.call(95, "Unpaid")).changes.map(&.summary).should eq(["- Paid + Unpaid"])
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

  it "does not take any answer for a binary body that moves by itself" do
    body = ->(n : Int32) { Bytes.new(600, 0_u8).tap { |b| b[1] = n.to_u8 } }
    ref = Gori::Steps::Reference.new(Gori::Steps::Reply.new(200, nil, body.call(1)), Gori::Steps::Reply.new(200, nil, body.call(2)))
    ref.compare(Gori::Steps::Reply.new(200, nil, body.call(3))).same?.should be_true
    ref.compare(reply("")).changes.size.should eq(1)
    ref.compare(reply("Access denied")).changes.size.should eq(1)
    ref.compare(Gori::Steps::Reply.new(200, nil, Bytes[1, 0, 3])).changes.size.should eq(1)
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
