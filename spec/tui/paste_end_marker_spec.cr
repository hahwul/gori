# Drives termisu's reader over a pipe fd, which the Windows reader does not read (it reads the
# console, `termisu/windows.cr`); the pins below run on every POSIX job.
{% skip_file if flag?(:win32) %}

require "../support/unit"
require "yaml"
require "../../src/gori/tui/paste_end_marker_patch"

# Use the same nonblocking reader as Event::Source::Input. A partial probe
# can yield nil for several polls before it completes or times out.
# Write the optional second chunk after the parser's own marker window.
PASTE_END_WINDOW = Termisu::Input::Parser::PASTE_END_TIMEOUT_MS.milliseconds + 200.milliseconds

private def paste_keys(bytes : Bytes, count : Int32, later : Bytes? = nil) : Array(Termisu::Input::Key?)
  fds = uninitialized Int32[2]
  raise "pipe failed" if LibC.pipe(fds) != 0
  read_fd, write_fd = fds[0], fds[1]
  keys = [] of Termisu::Input::Key?
  reader = nil.as(Termisu::Reader?)
  begin
    write_all(write_fd, bytes)
    reader = Termisu::Reader.new(read_fd)
    parser = Termisu::Input::Parser.new(reader)
    started = Time.instant
    wrote_later = later.nil?
    deadline = started + PASTE_END_WINDOW + 5.seconds
    while keys.size < count && Time.instant < deadline
      if ev = parser.poll_ready_event
        keys << (ev.is_a?(Termisu::Event::Key) ? ev.key : nil)
      else
        if !wrote_later && Time.instant - started > PASTE_END_WINDOW
          write_all(write_fd, later.not_nil!)
          wrote_later = true
        end
        sleep 1.millisecond
      end
    end
  ensure
    reader.try(&.close)
    LibC.close(read_fd)
    LibC.close(write_fd)
  end
  keys
end

# A short write would otherwise present as an opaque poll timeout rather than a named failure.
private def write_all(fd : Int32, bytes : Bytes) : Nil
  written = LibC.write(fd, bytes, bytes.size)
  raise "short write: #{written} of #{bytes.size}" unless written == bytes.size
end

# Termisu::VERSION comes from shard.yml, which still says 0.7.1 in v0.9.0.
# Check the resolved source and tag before relying on private parser state.
describe "the termisu pin the carried paste patch is written against" do
  it "requires reviewing paste_end_marker_patch.cr when termisu changes" do
    lock = YAML.parse(File.read(File.join(__DIR__, "..", "..", "shard.lock")))
    termisu = lock["shards"]["termisu"]
    termisu["git"].as_s.should eq("https://github.com/omarluq/termisu.git")
    termisu["version"].as_s.should eq("0.9.0")
  end
end

describe "the carried paste patch's overrides" do
  it "still match the signatures termisu defines" do
    upstream = File.read(File.join(__DIR__, "..", "..", "lib", "termisu",
      "src", "termisu", "input", "parser.cr"))
    patch = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui",
      "paste_end_marker_patch.cr"))

    {/private def parse_paste_escape[^\n]*/}.each do |signature|
      found = upstream[signature]?
      found.should_not be_nil
      patch[signature]?.should eq(found)
    end
  end

  # The override this bump retired. It must stay retired: re-adding a frozen copy of a method
  # upstream now gets right is the "keeps applying when it should not" failure by hand.
  it "no longer freezes read_paste_end_tail" do
    patch = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui",
      "paste_end_marker_patch.cr"))

    patch.should_not contain("def read_paste_end_tail")
  end
end

describe "bracketed paste end marker (termisu, as the input source drives it)" do
  it "delivers the next real key immediately after PasteEnd" do
    keys = paste_keys("\e[200~hi\e[201~x".to_slice, 5)

    keys.should eq([
      Termisu::Input::Key::PasteStart,
      Termisu::Input::Key::LowerH,
      Termisu::Input::Key::LowerI,
      Termisu::Input::Key::PasteEnd,
      Termisu::Input::Key::LowerX,
    ])
  end

  # The paste an operator actually makes: a request with CRLF line breaks. Asserts the WHOLE
  # stream, because the failure's tell was not a missing event but five EXTRA ones — `[`, `2`,
  # `0`, `1`, `~` spilling in as text behind an Escape that should have been the marker, which
  # is what ended up inside the pasted request.
  it "closes a multi-line paste without leaking the marker as text" do
    keys = paste_keys("\e[200~a\r\nb\e[201~".to_slice, 6)

    keys.should eq([
      Termisu::Input::Key::PasteStart,
      Termisu::Input::Key::LowerA,
      Termisu::Input::Key::Enter, # CR
      Termisu::Input::Key::Enter, # LF — PasteNewline collapses the pair, not the parser
      Termisu::Input::Key::LowerB,
      Termisu::Input::Key::PasteEnd,
    ])
  end

  # Exercise both kinds of truncation over independent pipes during the same
  # real timeout window. Neither parser may consume part of the next paste.
  it "recognises the next paste after truncation with or without a partial end marker" do
    later = "\e[200~b\e[201~".to_slice
    result = Channel(Array(Termisu::Input::Key?) | Exception).new(1)
    spawn do
      result.send(paste_keys("\e[200~a\e[20".to_slice, 6, later: later))
    rescue ex
      result.send(ex)
    end
    plain = paste_keys("\e[200~a".to_slice, 5, later: later)
    escaped = receive_within(result)
    raise escaped if escaped.is_a?(Exception)

    # A pending ESC closes the first paste. Replaying it would consume the
    # next start marker. Without an ESC there is no end marker to deliver.
    first = [Termisu::Input::Key::PasteStart, Termisu::Input::Key::LowerA]
    second = [Termisu::Input::Key::PasteStart, Termisu::Input::Key::LowerB, Termisu::Input::Key::PasteEnd]
    escaped.should eq(first + [Termisu::Input::Key::PasteEnd] + second)
    plain.should eq(first + second)
  end

  # Pasted content that merely LOOKS like the marker at first must still be delivered whole,
  # and the paste must still close. This is the path the patch leaves untouched (a full tail
  # that does not match is pushed back byte for byte), so it pins that the override did not
  # trade one behaviour for the other.
  it "delivers an escape sequence inside a paste as its literal bytes" do
    keys = paste_keys("\e[200~\e[A\e[201~".to_slice, 5)

    keys.should eq([
      Termisu::Input::Key::PasteStart,
      Termisu::Input::Key::Escape,
      Termisu::Input::Key::LeftBracket,
      Termisu::Input::Key::UpperA,
      Termisu::Input::Key::PasteEnd,
    ])
  end
end
