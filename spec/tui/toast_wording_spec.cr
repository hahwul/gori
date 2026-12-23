require "../support/unit"

# These checks all read the same status strip. Scan the TUI once and
# report every offending line with the rule it violated.
describe "status-strip wording and glyphs" do
  it "uses consistent delete, typing and error messages" do
    root = File.join(__DIR__, "..", "..", "src", "gori", "tui")
    rules = {
      /(status|toast)\(.*"removed /                  => "use '<noun> deleted: <name>'",
      /(status|toast)\(.*"[a-z ]*delete failed/      => "say what was NOT deleted and why",
      /(status|toast|@toast =)\(?.*"[^"]*\bcannot\b/ => "use can't",
      # New sessions and Repeater arrivals open in READ mode.
      /(status|toast)\(.*"new [^"]*\btype\b/ => "say edit instead of type",
      /status\(.*type to edit/               => "name the key that starts typing",
    }
    emitted = Set(String).new
    offenders = [] of String
    paths = glob_files(root, "**", "*.cr").sort
    paths.each do |path|
      File.open(path) do |file|
        file.each_line.with_index(1) do |line, n|
          if line.includes?("confirm(") && line.matches?(/\\"#\{/)
            offenders << "#{path}:#{n} — use curly quotes in confirm bodies"
          end
          next unless line.includes?("status") || line.includes?("toast")
          rules.each do |pattern, rule|
            offenders << "#{path}:#{n} — #{rule}: #{line.strip}" if line.matches?(pattern)
          end
          # The error glyph belongs to the toast kind, independent of its text.
          next unless line.matches?(/(status\(|@toast =|toast\()/)
          line.scan(/"([a-z]+ error): #\{/) do |m|
            emitted << m[1]
            offenders << "#{path}:#{n} — missing :error" unless line.includes?(", :error)")
          end
        end
      end
    end
    offenders.should be_empty
    emitted.to_a.sort.should eq(["discover error", "fuzzer error", "miner error",
                                 "probe error", "repeater error", "sequencer error"])
    File.read(File.join(root, "runner.cr")).should_not contain("ERROR_PREFIXES")
  end
end
