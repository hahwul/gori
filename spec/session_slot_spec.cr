require "./spec_helper"

# `Gori::SessionSlot` — the type an Authorize identity and a session slot BOTH are.
#
# The overlay half is exercised from the Authorize side already (`spec/authorize/identity_spec.cr`,
# which drives it through the alias); what is pinned here is what slots added and what a slot
# must never do: the `rules` membership field, its ON-DISK compatibility in both directions,
# and the header-only invariant that lets a slot be applied to bytes the operator did not author.

private alias Slot = Gori::SessionSlot

private def head(*lines : String) : Bytes
  (lines.join("\r\n") + "\r\n\r\n").to_slice
end

describe Gori::SessionSlot do
  describe "extract-rule membership" do
    it "claims a rule by binding name, case-sensitively" do
      slot = Slot.new("admin", rules: ["SESSION", "CSRF"])
      slot.claims?("SESSION").should be_true
      slot.claims?("CSRF").should be_true
      slot.claims?("session").should be_false
      slot.claims?("OTHER").should be_false
    end

    it "claims nothing by default, which is what every identity written before slots is" do
      Slot.new("anon", remove_headers: ["Cookie"]).rules.should be_empty
      Slot.as_captured.rules.should be_empty
    end

    it "carries membership through with_baseline and the overlay through with_rules" do
      slot = Slot.new("admin", set_headers: [{"Cookie", "s=1"}], rules: ["SESSION"])
      slot.with_baseline(true).rules.should eq(["SESSION"])
      slot.with_baseline(true).set_headers.should eq([{"Cookie", "s=1"}])
      slot.with_rules(["A", "B"]).set_headers.should eq([{"Cookie", "s=1"}])
      slot.with_rules(["A", "B"]).rules.should eq(["A", "B"])
    end
  end

  describe ".serialize / .parse_json" do
    it "round-trips a slot with headers and rule membership" do
      slots = [
        Slot.as_captured,
        Slot.new("admin", set_headers: [{"Cookie", "session=AAA"}], rules: ["SESSION"]),
        Slot.new("anon", remove_headers: ["Cookie", "Authorization"]),
      ]
      back = Slot.parse_json(Slot.serialize(slots))
      back.map(&.name).should eq(["as-captured", "admin", "anon"])
      back[1].rules.should eq(["SESSION"])
      back[1].set_headers.should eq([{"Cookie", "session=AAA"}])
      back[2].rules.should be_empty
      back.count(&.baseline?).should eq(1)
    end

    # FORWARD compatibility, and the reason `rules` is omitted when empty: an older gori
    # reading this blob has to see the identities it always saw, and a `rules` key it does
    # not know would be one more thing its tolerant reader has to skip.
    it "omits the rules key entirely when a slot claims nothing" do
      json = Slot.serialize([Slot.new("anon", remove_headers: ["Cookie"])])
      json.includes?("rules").should be_false
      json.includes?("remove").should be_true
    end

    # No deleted session's id negates to Int64::MIN, so only a foreign row holds it, and every
    # `-id` on it raised (`SessionRefresh.step_labels` failed MCP list_session_slots whole).
    it "drops an Int64::MIN refresh step and keeps an ordinary detached one" do
      back = Slot.parse_json(%([{"name":"admin","refresh":[-9223372036854775808,-5,7]}]))
      back[0].refresh.should eq([-5_i64, 7_i64])
    end

    # BACKWARD compatibility: the blob every existing project already has on disk.
    it "reads a pre-slot identities blob as slots that claim nothing" do
      legacy = %([{"name":"admin","baseline":false,"set":[{"name":"Cookie","value":"s=1"}],"remove":[]}])
      back = Slot.parse_json(legacy)
      back.size.should eq(1)
      back[0].name.should eq("admin")
      back[0].set_headers.should eq([{"Cookie", "s=1"}])
      back[0].rules.should be_empty
    end

    it "degrades a malformed blob to no slots rather than raising" do
      Slot.parse_json("not json").should be_empty
      Slot.parse_json("{}").should be_empty
      Slot.parse_json(nil).should be_empty
      Slot.parse_json("").should be_empty
    end

    # `\d` matched a non-ASCII digit that `to_i64` then refused by raising, out of a parse
    # that an imported archive's settings row reaches before any validation.
    it "refuses a TTL in non-ASCII digits rather than raising" do
      Slot::RefreshBefore.parse?("ttl=٣").should be_nil
      Slot.parse_json(%([{"name":"a","refresh_before":"ttl=٣"}])).map(&.name).should eq(["a"])
    end

    # argv and a JSON string can both carry bytes that are not UTF-8, and PCRE2 RAISES on such a
    # subject rather than failing to match: `gori run session add --refresh-before $'\xff'`
    # printed a backtrace out of `main`.
    it "refuses a policy that is not valid UTF-8 rather than raising" do
      Slot::RefreshBefore.parse?(String.new(Bytes[0x74, 0x74, 0x6c, 0x3d, 0xff])).should be_nil
    end

    it "skips a malformed entry and keeps the rest" do
      raw = %([{"set":[]},{"name":"ok","rules":["A","",7]}])
      back = Slot.parse_json(raw)
      back.map(&.name).should eq(["ok"])
      # An empty name and a non-string are dropped; the readable ones survive.
      back[0].rules.should eq(["A"])
    end
  end

  describe ".overlay_wire" do
    # THE invariant the whole feature rests on. A slot is applied to bytes the operator did
    # not author — a captured replay, a fuzz template with its payload already spliced — so
    # anything that could move the body's framing would make it unsafe there.
    it "is header-only: the body is byte-exact and Content-Length does not move" do
      wire = ("POST /x HTTP/1.1\r\nHost: h\r\nContent-Length: 11\r\n\r\n" + "a=1&b=\x80\xff").to_slice
      slot = Slot.new("admin", set_headers: [{"Cookie", "s=1"}], remove_headers: ["Authorization"])
      sent = Gori::SessionSlot.overlay_wire(wire, slot)
      text = String.new(sent)
      text.should contain("Content-Length: 11")
      text.should contain("Cookie: s=1")
      # The body octets, including the two that are not valid UTF-8, arrive unchanged.
      sent[sent.size - 10, 10].should eq(wire[wire.size - 10, 10])
    end

    it "returns the SAME slice for a passthrough slot (as-captured is the no-overlay baseline)" do
      wire = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      sent = Gori::SessionSlot.overlay_wire(wire, Slot.as_captured)
      sent.to_unsafe.should eq(wire.to_unsafe)
    end

    it "leaves the request line alone, so a scope gate reads the same target either way" do
      wire = "GET /admin?x=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      slot = Slot.new("admin", set_headers: [{"Cookie", "s=1"}])
      String.new(Gori::SessionSlot.overlay_wire(wire, slot))
        .lines.first.should eq("GET /admin?x=1 HTTP/1.1")
    end

    it "treats a buffer with no blank line as all head (a header-only request still overlays)" do
      wire = "GET / HTTP/1.1\r\nHost: h".to_slice
      slot = Slot.new("admin", set_headers: [{"X-Role", "admin"}])
      String.new(Gori::SessionSlot.overlay_wire(wire, slot)).should contain("X-Role: admin")
    end

    # A head whose lines do not share ONE terminator. A send seam hands `overlay_wire` bytes
    # the operator authored (MCP `send_request` with `verbatim: true`) or a captured/imported
    # flow replayed byte-exact, and either can carry a bare LF among CRLFs. That is a
    # first-class payload here (DESIGN.md P7), not something to repair — so picking one
    # terminator for the whole head is not allowed, and the overlay must still land on the
    # header block it names.
    it "strips a header from a head whose lines do not share one terminator" do
      wire = "GET /admin HTTP/1.1\r\nHost: t\nCookie: victim=1\r\n\r\n".to_slice
      slot = Slot.new("anon", remove_headers: ["Cookie"])
      String.new(Gori::SessionSlot.overlay_wire(wire, slot)).should_not contain("victim=1")
    end

    it "adds a header inside a mixed-EOL head, never past its terminator" do
      wire = ("POST /p HTTP/1.1\r\nHost: t\nContent-Length: 3\n\n" + "a=1").to_slice
      slot = Slot.new("admin", set_headers: [{"Cookie", "admin=1"}])
      sent = String.new(Gori::SessionSlot.overlay_wire(wire, slot))
      sent.index("Cookie: admin=1").not_nil!.should be < sent.index("\n\n").not_nil!
      sent.should end_with("a=1")
    end

    # A bare-LF last header followed by a CRLF blank line (`\n\r\n`): the send path splits
    # it there, and so must the overlay, or the header lands in a multipart body.
    it "finds a mixed \\n\\r\\n head terminator, so the header never enters the body" do
      body = "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nv\r\n--b--\r\n"
      wire = ("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: multipart/form-data; boundary=b\n\r\n" + body).to_slice
      slot = Slot.new("s", set_headers: [{"Authorization", "Bearer T"}])
      sent = String.new(Gori::SessionSlot.overlay_wire(wire, slot))
      sent.should end_with("\n\r\n" + body)
      sent.index("Authorization: Bearer T").not_nil!.should be < sent.index("--b").not_nil!
      # …and the head still ends the way the operator wrote it.
      sent.should contain("boundary=b\nAuthorization: Bearer T\n\r\n--b")
    end

    it "replaces the value of a bare-LF-terminated header instead of appending a duplicate" do
      wire = "GET /a HTTP/1.1\r\nHost: t\nCookie: victim=1\r\n\r\n".to_slice
      slot = Slot.new("admin", set_headers: [{"Cookie", "admin=1"}])
      sent = String.new(Gori::SessionSlot.overlay_wire(wire, slot))
      sent.should_not contain("victim=1")
      sent.scan(/Cookie:/).size.should eq(1)
    end

    # The OTHER line view (`Rules#fold_line?` writes the same rule down for the Rewriter, whose
    # header ops this one mirrors): an obs-fold continuation is part of the field ABOVE it, not
    # a header of its own. Reachable here for the same reason the mixed-EOL cases above are — a
    # send seam takes the operator's bytes verbatim, and malformed framing is the payload (P7).
    it "reads an obs-fold continuation as part of the field above it, in both header ops" do
      # remove: an "anonymous" slot that drops a folded Cookie used to leave ` b=2` behind as
      # the first header line — half the credential still on the wire, in a head gori itself
      # manufactured as malformed.
      wire = "GET /a HTTP/1.1\r\nCookie: a=1;\r\n b=2\r\nX-Keep: 1\r\n\r\n".to_slice
      String.new(Gori::SessionSlot.overlay_wire(wire, Slot.new("anon", remove_headers: ["Cookie"])))
        .should eq("GET /a HTTP/1.1\r\nX-Keep: 1\r\n\r\n")

      # set: the continuation answered the NAME test (`ln[0, ci].strip` erases the leading SP),
      # so the slot's header was never added and `X-Note`'s value silently took it instead.
      folded = "GET /a HTTP/1.1\r\nX-Note: hello\r\n X-Inner: folded\r\n\r\n".to_slice
      String.new(Gori::SessionSlot.overlay_wire(folded, Slot.new("admin", set_headers: [{"X-Inner", "pwn"}])))
        .should eq("GET /a HTTP/1.1\r\nX-Note: hello\r\n X-Inner: folded\r\nX-Inner: pwn\r\n\r\n")

      # set on a folded field: the continuation is part of the value being replaced, so it goes
      # with it — kept, a `Content-Length: 3` above a `\r\n 5` unfolds to `3 5` downstream.
      cl = "POST /p HTTP/1.1\r\nContent-Length: 12\r\n 5\r\nX-Keep: 1\r\n\r\n".to_slice
      String.new(Gori::SessionSlot.overlay_wire(cl, Slot.new("admin", set_headers: [{"Content-Length", "3"}])))
        .should eq("POST /p HTTP/1.1\r\nContent-Length: 3\r\nX-Keep: 1\r\n\r\n")

      # A HTAB-led continuation is the same continuation, and one directly under the START line
      # continues no field at all — neither may be read as a header name.
      tab = "GET /a HTTP/1.1\r\n\tX-Fold: orphan\r\nX-Fold: real\r\n\tmore\r\nX-Keep: 1\r\n\r\n".to_slice
      String.new(Gori::SessionSlot.overlay_wire(tab, Slot.new("anon", remove_headers: ["X-Fold"])))
        .should eq("GET /a HTTP/1.1\r\n\tX-Fold: orphan\r\nX-Keep: 1\r\n\r\n")
    end
  end

  describe "#resolve_values" do
    it "expands a reference in a header VALUE and never in a header NAME" do
      slot = Slot.new("admin", set_headers: [{"Authorization", "Bearer $SESSION"}, {"X-$A", "plain"}])
      resolved = slot.resolve_values(&.sub("$SESSION", "TOK"))
      resolved.set_headers.should eq([{"Authorization", "Bearer TOK"}, {"X-$A", "plain"}])
      # Everything else about the slot survives the rewrite.
      resolved.name.should eq("admin")
    end

    it "is the identity for a slot that sets no header" do
      slot = Slot.new("anon", remove_headers: ["Cookie"])
      slot.resolve_values { |_| "X" }.set_headers.should be_empty
    end

    it "keeps captured token-looking values literal while expanding manual values" do
      slot = Slot.new("captured",
        set_headers: [{"Authorization", "Bearer $BIND.TOKEN"}, {"X-Manual", "$BIND.TOKEN"}],
        literal_headers: ["authorization"])
      resolved = slot.resolve_values(&.gsub("$BIND.TOKEN", "EXPANDED"))
      resolved.set_headers.should eq([
        {"Authorization", "Bearer $BIND.TOKEN"},
        {"X-Manual", "EXPANDED"},
      ])
      resolved.literal_headers.should eq(["authorization"])
    end
  end

  describe "captured-value provenance persistence" do
    it "round-trips the literal marker and omits it for ordinary slots" do
      captured = Slot.new("captured", set_headers: [{"Cookie", "$GEN.UUID"}], literal_headers: ["COOKIE"])
      ordinary = Slot.new("ordinary", set_headers: [{"Cookie", "$GEN.UUID"}])
      json = Slot.serialize([captured, ordinary])
      json.should contain("literal")
      back = Slot.parse_json(json)
      back[0].literal_headers.should eq(["COOKIE"])
      back[1].literal_headers.should be_empty
      Slot.serialize([ordinary]).should_not contain("literal")
    end

    it "reads old blobs with an empty literal marker" do
      old = %([{"name":"admin","baseline":false,"set":[{"name":"Cookie","value":"$BIND.TOKEN"}],"remove":[]}])
      Slot.parse_json(old).first.literal_headers.should be_empty
    end

    it "preserves the marker through baseline and rule clones" do
      slot = Slot.new("captured", set_headers: [{"Cookie", "$BIND.TOKEN"}],
        literal_headers: ["cookie"])
      slot.with_baseline(true).literal_headers.should eq(["cookie"])
      slot.with_rules(["TOKEN"]).literal_headers.should eq(["cookie"])
    end
  end

  it "reports as-captured as passthrough and summarizes header NAMES only" do
    Slot.as_captured.passthrough?.should be_true
    Slot.as_captured.summary.should eq("as captured")
    slot = Slot.new("admin", set_headers: [{"Cookie", "session=SECRETVALUE"}], remove_headers: ["X-Debug"])
    slot.passthrough?.should be_false
    slot.summary.should eq("sets Cookie · drops X-Debug")
    slot.summary.should_not contain("SECRETVALUE")
  end
end

# The alias is the decision, so it is pinned rather than assumed: an Authorize identity and a
# session slot must stay ONE type, or "the admin session" gets to mean two things.
describe Gori::Authorize::Identity do
  it "is Gori::SessionSlot" do
    Gori::Authorize::Identity.should eq(Gori::SessionSlot)
    Gori::Authorize::Identity.new("admin").should be_a(Gori::SessionSlot)
  end
end

describe "Gori::SessionSlot.drop_name_error" do
  it "refuses a name written with its value, without repeating the value" do
    Slot.drop_name_error(["Authorization", "X Odd"]).should be_nil
    why = Slot.drop_name_error(["Authorization", "Cookie: sid=SECRET"]).not_nil!
    why.should contain(%("Cookie"))
    why.should_not contain("SECRET")
  end
end
