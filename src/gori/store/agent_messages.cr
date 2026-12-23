require "json"

module Gori
  # One line the operator sent from the TUI to an attached agent session (#1090), as the
  # `events` feed carries it: `source = "operator"`, `kind = "agent_message"`, the text in
  # `message`, the addressing in `payload`. No table of its own — the feed already has the
  # never-reused AUTOINCREMENT cursor every courier needs, the retention sweep, and a reader
  # (`list_events`) on every surface.
  #
  # `target` is `"all"` or `"pid:<n>"`, where `<n>` is the pid of the `gori mcp` PROCESS
  # (`AgentPresence::Entry#pid` for a kind-`mcp` entry) — the one thing the TUI can name and
  # the one thing the courier inside that process knows about itself. Not the agent's own
  # pid: the TUI never sees it, and it differs per client.
  #
  # A message that CLOSES an `ask_operator` question (#1324) carries `in_reply_to` (the
  # question's feed id), `outcome` (`AgentQuestion::OUTCOMES`) and the question's own line, so
  # every route that carries a message frames it as the answer it is — the socket and the
  # tool-result carry see only this row, never the question. `text` is then the chosen label,
  # or a placeholder for a dismissal or an expiry. `approval` is carried over from the question
  # (#1585): the answer to a held call grants it, and an `ask_operator` answer grants nothing,
  # so the two must not be worded alike.
  record AgentMessage, id : Int64, text : String, target : String, from_tab : String?,
    flow_ids : Array(Int64), created_at : Int64, in_reply_to : Int64? = nil,
    outcome : String? = nil, question : String? = nil, approval : Bool = false do
    def self.payload_json(target : String, from_tab : String?, flow_ids : Array(Int64),
                          in_reply_to : Int64? = nil, outcome : String? = nil,
                          question : String? = nil, approval : Bool = false) : String
      JSON.build do |j|
        j.object do
          j.field "target", target
          j.field "from_tab", from_tab if from_tab
          j.field("flow_ids") { j.array { flow_ids.each { |id| j.number(id) } } } unless flow_ids.empty?
          j.field "in_reply_to", in_reply_to if in_reply_to
          j.field "outcome", outcome if outcome
          j.field "question", question if question
          j.field "approval", true if approval
        end
      end
    end

    # Does this message close a question rather than say something new?
    def answer? : Bool
      !in_reply_to.nil?
    end

    # A feed row → a message, or nil when the payload does not parse as one (a hand-written
    # row through `insert_event`; ignored rather than delivered blind).
    def self.from_row(row : Store::EventRow) : AgentMessage?
      return nil unless row.kind == KIND
      h = row.payload.try { |p| JSON.parse(p).as_h? }
      return nil unless h
      target = h["target"]?.try(&.as_s?) || return nil
      ids = h["flow_ids"]?.try(&.as_a?).try(&.compact_map(&.as_i64?)) || [] of Int64
      new(row.id, row.message, target, h["from_tab"]?.try(&.as_s?), ids, row.created_at,
        h["in_reply_to"]?.try(&.as_i64?), h["outcome"]?.try(&.as_s?), h["question"]?.try(&.as_s?),
        h["approval"]?.try(&.as_bool?) || false)
    rescue JSON::ParseException
      nil
    end

    # Is this message for the courier running in process `pid`?
    def for?(pid : Int64) : Bool
      target == "all" || target == "pid:#{pid}"
    end

    KIND   = "agent_message"
    SOURCE = "operator"
  end

  # What a courier (or the agent's own `operator_messages` call) reported about one message:
  # which route carried it and whether it landed. `via` is one of the five `VIA_*` constants
  # below, and which of them are CARRIED is the load-bearing part; `ok: false` with
  # `via: "poll"` means "no live route, left in the feed for the agent to read".
  record AgentDelivery, id : Int64, message_id : Int64, via : String, target_label : String,
    ok : Bool, reason : String?, created_at : Int64, pid : Int64 = 0_i64 do
    KIND = "agent_delivery"
    # Routes. `poll` is the courier's DEPOSIT (no live route; the row waits in the feed) and is
    # `ok` — nothing failed. `picked_up` is the agent's own `operator_messages` read. `socket`
    # is a peer-note write that landed; `codex_queue` is a line the `codex` CLI accepted for
    # that session's thread; `channel` is a fire-and-forget push.
    VIA_POLL        = "poll"
    VIA_PICKED_UP   = "picked_up"
    VIA_SOCKET      = "socket"
    VIA_CHANNEL     = "channel"
    VIA_CODEX_QUEUE = "codex_queue"
    # `tool_result` is the same pickup the agent's own `operator_messages` call makes, minus
    # the remembering: the message rode back on the result of whatever gori tool the agent
    # called next. The client returned that result to its model, which is exactly as far as
    # the socket route can see too.
    VIA_TOOL_RESULT = "tool_result"
    # The routes that CONFIRM a message reached the session, so `operator_messages` need not
    # carry it again: a socket write that landed, the agent's own poll pickup, a `codex
    # queue` the CLI accepted (it exits non-zero and says why when the thread cannot take it),
    # or a tool result the client asked for and was answered.
    # A `channel` push is unverifiable (a session that never registered the channel drops it
    # without a word) and a `poll` deposit is not a delivery — neither retires the message, so
    # a dropped channel can never turn into a silently lost message. An unknown via is treated
    # the same, the safe way: re-deliverable, never lost.
    CARRIED = {VIA_SOCKET, VIA_PICKED_UP, VIA_CODEX_QUEUE, VIA_TOOL_RESULT}

    def self.from_row(row : Store::EventRow) : AgentDelivery?
      return nil unless row.kind == KIND
      h = row.payload.try { |p| JSON.parse(p).as_h? }
      return nil unless h
      mid = h["message_id"]?.try(&.as_i64?) || return nil
      new(row.id, mid, h["via"]?.try(&.as_s?) || VIA_POLL, h["target"]?.try(&.as_s?) || "agent",
        h["ok"]?.try(&.as_bool?) || false, h["reason"]?.try(&.as_s?), row.created_at,
        h["pid"]?.try(&.as_i64?) || 0_i64)
    rescue JSON::ParseException
      nil
    end
  end

  # The agent's answer to the operator (#1090): one line for the ring and Miss Ring's bubble,
  # an optional long form the ring opens on ↵. `source: "agent"`, `kind: "agent_reply"`,
  # `actor: "mcp"` — the same row shape the agent's other actions already leave in the feed.
  #
  # The KIND means "addressed to the operator", and `source` says who is speaking: a script's
  # `gori run notify` (#1323) writes the same kind under `source: "script"`, `actor: "cli"`, so
  # one drain and one watermark (#1322) serve both, and the ring's `ai` marker — which reads the
  # source — never claims a shell loop is an agent.
  record AgentReply, id : Int64, summary : String, detail : String?, level : String,
    target_label : String, pid : Int64, in_reply_to : Int64?, created_at : Int64,
    source : String = SOURCE_AGENT do
    KIND          = "agent_reply"
    SOURCE_AGENT  = "agent"
    SOURCE_SCRIPT = "script"
    LEVELS        = %w[info success warn error]
    # A summary is ONE line for a one-row ring; a detail is bounded like any stored blob.
    SUMMARY_MAX = 200
    DETAIL_MAX  = 32 * 1024

    def self.from_row(row : Store::EventRow) : AgentReply?
      return nil unless row.kind == KIND
      h = row.payload.try { |p| JSON.parse(p).as_h? } || {} of String => JSON::Any
      new(row.id, row.message, h["detail"]?.try(&.as_s?), row.level,
        h["target"]?.try(&.as_s?) || "agent", h["pid"]?.try(&.as_i64?) || 0_i64,
        h["in_reply_to"]?.try(&.as_i64?), row.created_at, row.source)
    rescue JSON::ParseException
      nil
    end

    # A detail cut to `DETAIL_MAX` on a character boundary, with a trailing marker saying so.
    # One home for the cut, shared by replies and `ask_operator` questions (#1324).
    def self.cap_detail(detail : String?) : String?
      d = detail
      return d unless d && d.bytesize > DETAIL_MAX
      # Back the cut off to a character boundary: `scrub` writes one U+FFFD per stray byte of a
      # split sequence, so dropping a single trailing one left 1-2 behind.
      bytes = d.to_slice
      cut = DETAIL_MAX
      while cut > 0 && bytes[cut] & 0xC0 == 0x80
        cut -= 1
      end
      String.new(bytes[0, cut]).scrub + "\n… (cut)"
    end

    # The first line of what the agent sent, capped — the rest belongs in `detail`.
    def self.summary_line(text : String) : String
      line = text.each_line.first? || ""
      line = line.strip
      line.size > SUMMARY_MAX ? line[0, SUMMARY_MAX - 1] + "…" : line
    end
  end

  class Store
    # Post one operator message. `from_tab` and `flow_ids` are context for the reader (which
    # tab the operator was on, what they had marked), never inlined into the text.
    def post_agent_message(text : String, target : String, from_tab : String?,
                           flow_ids : Array(Int64) = [] of Int64) : Int64
      insert_event("operator", AgentMessage::KIND, "info", text,
        payload: AgentMessage.payload_json(target, from_tab, flow_ids), actor: "tui")
    end

    # Record how a message was (or was not) delivered. `via` names the route, `target` the
    # session as the operator would recognise it (`claude-code pid 48213`), `pid` the courier
    # process that handled it — a broadcast has one row PER recipient, and the poll layer must
    # not read claude-code's socket delivery as "codex already has it".
    def record_agent_delivery(message_id : Int64, via : String, target : String, ok : Bool,
                              reason : String? = nil, pid : Int64 = 0_i64) : Int64
      level = !ok ? "warn" : (via == AgentDelivery::VIA_POLL ? "info" : "success")
      summary =
        if !ok
          "#{target}: #{reason || "not delivered"}"
        elsif via == AgentDelivery::VIA_POLL
          "left for #{target} to pick up"
        else
          "delivered to #{target} (#{via})"
        end
      payload = JSON.build do |j|
        j.object do
          j.field "message_id", message_id
          j.field "via", via
          j.field "target", target
          j.field "ok", ok
          j.field "pid", pid
          j.field "reason", reason if reason
        end
      end
      insert_event("operator", AgentDelivery::KIND, level, summary, payload: payload)
    end

    # The agent's reply. `level` outside `AgentReply::LEVELS` becomes `info`; `detail` is cut
    # to `DETAIL_MAX` on a character boundary (the row says so with a trailing marker).
    def record_agent_reply(summary : String, detail : String?, level : String, target : String,
                           pid : Int64, in_reply_to : Int64? = nil) : Int64
      level, payload = reply_row(detail, level, target, pid, in_reply_to)
      insert_event("agent", AgentReply::KIND, level, AgentReply.summary_line(summary), payload: payload, actor: "mcp")
    end

    # A script's line for the operator (`gori run notify`, #1323): the reply's row shape under
    # its own source, so the ring shows it without the `ai` marker. `target` names the sender
    # the way a ring row reads it (`gori run pid 4242`).
    def record_script_notice(summary : String, detail : String?, level : String, target : String,
                             pid : Int64) : Int64
      level, payload = reply_row(detail, level, target, pid, nil)
      insert_event("script", AgentReply::KIND, level, AgentReply.summary_line(summary), payload: payload, actor: "cli")
    end

    private def reply_row(detail : String?, level : String, target : String, pid : Int64,
                          in_reply_to : Int64?) : {String, String}
      level = AgentReply::LEVELS.includes?(level) ? level : "info"
      detail = AgentReply.cap_detail(detail)
      payload = JSON.build do |j|
        j.object do
          j.field "target", target
          j.field "pid", pid
          j.field "detail", detail if detail
          j.field "in_reply_to", in_reply_to if in_reply_to
        end
      end
      {level, payload}
    end

    record ReplyPage, rows : Array(AgentReply), scanned_max : Int64, full : Bool

    def agent_replies_after(since_id : Int64, limit : Int32 = 100) : ReplyPage
      rows = [] of AgentReply
      scanned, full = each_event_of_kind(AgentReply::KIND, since_id, limit) do |row|
        AgentReply.from_row(row).try { |r| rows << r }
      end
      ReplyPage.new(rows, scanned, full)
    end

    # The NEWEST `limit` replies in `(after_id, upto_id]`, oldest first. The away summary lists
    # a page of what landed, and when there are more than a page the ones to show are the
    # latest: an agent's last word on a task supersedes its first.
    def agent_replies_between(after_id : Int64, upto_id : Int64, limit : Int32) : Array(AgentReply)
      rows = [] of AgentReply
      return rows if upto_id <= after_id
      @db.query("SELECT #{EVENT_COLS} FROM events WHERE id > ? AND id <= ? AND kind = ? ORDER BY id DESC LIMIT ?",
        args: [after_id, upto_id, AgentReply::KIND, limit.to_i64] of DB::Any) do |rs|
        rs.each { AgentReply.from_row(read_event(rs)).try { |r| rows << r } }
      end
      rows.reverse!
    end

    # How many replies landed in `(after_id, upto_id]`. The count behind "sent 7 replies while
    # you were away", which has to be the real number even when the note lists only a page.
    def agent_reply_count_between(after_id : Int64, upto_id : Int64) : Int32
      return 0 if upto_id <= after_id
      @db.scalar("SELECT COUNT(*) FROM events WHERE id > ? AND id <= ? AND kind = ?",
        after_id, upto_id, AgentReply::KIND).as(Int64).to_i32
    end

    # The last feed id whose replies a TUI window has shown the operator (#1322): the ring
    # announced them while it was open, and the window then closed or had its ring opened.
    # A reply past it was written while nobody was watching, and the next window to open says
    # so once. In the PROJECT, not settings.json: two projects are two feeds.
    #
    # nil for a project no window has ever recorded one on, which is every project that
    # predates this key — and a project an agent created and replied into before the operator
    # first opened it, which is the case the watermark exists for. The caller reads nil as "the
    # last day" (`first_event_id_since`), so an upgrade does not replay a project's history.
    AGENT_REPLY_SEEN_KEY = "agent_reply_seen"

    # The first feed id written at or after `created_at_us` (unix micros), or nil when none
    # was. Where the away summary starts on a project with no watermark yet: it bounds "while
    # you were away" to a recent window instead of the project's whole history.
    def first_event_id_since(created_at_us : Int64) : Int64?
      @db.scalar("SELECT MIN(id) FROM events WHERE created_at >= ?", created_at_us).as(Int64?)
    end

    def agent_reply_seen : Int64?
      setting(AGENT_REPLY_SEEN_KEY).try(&.to_i64?)
    end

    # Move the watermark to `id`, never back. Two windows on one project close in either
    # order, and the one that opened first holds the lower cursor: a plain overwrite would
    # hand the second window's replies back to the next open as unseen. The comparison is in
    # the statement, so a peer's write that lands between a read and this one cannot undo it.
    def mark_agent_replies_seen(id : Int64) : Bool
      return false if read_only?
      exec_task_ok ->(c : DB::Connection) {
        c.exec("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = " \
               "CASE WHEN CAST(value AS INTEGER) >= CAST(excluded.value AS INTEGER) THEN value ELSE excluded.value END",
          AGENT_REPLY_SEEN_KEY, id.to_s)
        nil
      }
    end

    # One page of the kind-filtered feed. `scanned_max` is the id of the LAST ROW THE SQL PAGE
    # RETURNED, matching or not, and `full` says the page hit its limit — a cursor must advance
    # to `scanned_max` when full (there may be more behind it) and may jump to the feed's
    # high-water mark only when it was not. Advancing only past MATCHING rows is how a courier
    # starves behind fifty messages for someone else (the review's repro).
    record MessagePage, rows : Array(AgentMessage), scanned_max : Int64, full : Bool
    record DeliveryPage, rows : Array(AgentDelivery), scanned_max : Int64, full : Bool

    # Messages after `since_id` (feed cursor), oldest first, addressed to `pid` or to all.
    def agent_messages_after(since_id : Int64, pid : Int64, limit : Int32 = 100) : MessagePage
      rows = [] of AgentMessage
      scanned, full = each_event_of_kind(AgentMessage::KIND, since_id, limit) do |row|
        if (m = AgentMessage.from_row(row)) && m.for?(pid)
          rows << m
        end
      end
      MessagePage.new(rows, scanned, full)
    end

    def agent_deliveries_after(since_id : Int64, limit : Int32 = 100) : DeliveryPage
      rows = [] of AgentDelivery
      scanned, full = each_event_of_kind(AgentDelivery::KIND, since_id, limit) do |row|
        AgentDelivery.from_row(row).try { |d| rows << d }
      end
      DeliveryPage.new(rows, scanned, full)
    end

    # One SQL page of one kind, oldest first. Yields every row the page returned and answers
    # {last scanned id, page was full} — the two facts every cursor over this feed needs, in
    # one place, so the "advance past what was scanned, not past what matched" rule cannot
    # drift between the readers.
    private def each_event_of_kind(kind : String, since_id : Int64, limit : Int32, & : EventRow ->) : {Int64, Bool}
      scanned = since_id
      count = 0
      @db.query("SELECT #{EVENT_COLS} FROM events WHERE id > ? AND kind = ? ORDER BY id ASC LIMIT ?",
        args: [since_id, kind, limit.to_i64] of DB::Any) do |rs|
        rs.each do
          row = read_event(rs)
          scanned = row.id
          count += 1
          yield row
        end
      end
      {scanned, count >= limit}
    end

    # The feed's high-water mark — where a courier or a delivery tail STARTS, so a session that
    # attaches later never replays what was said before it arrived.
    def last_event_id : Int64
      @db.scalar("SELECT COALESCE(MAX(id), 0) FROM events").as(Int64)
    rescue
      0_i64
    end

    # The delivery tail's starting cursor: the feed's end. A delivery is a feed row, so the
    # high-water mark of the feed is the high-water mark of deliveries too; one number, so the
    # TUI's tail and the courier's cursor can never disagree about where "now" is.
    def last_agent_delivery_id : Int64
      last_event_id
    end

    # Which message ids THIS session (`pid`) has already been CARRIED to by a confirmed route
    # (socket or its own poll pickup), for `operator_messages`: only rows that landed (`ok`),
    # only this recipient's (a broadcast carried to another session is still owed to this one),
    # and only the confirmed routes (`AgentDelivery::CARRIED`) — a fire-and-forget channel push
    # never retires the message.
    #
    # `wanted`, when given, is the caller's candidate set (the page it is about to hand over):
    # the scan then collects only those ids and stops as soon as every candidate is accounted
    # for, so the work is bounded by the page rather than by the whole session's delivery tail.
    def delivered_agent_message_ids(since_id : Int64, pid : Int64, wanted : Set(Int64)? = nil) : Set(Int64)
      ids = Set(Int64).new
      return ids if wanted && wanted.empty?
      cursor = since_id
      loop do
        page = agent_deliveries_after(cursor, 500)
        page.rows.each do |d|
          next unless d.ok && d.pid == pid && AgentDelivery::CARRIED.includes?(d.via)
          next if wanted && !wanted.includes?(d.message_id)
          ids << d.message_id
        end
        break if wanted && ids.size >= wanted.size # every candidate accounted for
        break unless page.full
        cursor = page.scanned_max
      end
      ids
    end
  end
end
