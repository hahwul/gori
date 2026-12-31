require "./mascot"
require "./wrap"
require "./notifications"
require "./frame"
require "./geometry"
require "./screen"
require "./theme"

module Gori::Tui
  # Miss Ring — the mascot in the bottom-right of the tab body. Owns WHEN she moves and
  # what she says; Mascot owns how she looks.
  #
  # IDLE-ZERO-CPU. The run loop only repaints when something reports `dirty`, so an
  # always-animating widget would defeat the design it lives in. Three layers keep that
  # honest:
  #
  #   1. She can be switched OFF, and then #tick returns false on its first line, exactly
  #      like a disabled ResourceMeter. She SHIPS ON now (Settings::DEFAULT_COMPANION), so
  #      this is no longer the default install's path and 2 and 3 are what carry it —
  #      but it is still the whole answer for anyone who says no, and motion "still" is
  #      the same zero for someone who wants her face and none of the cost.
  #   2. She DOZES. After SLEEP_AFTER with no key, no click and no notification she
  #      freezes into one static frame and #tick returns false forever — an unattended
  #      gori is back to genuinely zero animation work. #poke re-arms her.
  #   3. Even awake, #tick reports a change only when the frame that would be DRAWN
  #      differs — roughly 1 repaint/second on "lively", 0.3 on "calm", each forwarding
  #      a handful of changed cells through the backend's diff. That is what a default
  #      install now pays while someone is at the keyboard, and it is small: .draw costs
  #      7.8µs idle against the 218µs a body wipe already costs on the same frame
  #      (bench/companion_draw_bench.cr, M-series, --release).
  #
  # SINGLE FIBER, NO LOCKS — the same invariant Notifications documents. #tick runs on
  # the render loop, #poke on the input handler, .draw on render; all the main fiber. The
  # engines push notes from their own fibers into channels that the MAIN fiber drains, so
  # a controller worker must never touch a Companion.
  class Companion
    # Evaluation cadence. NOT the redraw cadence — see #repaint.
    BEAT = 200.milliseconds

    # No key, no click, no note for this long and she falls asleep (and stops ticking).
    SLEEP_AFTER = 90.seconds

    # Idle-track windows, as a shift of the beat counter: 2^n beats per window.
    BLINK_SHIFT   = 4 # 16 beats = 3.2s
    WINK_SHIFT    = 6 # 64 beats = 12.8s
    GLINT_SHIFT   = 7 # 128 beats = 25.6s
    GESTURE_SHIFT = 6 # 64 beats = 12.8s

    # …but a gesture fires in only one window in GESTURE_ODDS, so she plays one about every
    # 25 seconds and any PARTICULAR one about every three minutes. Still rare per gesture —
    # the blink is what she does, and a gesture only reads as one if it is not the norm —
    # but the RATE is sized against SLEEP_AFTER rather than against taste alone: she dozes
    # after 90 seconds, so at the old one-per-75s an operator who stepped away saw a single
    # gesture per waking spell, and the table might as well have had one entry in it.
    GESTURE_ODDS = 2

    # The gestures themselves, one pose per beat. The hash picks the script and where in the
    # window it starts, so a gesture is a tiny scripted animation rather than a single frame
    # flashed for 200ms — the yawn in particular only reads as a yawn because the mouth opens
    # before the eyes shut.
    #
    # EVERY POSE HERE LIVES IN THE CAVITY (brows + eyes + mouth), which is the constraint
    # that picked them: Mascot.draw_row paints the middle row alone, so a gesture expressed
    # in the badge, the glint or the shake is invisible to everyone running `placement =
    # bar`. The brows are part of that vocabulary — the last three scripts are told apart
    # from the first four as much by which way the lashes lean as by the eyes.
    #
    # SEVEN AND NOT MORE, because the table is bounded by what the OPENING can show rather
    # than by what reads well: @beat starts at 0 in every process, so the first firings are
    # the same fixed sequence for every user, and a spec pins that they cover the whole
    # table. Ten firings fit in the sweep, so seven scripts leave slack to choose a salt on
    # (111 of 1024 cover it); eight left four salts in the whole space, and nine none.
    GESTURES = [
      [:oh, :yawn, :yawn, :blink], # mouth opens, eyes squeeze shut, settles on a blink
      [:smile, :smile, :smile],    # eyes crinkle shut over the resting mouth
      [:squint, :squint],          # pupils shrink — peering at something
      [:flat, :flat],              # deadpan
      [:wonder, :wonder, :wry],    # one brow cocks at something, then the other — she got it
      [:pout, :pout, :blink],      # brows furrow, mouth turns over, blinked off
      [:hmm, :hmm, :hmm, :squint], # one eye narrows while she weighs it, then both
    ]
    # The longest script. The hashed start offset is bounded by (window - this) so a script
    # can never straddle a window edge and play half of itself; a spec pins the two together.
    GESTURE_MAX = 4

    # Beats she stays startled after being woken from a doze.
    WAKE_BEATS = 3

    # The badge while a background job is running: a dot bobbing in the badge cell, one
    # frame per step of whatever counter the host hands #tick.
    #
    # NOT the run loop's braille job spinner, deliberately. Two spinners of the same
    # design in one status row read as one thing rendered twice; this is her own gesture,
    # in the vocabulary the badge column already speaks ('·', '!', '×', 'z') and out of
    # glyphs the sprite has already proven in every terminal gori runs in. Index 0 is the
    # resting one, because "still" freezes here.
    WORK = {'˙', '·', '.', '·'}

    # Beats a reaction holds its PEAK face before settling into its quieter cousin — see
    # #pose_for. 8 beats is 1.6s, roughly half of the shortest mood hold (:happy, 3s), so
    # every reaction gets a visible peak and a visible settle.
    REACT_PEAK = 8

    # Reaction severity. A new note may take the face only if it ranks at or above the
    # live one — a burst of :info must not stomp on an error reaction.
    RANK = {:info => 0, :happy => 1, :warn => 2, :alarm => 3}

    # Her one unprompted line — see #greet. Everything else she says is a notification
    # someone else raised.
    GREETING = "hi! ready when you are"
    # Has she said hello in THIS PROCESS yet? The hello is a SESSION event, not a widget
    # one: the project picker builds one Companion and the session it opens builds another, so
    # a per-instance flag greets twice inside the ten seconds it takes to choose a
    # project — which reads as a glitch rather than as a character. The flag it replaced
    # was per-instance for exactly this reason at a smaller scale ("not once per enable
    # edge"); the operator being greeted is the same operator either way.
    @@greeted = false
    # Held longer than a notification bubble (3.5s). A note is a reaction to something
    # the operator just did, so they are already looking at her corner; the hello lands
    # while the tab body is still painting and their eyes are on the tab bar.
    GREET_TTL = 8.seconds

    # Sprite geometry within the body.
    #
    # Calibrated against the REAL floor: Layout.usable? refuses to render below 40x8, and
    # Layout insets by H_PADDING/V_PADDING, so the smallest body this can ever be handed is
    # 36 wide — against which the sprite plus its gutter is 11 columns. MIN_W is therefore a
    # defensive guard for non-Layout callers (and the specs) rather than something a user
    # reaches. Height is the live constraint (body.h is height - 6, so 6 needs 12 rows).
    MIN_W = 30
    MIN_H =  6
    # A terminal under this size has no room to spare for the body sprite: at 80x24 she
    # stands on real rows. A placement-honoring host (#in_bar?) then seats her in the status
    # row for that frame instead; the saved placement is never touched, so growing the
    # window brings the body sprite back.
    AUTO_BAR_W = 100
    AUTO_BAR_H =  30
    # Columns kept clear at the body's right edge: the same two rules BOTTOM_MARGIN clears
    # (a pane hairline at body.right - 1 and a nested Frame.card's at body.right - 2, which
    # doubles as Frame.scroll_gauge's thumb column), PLUS ONE for the plate strip.
    #
    # That last column is the whole reason this is 3 and not 2. Companion.draw claims a column of
    # plate either side of the sprite, so the box it actually paints is Mascot::W + 2 wide,
    # not Mascot::W — and a gutter sized for the sprite alone put the right strip exactly on
    # the nested rule. It showed up as Repeater's Response pane losing its right border for
    # the three rows she occupies, while the outer card's border one column further out
    # survived: a single missing hairline, which reads as a rendering bug.
    #
    # The vertical side needs no such term because the plate strips are left/right only.
    GUTTER = 3
    # …and TWO rows at the bottom, for the same reason. A chewed BORDER reads as a
    # rendering bug rather than as a mascot, and it would also count as something drawn
    # under her (Screen#watch), sending her to the status row on every tab. Tab bodies stack up to two rules there: the pane's own at body.bottom - 1, plus a
    # nested Frame.card's at body.bottom - 2 on the sub-tabbed tabs (Discover, Sitemap,
    # Repeater…). Clearing both is the difference between "───  ▝▄▄▄▄▄▘  ╯" and a mascot
    # sitting inside the pane.
    BOTTOM_MARGIN = 2

    BUBBLE_MIN_W = 14 # narrower than this is unreadable — drop the bubble, keep the pose
    # She may speak up to three rows now — an agent's reply is often a sentence, not a
    # headline, and a one-line cap cut it with an '…' the operator then had to chase through
    # the notification ring. Past three rows a bubble stops reading as speech and becomes a
    # banner over the tab, so the ceiling holds there; a shorter body lowers it to fit.
    BUBBLE_MAX_LINES = 3
    BUBBLE_CHROME    = 2 # the card's top and bottom border rows
    # The bubble's cap is FLUID: it tracks the body, floored at BUBBLE_BASE_W and ceilinged
    # at BUBBLE_MAX_W. A flat cap sized for the narrow case truncated notices with an '…'
    # on terminals with columns to spare, which is where most of her lines actually get
    # read. BUBBLE_SHARE is the slice of the body she may claim — she draws OVER the tab's
    # content, so a note is never worth more than a comfortable minority of the row, and
    # past ~60 columns a one-line bubble stops reading as speech and starts reading as a
    # banner. body.w - 4 still wins over all of it (see .bubble_box).
    BUBBLE_BASE_W  = 34
    BUBBLE_MAX_W   = 64
    BUBBLE_SHARE_N =  2
    BUBBLE_SHARE_D =  3

    getter frame : Mascot::Frame?
    # When the live bubble was set. The bar placement shares the status row's single text
    # slot with the toast, and the two are resolved by recency (Runner#companion_notice).
    getter bubble_at : Time::Instant?

    # `honors_placement` is the HOST's answer to "does `placement: bar` mean anything
    # here?" — true for the Runner, which has a status row to put the chip in, false for
    # the project picker and the tutorial, which have none and paint the body sprite
    # whatever the setting says. #compose folds the fields a chip cannot show, and it may
    # only do that where a chip is actually what gets drawn.
    def initialize(@notes : Notifications, @honors_placement : Bool = false)
      @cramped = false
      @frame = nil.as(Mascot::Frame?)
      @beat = 0
      @last_beat = nil.as(Time::Instant?)
      @last_poke = nil.as(Time::Instant?)
      @dozing = false
      # Set by every writer that changes what #compose would return BETWEEN two beats: a
      # note, a #say, a bubble/mood expiry, waking from a doze. Without it #tick answered
      # "the drawn frame changed" for a frame it had not recomposed — the beat gate skips
      # the compose on every tick that falls inside a beat, and the run loop polls several
      # times per beat, so a note arriving mid-beat bought a full frame rebuild that
      # repainted the PREVIOUS frame and only showed its bubble on the next beat, up to
      # BEAT later. The same wasted repaint runner.cr's on-screen gate exists to prevent,
      # arriving from the other end.
      @restless = false
      # The host's background-work counter, or nil for "nothing running" — see #tick.
      @working = nil.as(Int32?)
      @wake_until_beat = 0
      @settle_beat = -1
      @seen_id = @notes.latest_id # don't announce a backlog on enable
      @bubble = nil.as(String?)
      @bubble_at = nil.as(Time::Instant?)
      @bubble_until = nil.as(Time::Instant?)
      # Non-nil while the bubble is HELD — an addressed note (an agent's reply) waiting for the
      # operator's next key or click, with no @bubble_until of its own. The value is the
      # earliest the bubble may leave once released: its ordinary TTL from when it landed, so
      # a key that was already on its way when the reply arrived cannot erase it unread.
      @bubble_floor = nil.as(Time::Instant?)
      @mood = :info
      @mood_beat = 0
      @mood_until = nil.as(Time::Instant?)
    end

    # Advance the animation, pick up new notifications, and report whether the DRAWN frame
    # changed. Same contract as ResourceMeter#tick and the top-bar clock: a beat that lands
    # on an identical frame is silent, so the run loop never repaints on a bare timer.
    # `working` is the host's background-work counter: nil while nothing is running, else a
    # number that advances as work proceeds. She wears it as a bobbing dot in the badge
    # cell, so a run that takes minutes is visible on her face rather than only in the
    # status row's activity chip — which is off screen entirely in `placement: body`.
    #
    # A COUNTER AND NOT A BOOLEAN, because the host already has one: the Runner advances
    # @spinner_frame on a fixed cadence while a job runs and forces a repaint with it. Take
    # that same number and her bob is in lockstep with the activity chip for free — no
    # second clock to drift against it, and no repaint that was not already bought. A
    # boolean would have made her invent a cadence, and the two would beat against each
    # other in the one placement that shows both.
    def tick(now : Time::Instant, working : Int32? = nil) : Bool
      unless Settings.companion?
        # Disable edge, as in ResourceMeter#tick: drop the frame ONCE, then stay silent.
        # Clearing the timers also means a re-enable starts a fresh idle window rather
        # than waking up mid-schedule.
        return false if @frame.nil?
        reset
        return true
      end
      # ENABLE edge (no frame yet: freshly constructed, or just switched back on). Baseline
      # the notification watermark here rather than trusting whatever it held while she was
      # hidden — otherwise everything that landed in the meantime is still "new" and she
      # announces a stale result as though it had just happened. Deliberately swallows a
      # note that arrives on this very tick too: "don't announce a backlog on enable".
      if @frame.nil?
        @seen_id = @notes.latest_id
        greet(now)
      end
      @last_poke ||= now
      take_working(now, working)
      # THE BEAT CLOCK RUNS FIRST, then the state that reads it. #apply_mood stamps
      # @mood_beat with the CURRENT beat and every arc measured from it counts from there
      # — #pose_for's peak/settle and #shake_for's three-beat shudder both. Consuming a
      # note BEFORE the clock had stepped to the beat that is about to be composed put
      # every reaction one beat past its own beat 0: the shudder's opening flinch was
      # never drawn at all (the frame carrying it is composed on the next beat, by which
      # point the offset has already stepped to 0, so the "flinch, back, flinch" played
      # as a single twitch), and the peak face held REACT_PEAK - 1 beats.
      stepped = step_beat(now)
      consume_note(now)
      # A hold outlives nothing but the mode that asked for it: switched to `timed`, a reply
      # already held leaves like one that had just landed under it — its ordinary TTL counted
      # from NOW, since the switch is made in a Preferences modal that hides her, and a reply
      # held for a minute would otherwise be gone before the modal closed.
      release_bubble(now, restart: true) unless Settings.companion_holds_replies?
      expire_bubble(now)
      expire_mood(now)
      repaint(stepped)
    end

    # Pick up the host's work counter. Restless on any change, which costs nothing: the
    # host that advances this counter is repainting for it already, so her frame is
    # recomposed inside a render the run loop had committed to anyway — and being in step
    # with it is the whole reason the counter is borrowed rather than invented.
    #
    # The RISING edge pokes her. A job she is showing progress for can be started by
    # something that never touched the keyboard (an agent over MCP, a retest), and a dozing
    # mascot would sleep through the only work in the session.
    private def take_working(now : Time::Instant, working : Int32?) : Nil
      return if working == @working
      rising = @working.nil?
      @working = working
      @restless = true
      poke(now) if rising
    end

    # Any sign of life re-arms the idle clock and wakes her if she had dozed off.
    def poke(now : Time::Instant) : Nil
      @last_poke = now
      return unless @dozing
      @dozing = false
      @last_beat = now
      @wake_until_beat = @beat + WAKE_BEATS
      @restless = true # the startle is a different frame; draw it now, not a beat later
    end

    # Wake hook for the input path. Self-gated so a keystroke costs nothing at all while
    # she's disabled — the run loop calls this on every key and click. `acknowledge` is false
    # for input that is not the operator answering anything (a resize): it wakes her, but a
    # held reply stays up.
    def wake_on_input(acknowledge : Bool = true) : Nil
      return unless Settings.companion?
      now = Time.instant
      release_bubble(now) if acknowledge
      poke(now)
    end

    # Is a reply being held? The host's status row asks, in `bar`, where the bubble shares a
    # slot with the toast.
    def holding? : Bool
      !@bubble_floor.nil?
    end

    # The operator has done something, so a held reply has had its chance: from here it
    # leaves like any other bubble, at the end of its ordinary TTL or now, whichever is later.
    # #expire_bubble does the clearing on the next tick.
    #
    # `restart` counts that TTL from `now` instead of from when the reply landed: for a
    # release nobody watched happen (see #tick).
    def release_bubble(now : Time::Instant, restart : Bool = false) : Nil
      return unless floor = @bubble_floor
      @bubble_floor = nil
      if restart && (at = @bubble_at)
        floor = now + (floor - at)
      end
      @bubble_until = {now, floor}.max
    end

    # Back to the state a freshly-constructed Companion is in. The BEAT-DERIVED deadlines have to
    # go too, not just the timers: @wake_until_beat and @settle_beat are compared against
    # @beat, which reset does not rewind, so leaving them set means disabling her mid-startle
    # (or on the settle beat after a reaction) and switching back on resumes that pose
    # instead of the fresh idle window this promises.
    private def reset : Nil
      @frame = nil
      @last_beat = nil
      @last_poke = nil
      @dozing = false
      @wake_until_beat = @beat
      @settle_beat = -1
      @mood_beat = @beat
      @bubble = nil
      @bubble_at = nil
      @bubble_until = nil
      @bubble_floor = nil
      @mood = :info
      @mood_until = nil
      @restless = false
      @working = nil
      @seen_id = @notes.latest_id
    end

    # --- the beat clock ------------------------------------------------------

    # Step the beat, and report whether it moved — the one input that can change the frame
    # on its own, since every idle track is a pure function of @beat.
    private def step_beat(now : Time::Instant) : Bool
      return false if @dozing # asleep: the static frame is already drawn, do nothing
      if last = @last_beat
        # NOT `last + BEAT`: after a stall (a modal held open, the process suspended) she
        # resumes from now rather than burst-catching-up through every missed beat.
        return false if now - last < BEAT
        @last_beat = now
        @beat &+= 1
      else
        @last_beat = now
      end
      check_doze(now)
      true
    end

    # Recompose and diff. `stepped` is the beat clock's verdict, @restless is every other
    # writer's; composing on neither is what keeps a still beat free.
    private def repaint(stepped : Bool) : Bool
      return false unless stepped || @restless
      @restless = false
      next_frame = compose
      return false if next_frame == @frame
      @frame = next_frame
      true
    end

    private def check_doze(now : Time::Instant) : Nil
      return if @dozing
      # Not while there is work to show. The doze exists so an UNATTENDED gori animates
      # nothing; a run in flight is the one case where the corner has something to say with
      # nobody at the keyboard, and the host is repainting for it regardless.
      return if @working
      poke = @last_poke
      return unless poke && now - poke >= SLEEP_AFTER
      @dozing = true
    end

    # The host's terminal size this frame — see AUTO_BAR_W.
    def resize(w : Int32, h : Int32) : Nil
      @cramped = w < AUTO_BAR_W || h < AUTO_BAR_H
    end

    # The boxes the host watches while it draws the body, or nil when she is in the bar for
    # another reason and the answer would change nothing. Her plate, one column wider on the
    # left (the `:error` shake travels there, and a wide glyph whose second cell is under her
    # starts there), plus the speech bubble while she has something to say.
    def body_spots(body : Rect) : Array(Rect)?
      return nil if !@honors_placement || Settings.companion_in_bar? || @cramped
      return nil unless rect = Companion.place(body)
      plate = Companion.plate_rect(body, rect)
      x = {plate.x - 1, body.x}.max
      spots = [Rect.new(x, plate.y, plate.right - x, plate.h)]
      if (msg = @frame.try(&.bubble)) && (box = Companion.bubble_box(body, rect, msg))
        spots << box
      end
      spots
    end

    # Did the tab draw anything where she would stand or speak this frame? Then she steps
    # down to the status row for it, exactly as she does on a cramped terminal — the saved
    # placement is never touched, and an empty corner brings the body sprite back.
    property? covering : Bool = false

    # In the bar ONLY because of what the tab drew, with the placement still `body`. The host
    # keeps the body sprite's own visibility rules for that case (hidden under a modal and
    # while typing in an editor), so yielding never shows her where `body` would have hidden
    # her, and never buys the repaints that gate exists to save.
    def yielded? : Bool
      @honors_placement && @covering && !Settings.companion_in_bar? && !@cramped
    end

    # THE effective placement: is she drawn as the status-row chip rather than the body
    # sprite? Every host branch (render, chip, notice slot, hit test, the
    # #compose fold) asks this one predicate, so they cannot disagree.
    def in_bar? : Bool
      @honors_placement && (Settings.companion_in_bar? || @cramped || @covering)
    end

    # The frame to draw. A pure function of @beat and the mood/bubble state — never of the
    # wall clock — or the same beat could yield two different frames and the diff would
    # stop being meaningful (or specifiable).
    private def compose : Mascot::Frame
      # FIELDS THE BAR CANNOT SHOW ARE FOLDED HERE. `placement: bar` paints
      # Mascot.draw_row, which is the middle row plus the badge — so the glint (which
      # sweeps the crown and the left wall) and the shake (which has nowhere to travel
      # inside a status chip) are mute in that placement. Carried on the Frame anyway they
      # still make it compare unequal to its neighbour, and #tick would report a change the
      # chip forwards not one cell of — the glint alone is six of them per sweep and a
      # sweep every 25 seconds, which measured out at a QUARTER of every change she reports
      # in bar. Same class as the wink :idle folds below, and as the on-screen gate in
      # runner.cr; this is the third face of it.
      #
      # The BADGE is not in that set: Mascot::BAR_W borrows it into the chip precisely so
      # the mood is not left to a hue shift of one gold. A field leaves this fold the
      # moment the chip learns to draw it.
      bar = in_bar?
      if @dozing
        return Mascot::Frame.new(pose: :doze, badge: 'z', mood: :doze, bubble: @bubble)
      end
      if @beat < @wake_until_beat
        # Startled awake, then settles.
        return Mascot::Frame.new(pose: :alert, badge: '·', bubble: @bubble)
      end
      mood = @mood
      pose = pose_for(mood)
      Mascot::Frame.new(
        pose: pose,
        # ONLY :idle TAKES A WINK. Mascot.cavity ignores the field on every other pose, so
        # asking for one there produces a Frame that compares unequal to its neighbour and
        # paints identical cells — #tick reports a change the backend's diff then forwards
        # nothing for. Exactly what shake_for's ceiling refuses to do, and it was already
        # happening on any blink beat that landed inside a wink window; the multi-beat
        # gestures would have made it routine.
        wink: mood == :info && pose == :idle ? wink_for : :none,
        badge: badge_for(mood),
        glint: bar ? -1 : glint_for,
        mood: mood,
        bubble: @bubble,
        shake: bar ? 0 : shake_for(mood),
      )
    end

    # A REACTION IS AN ARC, NOT ONE FROZEN FACE. A mood is held for three to five seconds
    # (mood_hold) — fifteen to twenty-five beats of an identical sprite, which is long
    # enough that she stops reading as reacting and starts reading as stuck. So she hits
    # the peak face, holds it for REACT_PEAK, then settles into a quieter cousin of it for
    # the remainder: beams then smiles, tenses then considers, recoils then stares.
    #
    # THE PEAK IS BEAT 0 OF THE MOOD, which is the half of this that matters: the settle is
    # a tail on a reaction someone already saw, never a different first impression. It also
    # costs exactly one extra frame change per note, so the repaint budget is untouched.
    #
    # Unlike the idle tracks this plays on `calm` too — "calm drops the rest" is about
    # motion she starts on her own, and a reaction is an answer to something the operator
    # just did.
    private def pose_for(mood : Symbol) : Symbol
      settled = @beat - @mood_beat >= REACT_PEAK
      case mood
      when :happy then settled ? :smile : :happy
      when :warn  then settled ? :hmm : :alert
      when :alarm then settled ? :flat : :error # ×_× recoil, then a stunned stare
      else             idle_pose
      end
    end

    # The idle face, resolved through ONE ladder so exactly one track can own the cavity on
    # a given beat. Two of them writing it independently is the wink bug in another costume:
    # a blink landing inside a gesture would either flicker or silently lose to whichever
    # branch was written last.
    private def idle_pose : Symbol
      # The settle beat right after a reaction expires reads as her composing herself.
      return :blink if @beat == @settle_beat
      gesture_pose || (blink? ? :blink : :idle)
    end

    # A REACTION OUTRANKS THE WORK BADGE. One cell, two things that want it, and a failure
    # mid-run is exactly when the `×` matters most — the work is still legible in the
    # status row's own chip, and the reaction settles in a few seconds either way.
    private def badge_for(mood : Symbol) : Char?
      case mood
      when :happy then '·'
      when :warn  then '!'
      when :alarm then '×'
      else             work_badge
      end
    end

    private def work_badge : Char?
      return nil unless w = @working
      # "still" takes the resting frame and holds it: the fact that work is running is not
      # motion she started, but the bob is.
      Settings.companion_still? ? WORK[0] : WORK[w.remainder(WORK.size).abs]
    end

    # The :error reaction gets a three-beat shudder; every other mood sits still.
    #
    # LEFT-ONLY, and that is geometry rather than taste. GUTTER reserves exactly three
    # columns at the body's right edge and .draw's right plate strip already claims one of
    # them, so a single column of rightward travel puts that strip back on the nested
    # Frame.card rule at body.right - 2 — the bug GUTTER was widened to 3 to fix, returning
    # for the 200ms of the beat. .draw clamps it away, but a Frame whose shake the draw
    # silently folds is no longer an exact description of what is painted, and #tick's
    # field-wise compare (which is what makes "did the drawn thing change" answerable at
    # all) would report a change that produces identical cells.
    #
    # So flinch-back-flinch instead of left-right-still: same three beats, same read, and
    # every offset it emits is one .draw honours.
    private def shake_for(mood : Symbol) : Int32
      # The one part of a REACTION "still" drops, because it is the one part that is
      # literally movement — she keeps the ×_× face, she just does not flinch wearing it.
      return 0 if Settings.companion_still?
      return 0 unless mood == :alarm
      case @beat - @mood_beat
      when 0, 2 then -1
      else           0
      end
    end

    # --- idle tracks ---------------------------------------------------------
    #
    # Randomness without Random: a pure hash of the WINDOW index, following the project
    # picker's star_hash. No state to seed, snapshot or drift, and a spec can replay the
    # exact same schedule.

    def self.beat_hash(n : Int32, salt : UInt32) : UInt32
      h = (n.to_u32! &* 0x9E3779B1_u32) ^ (salt &* 0x85EBCA77_u32)
      h ^= h >> 15
      h &*= 0xC2B2AE3D_u32
      h ^ (h >> 13)
    end

    private def window(shift : Int32, salt : UInt32) : {UInt32, Int32}
      win = @beat >> shift
      {Companion.beat_hash(win, salt), @beat & ((1 << shift) - 1)}
    end

    # One blink per window at a hashed offset, plus a double-blink in one window in four.
    # On "calm" the window doubles, so she blinks half as often; on "still" there is no
    # window at all. The blink is the LAST track to go, which is why it is the one that
    # tells the three modes apart: with it gone #compose is constant across every idle
    # beat, so #repaint answers false forever and a still Miss Ring costs the run loop
    # nothing whatsoever — the doze, without the ninety-second wait.
    private def blink? : Bool
      return false if Settings.companion_still?
      shift = Settings.companion_lively? ? BLINK_SHIFT : BLINK_SHIFT + 1
      h, off = window(shift, 1_u32)
      at = (h % 13).to_i
      return true if off == at
      ((h >> 8) & 3) == 0 && off == at + 2
    end

    # One gesture in one window in GESTURE_ODDS — which script, and where in the window it
    # starts, both from the hash. Returns the pose for THIS beat, or nil for "no gesture
    # running", which is the common answer by a wide margin.
    #
    # Lively only, like the wink and the glint: "calm halves the blink rate and drops the
    # rest" is the contract someone on SSH or a battery picked.
    private def gesture_pose : Symbol?
      return nil unless Settings.companion_lively?
      h, off = window(GESTURE_SHIFT, 4_u32) # salts 1..3 are the blink, wink and glint
      return nil unless h % GESTURE_ODDS == 0
      # WHICH gesture is its OWN draw rather than a slice of the gate's hash, and the salt is
      # chosen rather than incidental. @beat starts at 0 in every process, so the schedule's
      # opening is not a sample of it — it IS the schedule as far as most sessions get, the
      # same fixed sequence for every user of every build. Bits of `h` are only
      # pseudo-independent of the `% GESTURE_ODDS` that just selected on it, and that opening
      # left the deadpan unplayed through its first twenty minutes: a draw can be flawless in
      # aggregate and still hide a quarter of the feature across the only stretch most people
      # watch. Salt 918 opens on the seven scripts in seven firings — a clean permutation,
      # every gesture inside the first three minutes — and stays even long-run (±1.7% over
      # 25k firings); the spec below pins the first half of that, which is the half a retune
      # can silently lose. Re-derive it by replaying this arithmetic offline if the table
      # changes size: the salt is tuned to GESTURES.size and does not survive a new entry.
      script = GESTURES[(Companion.beat_hash(@beat >> GESTURE_SHIFT, 918_u32) % GESTURES.size).to_i]
      # Bounded by the window MINUS the longest script, so the whole thing plays inside one
      # window — a script that ran off the end would drop its last beats, and the yawn would
      # lose the blink it settles on.
      at = ((h >> 9) % ((1 << GESTURE_SHIFT) - GESTURE_MAX)).to_i
      d = off - at
      return nil if d < 0 || d >= script.size
      script[d]
    end

    # A wink in one window in three, 2 beats long, side chosen by the hash. This is what
    # replaced a gaze slide: the lashes occupy the outer face cells, so the eye pair has
    # nowhere left to slide — and a wink suits her better anyway.
    private def wink_for : Symbol
      return :none unless Settings.companion_lively?
      h, off = window(WINK_SHIFT, 2_u32)
      return :none unless h % 3 == 0
      at = ((h >> 6) % 56).to_i
      return :none unless off >= at && off < at + 2
      ((h >> 3) & 1) == 0 ? :left : :right
    end

    # The specular walks GLINT_PATH one cell per two beats — polished gold turning under a
    # light. Two cells change, which is why this and not a vertical bob: a bob would
    # rewrite the whole plate every beat and visibly jitter against the body text.
    private def glint_for : Int32
      return -1 unless Settings.companion_lively?
      h, off = window(GLINT_SHIFT, 3_u32)
      at = ((h >> 4) % 116).to_i
      d = off - at
      return -1 if d < 0 || d >= Mascot::GLINT_PATH.size * 2
      d // 2
    end

    # --- notifications -------------------------------------------------------

    # Say hello the first time she appears. ONCE PER PROCESS (see @@greeted), not once per
    # enable edge and not once per Companion: someone flipping her on and off in the settings
    # view to see what she looks like is not asking to be greeted each time, and neither
    # is someone crossing from the project picker into the session it opens.
    #
    # Gated on `notices` like everything else she says — a reader who turned her speech
    # off asked for a silent mascot — and it burns the flag either way, so turning
    # notices on an hour later does not produce a stale hello. The mood stays :info: a
    # mood is a reaction to a note's LEVEL, and a greeting has none.
    private def greet(now : Time::Instant) : Nil
      return if @@greeted
      @@greeted = true
      return unless Settings.companion_notices?
      @bubble = GREETING
      @bubble_at = now
      @bubble_until = now + GREET_TTL
      @bubble_floor = nil
      @restless = true
    end

    # Do not say hello this process: a session that opens on a warning (capture off, a
    # fallback port) has something to say that matters more, and the greeting — newer than
    # any toast set before her first tick — would hold the status row for its whole TTL.
    def self.skip_greeting! : Nil
      @@greeted = true
    end

    # Forget that this process has been greeted. A SPEC SEAM only — nothing in the app
    # un-greets, because nothing in a run of gori is a second first meeting.
    def self.forget_greeting! : Nil
      @@greeted = false
    end

    # Speak a line that did not come from the notification ring — same contract as a note
    # (condensed, mood-ranked, wakes her), for a surface that has something to tell the
    # operator but no Notifications behind it. The project picker is the one caller: it
    # exists before any project, so there is no session ring for the update check to push
    # into, and routing one line through a whole Notifications instance would only make
    # the picker look like it has a notification centre it does not have.
    #
    # Not a way to bypass her Notices setting: the same gate that silences the ring
    # silences this.
    def say(message : String, now : Time::Instant, level : Symbol = :info) : Nil
      return unless Settings.companion_notices?
      mood = mood_of(level)
      @bubble = condense(message)
      @bubble_at = now
      @bubble_until = now + bubble_ttl(mood)
      @bubble_floor = nil
      apply_mood(mood, now)
      @restless = true
      poke(now)
    end

    private def consume_note(now : Time::Instant) : Nil
      id = @notes.latest_id
      return if id <= @seen_id # empty, unchanged, or post-clear
      seen = @seen_id
      @seen_id = id
      return unless latest = @notes.latest
      return unless Settings.companion_notices?
      # She reads one note per tick. A reply is the one worth reaching back for, in either
      # replies mode: `timed` changes how long it stays, not whether it is said.
      note = latest.addressed? ? latest : (@notes.latest_addressed_after(seen) || latest)
      # A HELD reply outranks the notices that land behind it. Holding exists so the operator
      # gets to read what an agent said to them; a fuzzer finishing thirty seconds later would
      # otherwise take the bubble and leave the reply to be found in the ring after all. The
      # later note still gets her face and the toast — only the words stay. A newer REPLY does
      # take the bubble: between two things said to the operator, the newest is the one.
      if @bubble_floor && !note.addressed?
        apply_mood(mood_of(note.level), now)
        @restless = true
        poke(now)
        return
      end
      @bubble = condense(note.message)
      @bubble_at = now
      timed = now + bubble_ttl(mood_of(note.level))
      if note.addressed? && Settings.companion_holds_replies?
        @bubble_until = nil
        @bubble_floor = timed
      else
        @bubble_until = timed
        @bubble_floor = nil
      end
      apply_mood(mood_of(note.level), now)
      # A note that landed behind the reply in the same tick still gets her face, exactly as
      # it would a tick later (the held branch above); #apply_mood keeps the higher rank.
      apply_mood(mood_of(latest.level), now) unless latest.same?(note)
      @restless = true
      poke(now) # a result is worth waking up for
    end

    private def mood_of(level : Symbol) : Symbol
      case level
      when :success        then :happy
      when :warn, :warning then :warn # :warning is a live typo at two push sites
      when :error          then :alarm
      else                      :info
      end
    end

    # A lower-ranked note always replaces the bubble TEXT (the newest message must be the
    # one on screen) but never downgrades a live reaction's FACE.
    private def apply_mood(mood : Symbol, now : Time::Instant) : Nil
      if (until_ = @mood_until) && RANK[mood] < RANK[@mood] && now < until_
        return # a live higher-ranked reaction keeps the face
      end
      @mood = mood
      @mood_beat = @beat
      @mood_until = mood == :info ? nil : now + mood_hold(mood)
    end

    private def mood_hold(mood : Symbol) : Time::Span
      case mood
      when :happy then 3.seconds
      when :warn  then 4.seconds
      when :alarm then 5.seconds
      else             0.seconds
      end
    end

    private def bubble_ttl(mood : Symbol) : Time::Span
      case mood
      when :warn  then 5.seconds
      when :alarm then 6.seconds
      else             3500.milliseconds
      end
    end

    private def expire_bubble(now : Time::Instant) : Nil
      return unless until_ = @bubble_until
      return if now < until_
      @bubble = nil
      @bubble_at = nil
      @bubble_until = nil
      @restless = true
    end

    private def expire_mood(now : Time::Instant) : Nil
      return unless until_ = @mood_until
      return if now < until_
      @mood = :info
      @mood_until = nil
      @settle_beat = @beat + 1
      @restless = true
    end

    # First line only, control bytes dropped, whitespace squeezed. The result is stored
    # UNTRUNCATED — the column clamp happens in .draw, so a resize is not an animation
    # change.
    private def condense(msg : String) : String
      if Screen.printable_ascii?(msg) && !msg.starts_with?(' ') &&
         !msg.ends_with?(' ') && !msg.includes?("  ")
        return msg
      end
      String.build do |io|
        space = false
        msg.each_char do |ch|
          break if ch == '\n'
          if ch.control? || ch.whitespace?
            space = !io.empty?
          else
            io << ' ' if space
            io << ch
            space = false
          end
        end
      end
    end

    # --- geometry + rendering (pure; explicit Frame, so specs need no clock) ----

    # Where the 8x3 sprite grid lands, or nil when the body is too small for her at all.
    # Nothing is cached — this is recomputed from the live body every frame, so a resize
    # needs no invalidation.
    def self.place(body : Rect) : Rect?
      return nil if body.w < MIN_W || body.h < MIN_H
      x = body.right - GUTTER - Mascot::W
      y = body.bottom - Mascot::H - BOTTOM_MARGIN
      return nil if x < body.x || y < body.y
      Rect.new(x, y, Mascot::W, Mascot::H)
    end

    # Did a press land on her? ASKED OF THE FRAME, because .draw paints two things and a
    # hit test that knows about only one of them is a hole: the bubble is the wider of the
    # two, it is the half that carries TEXT, and it is therefore the half a reader reaches
    # for. Missing it sent the press through to the tab underneath — a click that visibly
    # lands on a speech bubble and selects the flow row behind it, which is the exact
    # failure the sprite's own hit test exists to prevent.
    #
    # TWO RECTS AND NOT THEIR UNION. The bubble sits above her and is right-aligned to her
    # plate, so a union would claim the cells left of her on the sprite's own rows — cells
    # .draw never touches, and the body is entitled to every one of them.
    def self.hit?(body : Rect, frame : Mascot::Frame, mx : Int32, my : Int32) : Bool
      return false unless rect = place(body)
      return true if plate_rect(body, rect).contains?(mx, my)
      return false unless msg = frame.bubble
      return false unless box = bubble_box(body, rect, msg)
      box.contains?(mx, my)
    end

    # The sprite plus the column of plate either side that .draw claims — what a pointer
    # sees as her body.
    #
    # The RESTING box. The :error shudder shifts her a column for two beats, and a target
    # that moves out from under a pointer mid-press is a worse trade than one that is a
    # column off for 400ms of a reaction — the same reason .place is recomputed from the
    # live body rather than cached, read the other way round.
    def self.plate_rect(body : Rect, rect : Rect) : Rect
      x = {rect.x - 1, body.x}.max
      Rect.new(x, rect.y, {rect.right + 1, body.right}.min - x, rect.h)
    end

    def self.hit_rect(body : Rect) : Rect?
      return nil unless rect = place(body)
      plate_rect(body, rect)
    end

    # How wide she may speak in a body this wide, BEFORE the body's own `- 4` clamp. Pure
    # arithmetic on a width so a spec can sweep it without a Screen.
    def self.bubble_cap(body_w : Int32) : Int32
      share = body_w * BUBBLE_SHARE_N // BUBBLE_SHARE_D
      share.clamp(BUBBLE_BASE_W, BUBBLE_MAX_W)
    end

    # Above the sprite, right-aligned to it, tail pointing down at her cap. Above rather
    # than beside because the body's right edge is a pane border or a scroll gauge, and a
    # side bubble would cover the list rows the user is actually reading.
    def self.bubble_box(body : Rect, plate : Rect, msg : String) : Rect?
      measure_bubble(body, plate, msg).try(&.first)
    end

    private def self.measure_bubble(body, plate, msg)
      cap = {bubble_cap(body.w), body.w - 4}.min
      return nil if cap < BUBBLE_MIN_W
      # How many text rows fit ABOVE the sprite, bounded by the three-line ceiling.
      room = plate.y - body.y - BUBBLE_CHROME
      return nil if room < 1
      lines = bubble_lines(msg, cap - 4, {BUBBLE_MAX_LINES, room}.min)
      return nil if lines.empty?
      content = lines.max_of { |l| Screen.display_width(l) }
      w = { {content + 4, BUBBLE_MIN_W}.max, cap }.min
      h = lines.size + BUBBLE_CHROME
      x = {plate.right - w, body.x + 1}.max
      y = plate.y - h
      return nil if y < body.y
      {Rect.new(x, y, w, h), lines, cap}
    end

    # The message split into at most `max` visual rows at `width` columns. Column-aware
    # (via Wrap.layout), so a spaceless Korean run wraps by character and a spaced line by
    # its grid; the last row is marked '…' when the message did not fit. Pure — the box math
    # and the draw both call it, so they can never disagree about the line count.
    def self.bubble_lines(msg : String, width : Int32, max : Int32) : Array(String)
      return [] of String if width <= 0 || max < 1
      lay = Wrap.layout(msg, width, limit: max)
      return [msg] if lay.rows == 1
      n = {lay.rows, max}.min
      lines = Array(String).new(n) { |r| msg[lay.start_of(r)...lay.end_of(r)] }
      if lay.rows > max && !lines.empty?
        last = lines[-1]
        cut = Screen.column_for(last, {width - 1, 1}.max)
        lines[-1] = last[0, cut].rstrip + "…"
      end
      lines
    end

    def self.draw(screen : Screen, body : Rect, frame : Mascot::Frame) : Nil
      return unless rect = place(body)
      pal = Mascot.palette(frame.mood, Theme.bg)

      if msg = frame.bubble
        if layout = measure_bubble(body, rect, msg)
          box, lines, cap = layout
          # Wide glyphs can leave a ragged edge. A tighter box still
          # needs the original second wrap at its actual width.
          lines = bubble_lines(msg, box.w - 4, box.h - BUBBLE_CHROME) if box.w != cap
          draw_bubble(screen, box, lines, rect, pal)
        end
      end

      # Shake the plate. The ceiling is `rect.x`, NOT `body.right - rect.w`: GUTTER reserves
      # exactly three columns at the right edge and the right plate strip already claims one
      # of them, so a single column of rightward travel puts that strip back on the nested
      # Frame.card rule at body.right - 2 — the very bug GUTTER was widened to 3 to fix. The
      # ceiling therefore folds a +1 to 0 and the shudder plays as a flinch LEFT and back,
      # which is the only direction with room. The floor keeps her inside the body.
      x = (rect.x + frame.shake).clamp(body.x, rect.x)
      # A column of plate either side so she never butts against body text. Only the two
      # STRIPS — Mascot.draw already claims every cell it covers opaquely, so filling the
      # whole box first would rewrite cells that are about to be overwritten, on every
      # frame she is drawn (which is every frame, not just the ones where she moves).
      rect.h.times do |i|
        screen.cell(x - 1, rect.y + i, ' ', pal.plate, pal.plate) if x - 1 >= body.x
        r = x + rect.w
        screen.cell(r, rect.y + i, ' ', pal.plate, pal.plate) if r < body.right
      end
      Mascot.draw(screen, x, rect.y, frame, pal)
    end

    private def self.draw_bubble(screen : Screen, box : Rect, lines : Array(String),
                                 plate : Rect, pal : Mascot::Palette) : Nil
      Tui::Frame.card(screen, box, bg: Theme.elevated, border: pal.ring)
      # The same split the box was sized from, so a row can never render wider than it.
      lines.each_with_index do |line, i|
        screen.text(box.x + 2, box.y + 1 + i, line, Theme.text_bright, Theme.elevated,
          width: box.w - 4)
      end
      # Tail: one '─' of the bottom rule becomes '┬' over her cap, clamped inside the
      # corners so it can never eat a ╰ or ╯.
      tail = (plate.x + 4).clamp(box.x + 2, box.right - 3)
      screen.cell(tail, box.bottom - 1, '┬', pal.ring, Theme.elevated)
    end
  end
end
