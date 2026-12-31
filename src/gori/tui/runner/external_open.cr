require "../../external_open"

# "Open response in browser" — the two ExecContext verbs (History's stored flow, the
# Repeater's live result) plus the one spawn they share. Reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
#
# The module under `src/gori/external_open.cr` is pure: it decodes, names, writes and prunes.
# Everything that touches a PROCESS is here, which is the split `run_external_editor` already
# draws. Desktop dispatchers can wait for a viewer's entire lifetime, so only
# the worker fiber waits for exit. The terminal stays with the TUI.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  def open_response_external : Nil
    # `history_target_flow_id`, NOT the list cursor: `detail.open-browser` is a
    # HistoryDetail-scope verb, and live capture advances the cursor (`@selected = 0` on a new
    # flow) while the detail overlay stays pinned to its own. Reading the cursor here would
    # open the response of whatever just arrived instead of the one on screen — the exact
    # hazard that resolver exists for, and what every sibling detail verb goes through.
    id = history_target_flow_id
    return status("open in browser: select a flow first") unless id
    detail = @session.store.get_flow(id)
    return status("open in browser: flow ##{id} is no longer in History") unless detail
    # The head goes in as well as the body: it carries the `Content-Type` the suffix comes
    # from AND the `Content-Encoding` the body has to be inflated against.
    #
    # `response_body_truncated?` goes in too. The capture cap defaults to 2 MiB, so a stored
    # body over that size is a PREFIX, and every other surface says so (`gori history` prints
    # `[response body truncated]`, the MCP serializer and the HAR export both carry the flag).
    # Without it this verb opened the prefix and reported it as the document.
    preview("flow-#{id}", detail.response_head, detail.response_body, detail.response_body_truncated?,
      live: HistoryView.open_stream?(detail.row))
  end

  def repeater_open_response_external : Nil
    v = repeater_controller.current_view
    return status("open in browser: no repeater tab open") unless v
    wire = v.response_wire
    unless wire && wire[1].try { |bytes| !bytes.empty? }
      return missing_repeater_preview(v, !wire.nil?)
    end
    head, body, incomplete = wire
    # Named by the SUB-TAB index rather than a store id: a hand-authored tab has no row, and
    # the index is what the operator sees on the chip they invoked this from.
    # LiveBody marks every snapshot incomplete until the stream ends.
    # The decoder and file size limit can still independently flag a cut.
    live = v.showing_live_response?
    preview("repeater-#{repeater_controller.current_idx + 1}", head, body, incomplete && !live, live: live)
  end

  private def missing_repeater_preview(view : RepeaterView, has_head : Bool) : Nil
    return status("open in browser: waiting for the first stream data") if view.showing_live_response?
    return status("open in browser: waiting for a response") if view.inflight?
    if view.result_stopped?
      return status(has_head ? "open in browser: stopped before the body arrived" : "open in browser: stopped before a response arrived")
    end
    if error = view.sent_result.try(&.error)
      missing = has_head ? "no response body" : "no response"
      return status("open in browser: #{missing} — #{ActivityView.act_one_line(error)}", :error)
    end
    return status("open in browser: no response body to open") if has_head
    return status("open in browser: no response received") if view.answered?
    status("open in browser: send the request first — there is no response yet")
  end

  # Write the preview and hand it to the desktop. Every refusal is a status line, never a
  # raise: this is a convenience verb and a missing `xdg-open` must not end the session.
  private def preview(stem : String, head : Bytes?, body : Bytes?, body_truncated : Bool = false, *, live : Bool = false) : Nil
    result = begin
      ExternalOpen.write(stem, head, body, body_truncated)
    rescue ex : Gori::Error
      return status("open in browser: #{ex.message}")
    end

    dispatch_preview(result, ExternalOpen.opener(result.path), live: live)
  end

  private def dispatch_preview(result : ExternalOpen::Result, cmd : {String, Array(String)}?, *, live : Bool = false) : Nil
    # The file exists even if dispatch fails. Keep the same warnings for
    # someone following the fallback path to open it by hand.
    warning = preview_warning(result, live)
    unless cmd
      return status("#{warning}wrote #{result.path} — no desktop opener on this platform, open it yourself", :error)
    end
    program, args = cmd
    begin
      # Keep terminal-based fallbacks off the TUI's stdin and alt-screen.
      process = Process.new(ProgramPath.to_run(program), args,
        input: Process::Redirect::Close,
        output: Process::Redirect::Close,
        error: Process::Redirect::Close)
    rescue File::NotFoundError
      return status("#{warning}open in browser: #{program} is not installed — the file is at #{result.path}", :error)
    rescue ex
      return status("#{warning}open in browser: #{program} failed: #{ex.message} — the file is at #{result.path}", :error)
    end

    Runner.watch_opener(process, program, result.path, @browser_errors, warning)
    message = "#{warning}opening #{File.basename(result.path)} · #{result.media || "unknown type"} · #{Fmt.size(result.bytes.to_i64)}"
    unless warning.empty?
      @notifications.push(:warn, message, source: "browser")
    end
    status(message)
  end

  def self.watch_opener(process : Process, program : String, path : String, errors : Channel(BrowserError), warning : String) : Nil
    spawn(name: "gori-preview-exit") do
      failure = begin
        st = process.wait
        # explorer.exe can return 1 after a successful dispatch.
        unless st.success? || {{ flag?(:win32) }}
          code = st.exit_code?.try { |c| "exit #{c}" } || st.exit_reason.to_s.downcase
          "#{program} failed (#{code})"
        end
      rescue ex
        "#{program} failed: #{ex.message}"
      end
      if failure
        errors.send(BrowserError.new("#{warning}open in browser: #{failure}", path))
      end
    rescue Channel::ClosedError
      # This project's window has closed.
    end
  end

  # Warnings come first because the status bar clips whole trailing fields.
  private def preview_warning(result : ExternalOpen::Result, live : Bool) : String
    String.build do |io|
      io << "scripts may run · " if ExternalOpen.executes?(result)
      io << "live stream snapshot · " if live
      io << "truncated · " if result.truncated
    end
  end
end
