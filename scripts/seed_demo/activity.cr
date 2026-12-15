# The real producers timestamp each write at commit time. Keep their payloads
# and generated ids, but place the demo rows on History's clock in one batch.
# Only the seeder and its spec require this extension.
class Gori::Store
  def date_demo_events(times : Hash(Int64, Int64)) : Nil
    ok = exec_task_ok ->(conn : DB::Connection) {
      times.each do |id, timestamp|
        conn.exec("UPDATE events SET created_at = ? WHERE id = ?", timestamp, id)
      end
      nil
    }
    raise "could not date demo events" unless ok
  end
end

class DemoActivity
  private PID    = 4120_i64
  private CLIENT = "demo-notes pid #{PID}"
  @times = {} of Int64 => Int64

  def initialize(@store : Gori::Store, @base : Int64)
  end

  private def at(minute : Int32, id : Int64, second = 0) : Int64
    raise "could not write demo event" unless id > 0
    @times[id] = @base + (minute.to_i64 * 60 + second) * 1_000_000
    id
  end

  private def action(minute, tool, second = 0)
    at minute, @store.insert_event("agent", "agent_action", "info", "#{tool} ok",
      payload: tool, actor: "mcp", actor_label: CLIENT), second
  end

  private def notice(minute, level, message, detail = nil)
    at minute, @store.record_script_notice(message, detail, level, "gori run pid 7302", 7302_i64)
  end

  def seed(ids : Hash(Symbol, Int64), evidence : Array(String), sent : Int, matched : Int) : Int32
    # Env.save_project already wrote a config event while building this fresh
    # project. Include setup events in both the timeline and the printed total.
    @store.events_after(0_i64, 500).each_with_index { |row, i| at(0, row.id, i) }
    %w[shop api auth legacy].each_with_index do |host, i|
      at 1, @store.insert_event("config", "scope_add", "info",
        %(scope rule added — include host "#{host}.demo.test"), actor: "tui"), i * 5
    end
    at 2, @store.insert_event("config", "scope_add", "info",
      %(scope rule added — exclude host "cdn.demo.test"), actor: "cli")
    notice 3, "info", "Storefront capture started", "Catalog, cart and order confirmation"
    at 7, @store.insert_event("session", "refresh_ok", "info",
      "Refreshed customer", flow_id: ids[:login])
    at 16, @store.insert_event("bindings", "extract_miss", "warn",
      "#{Gori::Env.spell("request_id", Gori::Env::Namespace::Bind)}: header found nothing (no X-Request-Id header)",
      flow_id: ids[:cart])
    at 22, @store.insert_event("rewriter", "json_value_refused", "warn",
      "rewrite rule \"Order label\" not applied: its value is not one JSON value once its references resolve")
    action 27, "create_issue"
    action 34, "create_issue"
    evidence.each_with_index do |message, i|
      at 44 + i, @store.insert_event("issues", "evidence", "info", message, goto_tab: "issues", actor: "tui")
    end
    notice 55, "success", "Price stream archived", "Saved the storefront price feed for the handoff."
    at 63, @store.insert_event("probe", "scan_complete", "info", "Probe: passive review complete", goto_tab: "probe")
    at 90, @store.insert_event("miner", "job_done", "info", "Miner: stopped on /v1/products",
      goto_tab: "miner", goto_session_id: ids[:miner_headers])
    at 95, @store.insert_event("sequencer", "job_done", "warn", "Sequencer: stopped before reaching the sample goal",
      goto_tab: "sequencer", goto_session_id: ids[:seq_code])
    at 97, @store.insert_event("bindings", "extract_miss", "warn",
      "#{Gori::Env.spell("cart_id", Gori::Env::Namespace::Bind)}: JSON path found nothing (empty response)",
      flow_id: ids[:cors])
    action 104, "create_issue"
    action 105, "set_sitemap_tag"
    notice 121, "error", "Report export timed out", "The archive worker stopped waiting for the daily report."
    notice 126, "success", "Report export complete on retry"
    at 166, @store.insert_event("discover", "job_done", "success", "Discover: 1 endpoint on shop.demo.test",
      goto_tab: "target")
    action 171, "set_sitemap_tag"
    handoff(ids)
    at 178, @store.insert_event("fuzzer", "job_done", "success",
      "Fuzzer: #{sent} sent, #{matched} matched on user id enum", goto_tab: "fuzzer", goto_session_id: ids[:fuzz_users])
    notice 179, "success", "A-1042 · handoff ready in Notes and History", "Open the Order A-1042 note or saved History view."
    @store.date_demo_events(@times)
    @times.size
  end

  # A completed exchange addressed to a fictional client. Keep its receipts
  # linked by event id, so it also reads correctly in the message history.
  private def handoff(ids)
    message = at 173, @store.post_agent_message("Order A-1042 · 결제부터 배송까지", "pid:#{PID}",
      "history", [ids[:checkout], ids[:shipped]])
    at 173, @store.record_agent_delivery(message, Gori::AgentDelivery::VIA_PICKED_UP, CLIENT, true, pid: PID), 4
    action 174, "create_note"
    action 174, "add_link", 12
    action 174, "add_link", 24
    at 175, @store.record_agent_reply("A-1042 · linked the receipt and shipping update",
      "Two Blue Widgets, 3,998 cents total. The order changed from paid to shipped.",
      "success", CLIENT, PID, message)
    notice 176, "warn", "A-1042 · tracking feed delayed", "The carrier has not published a delivery estimate yet."
    action 177, "update_note", 8
    at 177, @store.record_agent_reply("A-1042 · tracking restored, delivery in two days",
      "The retry succeeded after 60 seconds. Both tracking responses are linked in Notes.",
      "success", CLIENT, PID, message), 30
  end
end
