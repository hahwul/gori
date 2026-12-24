require "./workbench_controller"
require "../subtab_clone"
require "../jwt_view"
require "../../jwt"
require "../../secret_crack"
require "../../decoder/codecs"

module Gori::Tui
  # One JWT workbench session (a sub-tab). On top of the shared DECODE side and ENCODE
  # PAYLOAD + SECRET (`WorkbenchSession`), the ENCODE lens adds a HEADER editor and the alg,
  # and the decode caches the generated ATTACKS. Mutable class.
  class JwtSession < WorkbenchSession(JwtView)
    property header : TextArea = TextArea.new("")
    # Cached beside `attacks` (which is empty for a JWE) so the ATTACKS empty-state can say
    # WHY without the view parsing the token on every frame — the pane is empty for the whole
    # time an operator is typing one in, which is exactly when a per-frame parse costs most.
    property? input_jwe : Bool = false
    property alg : String = "HS256"
    # The HEADER's own top-level `alg` as of the last re-encode that could READ it (raw JSON, nil
    # when a valid HEADER has none), so an edit that CHANGES it can move the badge while ^A,
    # which leaves the header alone, does not get undone by the next keystroke. A HEADER that
    # does not parse leaves it untouched. See `sync_alg_from_header`.
    property header_alg_seen : String? = nil
    # OUTPUT's line saying the signed header's alg is not the one HEADER shows, or nil.
    property alg_note : String? = nil
    # OUTPUT's line saying the token was signed with an empty HMAC key, or nil.
    property key_warning : String? = nil
    # The generated payloads, and what they were generated from: a key typed into KEY changes
    # neither for an HMAC token, and only the one that completes a PEM for the others.
    property attacks : Array(Jwt::Attack) = [] of Jwt::Attack
    property attacks_from : {String, String?}? = nil
    # The KEY card: what INPUT is checked against. Not `secret`, which ENCODE signs under and
    # `set_alg` clears.
    property key_text : String = ""
    property key_cx : Int32 = 0
    property key_pre : String = ""
    getter key_undo : LineUndo = LineUndo.new
    # A wordlist found the EMPTY secret, which the field cannot tell from no key typed.
    property? key_empty_secret : Bool = false
    # The KEY that `carry_key` last put into SECRET, so a SECRET the operator then emptied (to
    # sign with an empty key) stays empty.
    property carried_key : String? = nil
    property key_state : KeyState = KeyState::None
    property key_note : String? = nil
    property key_hint : String = ""
    property? key_hmac : Bool = false # INPUT is an HMAC token, so a wordlist can find its key
    # The public key KEY names, read once per edit of KEY and not per keystroke in INPUT:
    # the text it was read for, and the PEM and its description, or why there is none.
    property key_read_for : String? = nil
    property key_pem : String? = nil
    property key_about : String? = nil

    @token : String = ""
    @token_alg : String? = nil
    @token_edits : Int32? = nil

    # INPUT's token (`Jwt.locate`, as `gori run jwt` and the MCP tools read theirs: a pasted
    # `Authorization: Bearer …` or cookie value gives up its token) and its alg. Read once per
    # edit of INPUT: the strip asks for every chip's alg on every frame.
    def token : String
      read_token
      @token
    end

    def token_alg : String?
      read_token
      @token_alg
    end

    private def read_token : Nil
      return if @token_edits == @input.edits
      @token_edits = @input.edits
      @token = Jwt.locate(@input.text)
      @token_alg = Jwt.token_alg(@token)
    end

    def set_key(text : String, cx : Int32 = text.size) : Nil
      @key_text = text
      @key_cx = cx
      @key_pre = ""
      @key_empty_secret = false
    end
  end

  # The JWT tab: a hidden workbench for decoding, editing/re-signing, and generating
  # testing payloads (alg:none, weak-secret re-sign, header injection) from a token. The
  # shell is `WorkbenchController`'s, shared with the Cookie tab (^N new · ^W close · ^T
  # lens); `^A` cycles the alg.
  class JwtController < WorkbenchController(JwtSession)
    DECODE_PANES = [:input, :decoded, :key, :attacks]
    ENCODE_PANES = [:header, :payload, :secret, :output]

    # Whether the last `set_alg` dropped the key field, so the status line can say so — a
    # silent clear would be its own surprise.
    @alg_cleared_key = false

    # A wordlist search for INPUT's HMAC secret, on a fiber of its own. The answer lands on
    # `drain_events`, against the session that asked.
    private class Search
      getter session : JwtSession
      getter answer = Channel(SecretCrack::Result | String).new(1)
      property tried : Int64 = 0_i64
      property? stopped : Bool = false
      property drawn_at : Time::Instant = Time.instant

      def initialize(@session : JwtSession)
      end
    end

    @search : Search? = nil

    def tab : Symbol
      :jwt
    end

    def command_scope : Verb::Scope
      Verb::Scope::Jwt
    end

    private def make_session(input_text : String, name : String?) : JwtSession
      s = JwtSession.new(input_text, name)
      s.view.set_registry(@host.session.registry)
      recompute_decode(s)
      recompute_output(s)
      s
    end

    private def tool_label : String
      "JWT"
    end

    private def item_noun : String
      "token"
    end

    private def lens_verb : String
      "jwt.toggle-mode"
    end

    # The ⌕ picker searches the DECODED claims, not the opaque token the summary carries:
    # an operator remembers a token by something inside it (`admin`, an `iss`, a `kid`),
    # never by its base64. `decoded` holds that text in decode mode; header/payload hold it
    # in encode mode (the operator is drafting the claims) — both, so either direction is
    # findable by what it says.
    def subtab_search_extras : Array(String)
      @sessions.map { |s| search_extra("#{s.decoded} #{s.header.text} #{s.payload.text}") }
    end

    private def session_editors(s : JwtSession) : Array(TextArea)
      [s.input, s.payload, s.header]
    end

    # The chip label's fallback: the token's alg (or "empty").
    private def session_summary(s : JwtSession) : String
      return "empty" if s.token.empty?
      (a = s.token_alg) ? "jwt #{a}" : "jwt"
    end

    private def duplicate_at(idx : Int32) : Nil
      return unless src = @sessions[idx]?
      dup = make_session(src.input.text, SubtabClone.copy_name(src.view.name))
      dup.header.set_text(src.header.text)
      dup.payload.set_text(src.payload.text)
      dup.secret = src.secret
      dup.carried_key = src.carried_key
      dup.alg = src.alg
      dup.header_alg_seen = src.header_alg_seen # a ^A'd badge stays ^A'd in the copy
      dup.set_key(src.key_text)
      dup.key_empty_secret = src.key_empty_secret?
      recompute_key(dup)
      recompute_output(dup)
      @sessions << dup
      @idx = @sessions.size - 1
    end

    # --- render ---
    # The shared shell (see `WorkbenchController#render_shell` for why it is not inherited).
    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      render_shell(screen, rect, focus)
    end

    private def render_lens(screen : Screen, body : Rect, s : JwtSession, focused : Bool) : Nil
      if s.mode == :decode
        s.view.render_decode(screen, body,
          input: s.input, input_mode: s.input_mode, input_read: s.input_read,
          decoded: shown_decoded(s), attacks: s.attacks, input_jwe: s.input_jwe?,
          key: key_card(s, focused && s.pane == :key), pane: s.pane, focused: focused)
        # The window shrank under a focused KEY: no typing into a card that is not there.
        enter_pane(s, :attacks) if s.pane == :key && !s.view.key_shown?
      else
        s.view.render_encode(screen, body,
          header: s.header, payload: s.payload, secret: s.secret, secret_cx: s.secret_cx,
          secret_pre: s.secret_pre, alg: s.alg, output: s.output, output_ok: s.output_ok?,
          alg_note: s.alg_note, key_warning: s.key_warning, pane: s.pane, focused: focused)
      end
    end

    private def key_card(s : JwtSession, active : Bool) : KeyCard
      search = searching(s)
      KeyCard.new(s.key_text, s.key_cx, s.key_pre, search ? KeyState::Searching : s.key_state,
        s.key_note, s.key_hint, search.try(&.tried) || 0_i64, stop: active ? "Esc stops" : nil)
    end

    # --- key handling ---
    # DECODED / OUTPUT and the ATTACKS list are read-only — a digit is navigation there; INPUT
    # is INS/READ; KEY, HEADER, PAYLOAD and SECRET type.
    private def readonly_pane?(pane : Symbol) : Bool
      {:decoded, :attacks, :output}.includes?(pane)
    end

    private def lens_editor(s : JwtSession, pane : Symbol) : TextArea?
      case pane
      when :header  then s.header
      when :payload then s.payload
      end
    end

    private def route_pane(ev : Termisu::Event::Key, c : Char?) : Bool
      case cur.pane
      when :input   then edit_input(ev, c)
      when :header  then edit_lens_editor(ev, c, cur.header); true
      when :payload then edit_lens_editor(ev, c, cur.payload); true
      when :secret  then edit_secret(ev, c); true
      when :key     then edit_key(ev, c); true
      when :decoded then skip_key?(ev) || handle_readonly(ev, :decoded)
      when :output  then handle_readonly(ev, :output)
      when :attacks then skip_key?(ev) || handle_attacks(ev)
      else               true
      end
    end

    # SECRET is the HMAC key or the PEM path the ENCODE lens signs under: re-sign on every edit.
    private def on_secret_edit(s : JwtSession) : Nil
      recompute_output(s)
    end

    # A held `j` at the foot of DECODED skips KEY, and so does `k` at the top of ATTACKS: KEY
    # types, so the next repeat would land in it as text. ↓/↑ and ↹ do stop there.
    private def skip_key?(ev : Termisu::Event::Key) : Bool
      s = cur
      if s.pane == :decoded
        return false unless ev.key.lower_j? && s.view.decoded_at_bottom?
        enter_pane(s, :attacks)
      else
        return false unless ev.key.lower_k? && s.view.attacks_at_top?
        enter_pane(s, :decoded)
      end
      true
    end

    # ---- KEY single-line field ----
    private def edit_key(ev : Termisu::Event::Key, c : Char?) : Nil
      s = cur
      case ev.key
      when .up?    then cross_pane(s, -1)
      when .down?  then cross_pane(s, 1)
      when .enter? then ask_wordlist(s)
      else
        text, cx, changed = line_field_key(ev, c, s.key_text, s.key_cx, s.key_undo)
        return s.key_cx = cx unless changed
        s.set_key(text, cx)
        recompute_key(s)
      end
    end

    # KEY takes a paste whole: a public key is a PEM block of many lines, and key by key its
    # first line break would be ↵. A copied secret's trailing line break is not part of it.
    def accepts_bulk_paste? : Bool
      key_focused? || super
    end

    def paste_text(text : String) : Bool
      return super unless key_focused?
      s = cur
      text = text.rstrip("\r\n") unless text.includes?("-----BEGIN")
      was, cx = s.key_text, s.key_cx
      s.set_key(was[0, cx] + text + was[cx..], cx + text.size)
      s.key_undo.note(was, cx, s.key_text, s.key_cx)
      recompute_key(s)
      true
    end

    private def key_focused? : Bool
      cur.mode == :decode && cur.pane == :key
    end

    private def line_field?(s : JwtSession) : Bool
      super || s.pane == :key
    end

    # Esc stops a running search before it leaves the card.
    private def handle_escape : Nil
      return super unless key_focused? && searching(cur)
      stop_search
      @host.status("search stopped")
    end

    # ---- the wordlist search ----
    private def searching(s : JwtSession) : Search?
      @search.try { |search| search if search.session.same?(s) }
    end

    private def ask_wordlist(s : JwtSession) : Nil
      token = s.token
      return @host.status("INPUT is empty: paste a token first") if token.empty?
      unless s.key_hmac?
        return @host.status("a wordlist finds an HMAC secret, and this token is not HS256, HS384 or HS512")
      end
      @host.open_wordlist("FIND THE SECRET", "Try every line as the HMAC secret. Nothing is sent.") do |list|
        search(s, token, list)
      end
    end

    private def search(s : JwtSession, token : String, list : String) : Nil
      stop_search
      recompute_key(s) # an earlier list's miss says nothing about this one
      run = Search.new(s)
      candidates = SecretCrack::Candidates.new([] of String, list)
      spawn(name: "gori-jwt-secret") do
        run.answer.send(Jwt.crack(token, candidates, stop: -> { run.tried += 1; run.stopped? }))
      rescue ex
        run.answer.send(ex.message || ex.class.name)
      end
      @search = run
      Settings.record_recent_wordlist(list)
    end

    private def stop_search : Nil
      @search.try(&.stopped = true)
      @search = nil
    end

    # Each tick: land a finished search, or count a running one up on screen.
    def drain_events : Bool
      return false unless run = @search
      s = run.session
      unless @sessions.any?(&.same?(s)) # closed under the search
        stop_search
        return false
      end
      select
      when answer = run.answer.receive
        @search = nil
        land_search(s, answer)
        true
      else
        return false unless @host.active_tab == :jwt && Time.instant - run.drawn_at >= 200.milliseconds
        run.drawn_at = Time.instant
        true
      end
    end

    # The secret goes into KEY and is then checked like a typed one. It is never put in a toast,
    # which Activity would keep.
    private def land_search(s : JwtSession, answer : SecretCrack::Result | String) : Nil
      if secret = answer.as?(SecretCrack::Result).try(&.secret)
        s.set_key(secret)
        s.key_empty_secret = secret.empty?
        recompute_key(s)
        return @host.status("secret found: it is in KEY")
      end
      state, note = answer.is_a?(String) ? {KeyState::Unusable, answer} : {KeyState::NoMatch, "none of #{Gori.plural(answer.tried, "candidate")} signed it"}
      # A list that lacks the key says nothing against the right one already in KEY.
      s.key_state, s.key_note = state, note unless s.key_state.verified?
      @host.status(answer.is_a?(String) ? answer : "secret not found")
    end

    # Project exit: a search has nothing to save, it just must not keep running.
    def stop_all : Nil
      stop_search
    end

    # ---- ATTACKS list ----
    private def handle_attacks(ev : Termisu::Event::Key) : Bool
      return true if space_menu?(ev)
      s = cur
      key = ev.key
      case
      when key.up?, key.lower_k?
        s.view.attacks_at_top? ? cross_pane(s, -1) : s.view.attacks_move(-1)
      when key.down?, key.lower_j? then s.view.attacks_move(1, s.attacks.size)
      when key.page_up?            then s.view.attacks_move(-10, s.attacks.size)
      when key.page_down?          then s.view.attacks_move(10, s.attacks.size)
      when key.home?               then s.view.attacks_move(-1_000_000, s.attacks.size)
      when key.end?                then s.view.attacks_move(1_000_000, s.attacks.size)
      when key.enter?              then jwt_copy_attack
      when plain_char?(ev, ev.char || key.to_char)
        return false # y + Global breath → keymap
      end
      true
    end

    # --- focus ring ---
    private def panes(s : JwtSession) : Array(Symbol)
      return ENCODE_PANES unless s.mode == :decode
      s.view.key_shown? ? DECODE_PANES : DECODE_PANES - [:key]
    end

    # --- mouse ---
    # The editor under (mx, my), its content rect, and the `TextReadState` that owns the
    # SELECTION there — nil for a plain always-editing pane (HEADER / PAYLOAD, and INPUT while
    # in INS, where the TextArea carries its own anchor). One derivation for both gestures,
    # matching `handle_click`'s layout call.
    #
    # The INPUT arm used to bail unless the pane was in INS, which left READ mode — the mode
    # whose whole purpose is select-and-copy, and which advertises "⇧arrows select · y copy" —
    # with no drag and no double-click at all, while the identical Decoder pane has both. The
    # press placed a caret there the whole time; only the two gestures that continue it were
    # missing.
    #
    # `my > card.y` on the top card of each lens: that border row is BUTTONS (the lens chip,
    # and INPUT's READ/INS chip), and both gestures here CONTINUE a press that
    # `handle_click` already answered as a button. Without it, pressing the lens chip and
    # twitching the mouse flipped the lens and then dragged a selection open in the pane the
    # flip had just revealed, and an impatient double-tap on the chip took a word out of a
    # pane nobody had clicked — `click_to_cursor` pins a row above the body to row 0 rather
    # than refusing it. The Repeater refuses a double-click on its own border badges for the
    # same reason (`chrome_hit` in `RepeaterController#handle_double_click`).
    private def editor_at(rect : Rect, mx : Int32, my : Int32) : {TextArea, Rect, TextReadState?}?
      body = body_rect_below_filter(rect)
      s = cur
      if s.mode == :decode
        input_c, _, _, _ = s.view.decode_layout(body)
        return nil unless input_c.contains?(mx, my) && my > input_c.y
        {s.input, input_c.inset(1, 1), s.input_mode == InputMode::Insert ? nil : s.input_read}
      else
        hdr_c, pay_c, _, _ = s.view.encode_layout(body)
        return {s.header, hdr_c.inset(1, 1), nil} if hdr_c.contains?(mx, my) && my > hdr_c.y
        return {s.payload, pay_c.inset(1, 1), nil} if pay_c.contains?(mx, my)
        nil
      end
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      body = body_rect_below_filter(rect)
      s = cur
      if s.mode == :decode
        input_c, dec_c, key_c, atk_c = s.view.decode_layout(body)
        if input_c.contains?(mx, my)
          click_input_card(s, input_c, mx, my)
        elsif dec_c.contains?(mx, my)
          enter_pane(s, :decoded)
        elsif key_c.contains?(mx, my)
          enter_pane(s, :key)
        elsif atk_c.contains?(mx, my)
          # Select-only, not select-then-open: ↵ on this list COPIES the payload to the
          # clipboard, and a second click quietly filling the clipboard is not what a click
          # means anywhere else here.
          enter_pane(s, :attacks)
          if row = s.view.attacks_gauge_row(atk_c, mx, my, s.attacks.size)
            s.view.select_attack_row(row, s.attacks.size)
          elsif row = s.view.attacks_row_at(atk_c, my, s.attacks.size)
            s.view.select_attack_row(row, s.attacks.size)
          end
        end
      else
        hdr_c, pay_c, sec_c, out_c = s.view.encode_layout(body)
        if hdr_c.contains?(mx, my)
          enter_pane(s, :header)
          # ` ^T:→DECODE ` on this card's border — the way back, and the same act as the chord.
          if s.view.lens_chip_hit(hdr_c, mx, my, :encode)
            toggle_mode
          else
            s.header.click_to_cursor(hdr_c.inset(1, 1), mx, my)
          end
        elsif pay_c.contains?(mx, my)
          enter_pane(s, :payload)
          s.payload.click_to_cursor(pay_c.inset(1, 1), mx, my)
        elsif sec_c.contains?(mx, my)
          enter_pane(s, :secret)
          # The ` ^A:<alg> ` badge on the card's own border — the Decoder's identical
          # ` ^X:<mode> ` chip has always been clickable, and this one was drawn and inert.
          cycle_alg if s.view.secret_alg_hit(sec_c, mx, my, s.alg)
        elsif out_c.contains?(mx, my)
          enter_pane(s, :output)
        end
      end
      true
    end

    # Pointer-aware: the card under the cursor scrolls, keyboard focus stays put. The same
    # lens layouts `handle_click` hit-tests with.
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      s = cur
      body = body_rect_below_filter(rect)
      pane =
        if s.mode == :decode
          input_c, dec_c, _, atk_c = s.view.decode_layout(body)
          case
          when input_c.contains?(mx, my) then :input
          when dec_c.contains?(mx, my)   then :decoded
          when atk_c.contains?(mx, my)   then :attacks
          else                                s.pane
          end
        else
          hdr_c, pay_c, _, out_c = s.view.encode_layout(body)
          case
          when hdr_c.contains?(mx, my) then :header
          when pay_c.contains?(mx, my) then :payload
          when out_c.contains?(mx, my) then :output
          else                              s.pane
          end
        end
      wheel_pane(s, pane, step)
      true
    end

    private def wheel_pane(s : JwtSession, pane : Symbol, step : Int32) : Nil
      case pane
      when :decoded then s.view.scroll_decoded(step)
      when :output  then s.view.scroll_output(step)
      when :attacks then s.view.attacks_move(step)
      when :input   then s.input.scroll_view(step)
      when :header  then s.header.scroll_view(step)
      when :payload then s.payload.scroll_view(step)
      end
    end

    def set_preedit(text : String) : Bool
      s = cur
      case s.pane
      when :input   then s.input.set_preedit(text) if s.input_mode == InputMode::Insert
      when :header  then s.header.set_preedit(text)
      when :payload then s.payload.set_preedit(text)
      when :secret  then s.secret_pre = text
      when :key     then s.key_pre = text
      end
      true
    end

    # --- verbs / actions ---
    def toggle_mode : Nil
      s = cur
      if s.mode == :decode
        s.mode = :encode
        s.pane = :header
        note = carry_key(s)
        recompute_output(s) if note
      else
        s.mode = :decode
        s.pane = :input
      end
      @host.status(s.mode == :encode ? "ENCODE lens#{note}" : "DECODE lens")
    end

    CARRIED = " · SECRET filled from KEY"
    DROPPED = " · old SECRET cleared"

    # The HMAC secret that VERIFIED the INPUT token is the one a forged copy has to be signed
    # with, and it stopped at the KEY card: OUTPUT was signed with whatever SECRET held, which is
    # an empty key after a wordlist hit. Only once per key, and never over a SECRET the operator
    # typed. A key carried from an earlier token goes when INPUT's was signed with another one,
    # found yet or not. The note for the status line, or nil when SECRET is as it was.
    private def carry_key(s : JwtSession) : String?
      return if Jwt::Asym.alg?(s.alg) || s.alg == "none" || !s.key_hmac?
      return unless s.secret.empty? || s.secret == s.carried_key
      if s.key_state.verified?
        return if s.carried_key == s.key_text
        key = s.carried_key = s.key_text
      elsif s.secret.empty? || !Jwt.verify(s.token, s.secret).code.try(&.signature_mismatch?)
        return
      else
        key = ""
        s.carried_key = nil
      end
      return if key == s.secret
      set_secret(s, key)
      key.empty? ? DROPPED : CARRIED
    end

    private def set_secret(s : JwtSession, text : String) : Nil
      s.secret = text
      s.secret_cx = text.size
      s.secret_pre = ""
    end

    def cycle_alg : Nil
      s = cur
      i = Jwt::ALGS.index(s.alg) || 0
      set_alg(s, Jwt::ALGS[(i + 1) % Jwt::ALGS.size])
      recompute_output(s)
      @host.status("alg = #{s.alg}#{@alg_cleared_key ? " · key cleared" : ""}")
    end

    # Set the algorithm, and DROP the key field when the change crosses the HMAC/asymmetric
    # boundary. That one field holds two different things — a literal HMAC secret, or a PEM
    # key gori resolves — and which one it is comes from the alg alone. Carried across the
    # boundary in silence, a typed `./private.pem` became the fourteen-byte HMAC secret
    # `./private.pem` and OUTPUT showed a token signed with a filename, with no error: the
    # same class the CLI avoids by having `--secret` and `--key` be separate flags. There is
    # only one field here, so the boundary is where its content stops being meaningful.
    private def set_alg(s : JwtSession, alg : String) : Nil
      @alg_cleared_key = Jwt::Asym.alg?(s.alg) != Jwt::Asym.alg?(alg) && !s.secret.empty?
      s.alg = alg
      return unless @alg_cleared_key
      set_secret(s, "")
      s.carried_key = nil # gori emptied it, not the operator, so KEY may fill it again
    end

    # Seed the ENCODE editors from the INPUT token's decoded claims + switch to ENCODE.
    def load_decoded : Nil
      s = cur
      token = s.token
      if token.empty?
        @host.status("INPUT is empty — nothing to load")
        return
      end
      h = Jwt.header_json(token)
      p = Jwt.payload_json(token)
      if h.empty? && p.empty?
        @host.status("INPUT is not a decodable JWT")
        return
      end
      s.header.set_text(h)
      s.payload.set_text(p)
      # Adopting the token's alg can cross the same boundary `cycle_alg` guards — and here the
      # operator did not even press a key for it, so a carried-over key would be reinterpreted
      # by a token they merely loaded.
      @alg_cleared_key = false
      if (a = s.token_alg) && Jwt::ALGS.includes?(a)
        set_alg(s, a)
      end
      s.mode = :encode
      s.pane = :header
      note = carry_key(s) || (" · key cleared" if @alg_cleared_key)
      recompute_output(s)
      @host.status("claims loaded#{note}") # short: beside the hints, 80 columns leave it about 40
    end

    # Clearing drops the token, both ENCODE editors and the SECRET, and `TextArea#set_text`
    # empties each editor's undo stack with them — so it asks first, the way `notes_clear`
    # does. A session with nothing in it has nothing to lose and clears without the prompt.
    def clear_all : Nil
      s = cur
      return clear_session(s) if session_blank?(s)
      @host.confirm("CLEAR SESSION", "Clear this session's token, key, editors and secret?\nThis can't be undone.",
        confirm_label: "clear", danger: true) { clear_session(s) }
    end

    private def session_blank?(s : JwtSession) : Bool
      s.input.text.empty? && s.header.text.empty? && s.payload.text.empty? && s.secret.empty? && s.key_text.empty?
    end

    private def blank?(s : JwtSession) : Bool
      super && s.key_text.empty?
    end

    private def clear_session(s : JwtSession) : Nil
      s.input.set_text("")
      s.header.set_text("")
      s.payload.set_text("")
      s.secret = ""
      s.secret_cx = 0
      s.secret_undo.clear
      s.carried_key = nil
      s.set_key("")
      s.key_undo.clear
      recompute_decode(s)
      recompute_output(s)
      @host.status("cleared")
    end

    # Copy the selected ATTACK's token.
    def jwt_copy_attack : Nil
      s = cur
      if a = s.attacks[s.view.attacks_selected]?
        do_copy(a.token, a.name)
      else
        @host.status("no attack selected")
      end
    end

    # The unified Copy verb's text (see `WorkbenchController#copy_pane`). EVERY editable pane
    # consults its band: in INS on INPUT it used to copy `s.input.text`, the WHOLE token, while
    # `selection_active?` was reporting the ⇧arrow band as live — the same "claims a selection,
    # copies something else" split `RepeaterView#pane_selection?` documents — and HEADER and
    # PAYLOAD were never asked at all.
    #
    # NOT the same as `selection_text`, which is the "Send selection to" payload and
    # deliberately answers "" on the ENCODE panes — that flow lives in the space menu, which
    # cannot be opened from a pane where space types a space.
    def pane_copy_text : String
      s = cur
      case s.pane
      when :input   then input_copy_text(s)
      when :header  then band_or_all(s.header)
      when :payload then band_or_all(s.payload)
      when :secret  then s.secret
      when :key     then s.key_text
      when :decoded then shown_decoded(s)
      when :output  then s.output_ok? ? s.output : ""
      when :attacks then (a = s.attacks[s.view.attacks_selected]?) ? a.token : ""
      else               ""
      end
    end

    def selection_text : String
      s = cur
      case s.pane
      when :input   then input_selection_text(s)
      when :decoded then shown_decoded(s)
      when :output  then s.output_ok? ? s.output : ""
      when :attacks then (a = s.attacks[s.view.attacks_selected]?) ? a.token : ""
      else               ""
      end
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      s = cur
      row = HintRow.new(@host.session.registry, menu: menu)
      case s.pane
      when :input
        input_hints(row)
      when :decoded, :output, :attacks
        row.arrows(s.pane == :attacks ? "Pick" : "Scroll", :primary)
        row.enter("Copy") if s.pane == :attacks
        row.verb("jwt.copy", "Copy")
        row.direction("down", s.view.key_shown? ? "Key" : "Attacks", :secondary) if s.pane == :decoded
      when :key
        key_hints(row, s)
      else
        row.note(s.pane == :secret ? (Jwt::Asym.alg?(s.alg) ? "PEM key path" : "Type secret") : "Type JSON")
        row.command("y", "Copy")
        row.arrows("Move")
      end
      row.binding("jwt.cycle-alg", "Algorithm", :secondary) unless s.mode == :decode
      workbench_exit(row, s.mode == :decode ? "Encode" : "Decode")
    end

    private def input_hints(row : HintRow) : Nil
      if body_takes_text?
        row.note("Type a JWT")
        row.command("y", "Copy")
        row.binding("jwt.clear", "Clear", :secondary)
      else
        row.edit
        row.verb("jwt.copy", "Copy")
      end
      row.add("Shift+Arrows", "Select", :extra, compact: "⇧←→")
      row.direction("down", "Decoded", :secondary)
      row.binding("jwt.new", "New", :extra)
    end

    private def key_hints(row : HintRow, s : JwtSession) : Nil
      row.note("Type key")
      row.enter("Wordlist") if s.key_hmac? && !searching(s)
      row.direction("down", "Attacks", :secondary)
    end

    private def escape_target : String
      return "Stop" if key_focused? && searching(cur)
      super
    end

    # --- recompute ---
    private def recompute_decode(s : JwtSession) : Nil
      s.decoded = decode_text(s.token)
      s.input_jwe = Jwt::Jwe.jwe?(s.token)
      recompute_key(s)
      s.view.reset_decoded_scroll
    end

    # KEY's verdict on INPUT, and the ATTACKS its public key unlocks. Any edit of either ends a
    # running search: its answer would be about the token or the key that was there before.
    private def recompute_key(s : JwtSession) : Nil
      stop_search if searching(s)
      token = s.token
      alg = s.token_alg || ""
      asym = Jwt::Asym.alg?(alg)
      read_public_key(s) if asym
      s.key_hmac = Jwt::HMAC_DIGEST.has_key?(alg)
      s.key_hint = key_hint(token, s.key_hmac?, asym)
      s.key_state, s.key_note = judge_key(s, token, asym)
      recompute_attacks(s, token, asym ? s.key_pem : nil)
    end

    private def recompute_attacks(s : JwtSession, token : String, pem : String?) : Nil
      return if s.attacks_from == {token, pem}
      s.attacks_from = {token, pem}
      confusion, others = Jwt.attacks(token, pem).partition { |a| a.category == "alg-confusion" }
      # The rows the key unlocked lead, and the selection starts on them.
      s.view.select_attack_row(0, 1) if confusion.empty? != s.attacks.none? { |a| a.category == "alg-confusion" }
      s.attacks = confusion + others
    end

    # The decode text says "(not verified)": decoding takes no key. Beside a VERIFIED badge it
    # would contradict KEY.
    private def shown_decoded(s : JwtSession) : String
      return s.decoded unless s.key_state.verified?
      s.verified_decoded("(not verified)", "(verified with the key below)")
    end

    private def read_public_key(s : JwtSession) : Nil
      return if s.key_read_for == s.key_text
      s.key_read_for = s.key_text
      s.key_pem = s.key_about = nil
      return if s.key_text.blank?
      spec = s.key_text.starts_with?('~') ? Path[s.key_text].expand(home: true).to_s : s.key_text
      pem = Jwt::Asym.pem_for(spec)
      s.key_about = Jwt::Asym.describe(pem)
      s.key_pem = pem
    rescue ex : Jwt::ForgeError
      s.key_about = ex.message
    end

    private def judge_key(s : JwtSession, token : String, asym : Bool) : {KeyState, String?}
      return {KeyState::None, nil} if token.empty? || (s.key_text.empty? && !s.key_empty_secret?)
      key = asym ? s.key_pem : s.key_text
      return {KeyState::Unusable, s.key_about} unless key
      v = Jwt.verify(token, key)
      if v.verified
        {KeyState::Verified, v.reason || (asym ? s.key_about : (key.empty? ? "the secret is empty" : nil))}
      elsif v.code.try(&.signature_mismatch?)
        {KeyState::NoMatch, "a different key signed it, or the token was altered"}
      else
        {KeyState::Unusable, v.reason}
      end
    end

    private def key_hint(token : String, hmac : Bool, asym : Bool) : String
      return "a secret or public key to check the token with" if token.empty?
      return "path to the public key (PEM), or paste the PEM" if asym
      return "type the HMAC secret, or Enter to try a wordlist" if hmac
      Jwt.verify(token, "").reason || ""
    end

    private def decode_text(token : String) : String
      return "" if token.empty?
      Decoder::Codecs.jwt_decode(token.to_slice)
    rescue ex
      "// #{ex.message}"
    end

    private def recompute_output(s : JwtSession) : Nil
      sync_alg_from_header(s)
      s.alg_note = s.key_warning = nil
      if s.header.text.strip.empty? && s.payload.text.strip.empty?
        s.output = ""
        s.output_ok = true
      else
        begin
          s.output = Jwt.encode(s.header.text, s.payload.text, s.alg, s.secret)
          s.output_ok = true
          s.alg_note = alg_note(s)
          s.key_warning = "// WARNING: SECRET is empty, signed with an empty key" if s.secret.empty? && s.alg.starts_with?("HS")
        rescue ex : Jwt::ForgeError
          s.output = ex.message || "invalid input"
          s.output_ok = false
        end
      end
      s.view.reset_output_scroll
    end

    # `Jwt.encode` FORCES the badge alg into the header (forge.cr: "so the wire header always
    # matches the signature"), which is the engine's contract on every surface. The CLI and MCP
    # name that alg as an argument; here it is a badge two cards away from the HEADER the
    # operator is typing in, so `"alg": "none"` typed into HEADER went out as an HS256 token and
    # nothing on screen said so. So the TUI keeps the two together instead of changing the
    # engine: an edit that changes HEADER's alg to one gori signs moves the badge to it (with
    # `set_alg`'s key boundary), and anything else it cannot carry is SAID on OUTPUT
    # (`alg_note`), never replaced in silence. HEADER is the operator's text and is never
    # rewritten: ^A changes the badge only, and OUTPUT then says the two differ.
    #
    # Two things a HEADER edit never does. It never reads a HEADER that does not parse as a
    # change: nearly every typed edit passes through invalid JSON, and treating the return to
    # valid as "the alg changed" snapped a ^A'd badge back. And it never clears SECRET: an alg
    # across the HMAC/asymmetric boundary leaves the badge and the key alone and is left to the
    # OUTPUT warning; only ^A (or loading a token) may make that crossing.
    private def sync_alg_from_header(s : JwtSession) : Nil
      parsed, written = header_alg(s.header.text)
      return unless parsed                   # mid-edit: nothing was read, so nothing changed
      return if written == s.header_alg_seen # HEADER's alg did not change: keep the badge (^A)
      s.header_alg_seen = written
      return unless (a = written.try { |w| alg_string(w) }) && Jwt::ALGS.includes?(a) && a != s.alg
      return if Jwt::Asym.alg?(a) != Jwt::Asym.alg?(s.alg) # the key would change meaning
      set_alg(s, a)
      @host.status("alg = #{a} (from HEADER)")
    end

    # `{parsed, raw}`: whether HEADER reads as a JSON object (an empty one counts, as cleared),
    # and the raw JSON of its last top-level `alg` member (the one `JSON.parse` would read), nil
    # when it has none.
    private def header_alg(text : String) : {Bool, String?}
      return {true, nil} if text.strip.empty?
      members = RawJson.members(text) || return {false, nil}
      {true, members.reverse_each.find { |(k, _)| k == "alg" }.try(&.[1])}
    rescue JSON::ParseException
      {false, nil}
    end

    private def header_alg_raw(text : String) : String?
      header_alg(text)[1]
    end

    private def alg_string(raw : String) : String?
      JSON.parse(raw).as_s?
    rescue JSON::ParseException
      nil
    end

    # The line OUTPUT carries when the token it shows does not have HEADER's alg: an alg gori
    # cannot sign (`nOnE`, `HS999`, a non-string), a missing one, or a badge ^A moved off it.
    private def alg_note(s : JwtSession) : String?
      written = header_alg_raw(s.header.text)
      return nil if written && alg_string(written) == s.alg
      shown = written ? "alg #{written}" : "no alg"
      "// WARNING: HEADER has #{shown}, signed as #{s.alg}"
    end
  end
end
