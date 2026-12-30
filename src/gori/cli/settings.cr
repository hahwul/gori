require "../external_editor"
require "../proxy/tls/fingerprint"
require "../proxy/upstream"
require "../tty_path"

# `gori settings` — inspect, export and import the settings file. Reopens Gori::CLI;
# the argv dispatch that reaches these lives in cli.cr. Export refuses to write over the
# live settings file, and import is section-scoped.
module Gori::CLI
  private def self.settings_edit_requested?(args : Array(String)) : Bool
    edit = false
    parser = option_parser("gori settings") do |p|
      p.banner = SETTINGS_USAGE
      p.on("--edit", "Open the settings file in your editor (Settings: Editor / $VISUAL / $EDITOR / vi)") { edit = true }
    end
    reject_stray_args!("", parser, args)
    edit
  end

  private def self.run_settings(args : Array(String)) : Nil
    return if dispatch_settings_verb(args)
    if unknown_settings_verb?(args)
      STDERR.puts "unknown settings subcommand: #{args[0]}"
      STDERR.puts SETTINGS_USAGE
      exit 1
    end

    edit = settings_edit_requested?(args)

    Paths.ensure_dirs
    Settings.load # pick up the persisted editor pref + existing values
    path = Settings.path
    # Lazily materialize with current defaults. `save` REPORTS failure rather than raising (a
    # failed write must not crash the TUI), and discarding that here printed a path to a file
    # that is not there and exited 0 — then `--edit` opened an editor on it, so the operator
    # typed a config into a location gori had already found unwritable and learned about it
    # from `:wq`. Not fatal: the path itself is still the honest answer to `gori settings`,
    # and $EDITOR may yet be able to write where gori's temp+rename could not.
    unless File.exists?(path) || Settings.save
      STDERR.puts "gori settings: could not create #{path} (check the directory's permissions" \
                  " and free space) — the path below is where it would go"
    end

    unless edit
      puts path
      return
    end

    # --edit spawns $EDITOR/vi with inherited stdio. A terminal editor reading from a
    # non-tty stdin (pipe/redirect/CI/background job) hangs waiting for input it can
    # never get, so require an interactive stdin. Guard on STDIN only: a GUI editor
    # (`code -w`, `subl -w`) needs no tty, and stdout may legitimately be redirected,
    # so don't over-restrict those — point at the non-interactive path otherwise.
    unless STDIN.tty?
      abort "gori settings --edit: stdin is not an interactive terminal; run 'gori settings' to print the path, then edit it directly"
    end

    cmd = Settings.editor_command
    # Checked here rather than left to the next launch: a dropped comma otherwise surfaces as
    # "using defaults" on the picker, after the bind and pass-through list already reverted.
    loop do
      run_settings_editor(cmd, path)
      problem = settings_edit_problem(path) || break
      STDERR.puts "gori settings: #{path} will not load: #{problem}"
      STDERR.print "Reopen the editor? [Y/n] "
      STDERR.flush
      answer = (STDIN.gets || "n").strip.downcase
      next if answer.empty? || answer.starts_with?('y')
      abort "gori settings: left as is — gori runs on its defaults until the file is fixed"
    end
    # No `Settings.load` after the edit. A second load in this process applies only the keys
    # the file still has, so a section the operator just deleted survives in memory from the
    # first load — and the env-syntax adoption then SAVES it back over their edit (a removed
    # `env` section returned, with its secrets, re-spelled). The next real start reads it.
  end

  private def self.run_settings_editor(cmd : Array(String), path : String) : Nil
    status =
      begin
        ExternalEditor.run(cmd[0], cmd[1..] + [path])
      rescue ex : ExternalEditor::PendingEdit
        abort "gori settings --edit: #{ex.message}"
      rescue File::NotFoundError
        # Process.run RAISES when the program isn't on PATH, and CLI.run's rescue catches only
        # Gori::Error — so a stale $EDITOR, or an `"editor": {"command": …}` naming something
        # this box doesn't have, printed a Crystal backtrace at the user. ExternalEditor (the
        # TUI's ^E path) has always handled this properly; match its wording.
        abort "gori settings --edit: editor not found: #{cmd[0]}\n" \
              "Set one with 'Settings: Editor' in the TUI, or via $VISUAL / $EDITOR."
      rescue ex
        abort "gori settings --edit: could not run the editor (#{cmd.join(' ')}): #{ex.message}"
      end
    abort "gori settings: editor (#{cmd.join(' ')}) failed (#{Gori::Update.exit_reason(status)})" unless status.success?
  end

  # Why the edited file will not load as settings, or nil when it will. Only the shape gori
  # needs to start reading (a JSON object); what a section holds is `Settings.load`'s to judge.
  # A deleted file is fine: the next start begins from defaults, as on a first run.
  def self.settings_edit_problem(path : String) : String?
    return nil unless File.exists?(path)
    JSON.parse(Settings.read_text(path)).as_h? ? nil : "the top level must be a JSON object ({ … })"
  rescue ex : JSON::ParseException
    "not valid JSON (#{ex.message})"
  rescue ex : IO::Error | File::Error
    "could not read it back (#{ex.message})"
  end

  # Run the named sub-verb, if `args` opens with one. Split out of `run_settings` so that
  # command's own flag parsing is not a `case` with a tail hanging off it, and so adding a verb
  # does not push a method that also does the parsing further over its branch budget.
  private def self.dispatch_settings_verb(args : Array(String)) : Bool
    case args[0]?
    when "export"          then run_settings_export(args[1..])
    when "import"          then run_settings_import(args[1..])
    when "sections"        then run_settings_sections(args[1..])
    when "env-syntax"      then run_settings_env_syntax(args[1..])
    when "user-agents"     then run_settings_user_agents(args[1..])
    when "tls-fingerprint" then run_settings_tls_fingerprint(args[1..])
    else                        return false
    end
    true
  end

  # `gori settings sections` — the top-level keys export/import operate on.
  #
  # Lists Settings::SECTION_KEYS (every section gori knows), not `document_keys` (the ones
  # this install happens to have a value for). Listing the latter meant a fresh config
  # advertised 6 of 28 sections, and the ones it hid were exactly the ones export then
  # rejected as "unknown" — so the message pointing here for "the list" pointed at a list that
  # did not contain the name. The "not set" annotation keeps the information that was
  # genuinely useful about the old output.
  private def self.run_settings_sections(args : Array(String)) : Nil
    parser = option_parser("gori settings sections") do |p|
      p.banner = "Usage: gori settings sections"
    end
    reject_stray_args!("sections", parser, args)

    print settings_section_list(Settings.load_document_keys)
  end

  # A row has two possible labels. Derive both from the section lists
  # so that the CLI follows changes to the export and import warnings.
  {% begin %}
  private SECTION_ROWS = StaticArray[
    {% for key in Settings::SECTION_KEYS %}
      {% notes = [] of String %}
      {% if Settings::SECRET_SECTIONS.includes?(key) %}
        {% notes << "holds secrets — excluded unless named" %}
      {% end %}
      {% if Settings::COMMAND_SECTIONS.includes?(key) %}
        {% notes << "can carry commands" %}
      {% end %}
      {% if key == "upstream_rules" %}
        {% notes << "gated on import (password_env)" %}
      {% end %}
      {% active = notes.empty? ? key : key + "  (" + notes.join("; ") + ")" %}
      {% notes << "not set — at its default" %}
      { {{ key }}, {{ active + "\n" }}, {{ key + "  (" + notes.join("; ") + ")\n" }} },
    {% end %}
  ]
  {% end %}

  private def self.settings_section_list(present : Array(String)) : String
    # Serialization usually follows the display order. A section out of
    # order (e.g. user_agents) must still be found by name.
    i = 0
    rows = SECTION_ROWS.map do |key, active, missing|
      if i == present.size
        missing
      elsif present[i] == key
        i += 1
        active
      else
        present.includes?(key) ? active : missing
      end
    end
    String.build(rows.sum(&.bytesize)) { |io| rows.each { |row| io << row } }
  end

  # `gori settings export` — write a shareable profile to stdout (or -o FILE).
  private def self.run_settings_export(args : Array(String)) : Nil
    sections = nil.as(Array(String)?)
    out = nil.as(String?)
    parser = option_parser("gori settings export") do |p|
      p.banner = "Usage: gori settings export [--sections a,b] [-o FILE]"
      p.on("--sections=LIST", "Comma-separated top-level sections (default: all but #{Settings::SECRET_SECTIONS.join('/')})") { |v| sections = split_sections("export", v) }
      p.on("-o FILE", "--out=FILE", "Write here instead of stdout") { |v| out = v }
    end
    reject_stray_args!("export", parser, args)

    Settings.load
    abort_on_degraded_settings!("export")
    # Before the note below and before the document is built: a refusal should not arrive
    # underneath a line about what the export was going to contain.
    out.try { |target| refuse_export_over_settings!(target) }
    if list = sections
      # Names were already validated against SECTION_KEYS in split_sections. What is left is
      # informational: a KNOWN section this install never touched is omitted by `serialize`,
      # so it is simply absent from the profile — correct (there is no value to carry), but
      # silently handing back `{}` for `--sections scan_rules` reads as a bug. Say it, on
      # STDERR so a piped profile stays clean, and keep exit 0: nothing went wrong.
      at_default = list - Settings.document_keys
      STDERR.puts "note: at their default, nothing to export: #{at_default.join(", ")}" unless at_default.empty?
    end
    doc = Settings.export_document(sections)
    if path = out
      write_export(path, doc, Settings.exported_secret_sections(sections))
    else
      puts doc
    end
    # LAST, and after the write. This is the sentence about what the file the operator just
    # made will DO on someone else's machine, so it must not arrive above a `cannot write`
    # abort for a file that does not exist — the same ordering the -o refusal above keeps.
    report_exported_commands(doc)
  end

  # What this profile will RUN on the machine that imports it (#842).
  #
  # Nothing is dropped to earn this line — see `Settings.command_rules` for why reporting beats
  # excluding — so the export's whole job here is to say what it wrote. On STDERR, so a piped
  # profile stays clean; exit stays 0, because nothing went wrong.
  #
  # Counts what the FILE carries, disabled rules included. `PeerNotices` counts only ENABLED
  # ones and is right to: it is announcing what a running proxy is forking right now. An export
  # is not that — a disabled rule is in the bytes either way, and `enabled` is one keystroke on
  # the far side. The import end lists them individually and marks the inert ones.
  private def self.report_exported_commands(doc : String) : Nil
    found = Settings.command_entries(JSON.parse(doc))
    STDERR.puts "note: #{exported_commands_note(found)}" unless found.empty?
  end

  # Pure, so the wording is spec-callable. "with their own privileges", not `PeerNotices`'
  # "with your privileges": the profile is leaving this machine, and whose privileges are at
  # stake is the one thing that differs between the two ends of it.
  private def self.exported_commands_note(found : Array(Settings::CommandEntry)) : String
    "#{run_a_command(found)} (#{command_breakdown(found)}) — " \
    "whoever imports it #{found.all?(&.runs?) ? "runs" : "uses"} #{found.size == 1 ? "it" : "them"} with their own privileges"
  end

  # "N entries in this profile run(s)", the one clause every surface here opens with. Spelled
  # once so a reword does not have to be made in three places and kept in step by three
  # separate assertions. "entries", not "rules": two of the five shapes are scalar settings
  # (`statusline.command`, `editor.command`), not rows in a rule table.
  private def self.run_a_command(found : Array(Settings::CommandEntry)) : String
    one = found.size == 1
    "#{found.size} #{one ? "entry" : "entries"} in this profile #{uses_what(found)}"
  end

  # The verb and its object. A profile whose gated entries all run a command says exactly that;
  # one carrying a `Settings::LOCAL_READ_KINDS` entry (a `password_env`, a `body_file` stub)
  # names the wider set, since "runs a local command" would misdescribe the row it heads.
  private def self.uses_what(found : Array(Settings::CommandEntry)) : String
    one = found.size == 1
    return "#{one ? "runs" : "run"} a local command" if found.all?(&.runs?)
    "#{one ? "uses" : "use"} a local command, file or environment variable"
  end

  # "2 rewriter pipe, 1 statusline sh -c". Grouped by {section, kind} and therefore emitted in
  # COMMAND_SECTIONS order, since that is the order `command_entries` collects in.
  private def self.command_breakdown(found : Array(Settings::CommandEntry)) : String
    found.group_by { |e| {e.section, e.kind} }
      .map { |(section, kind), group| "#{group.size} #{section} #{kind}" }
      .join(", ")
  end

  # `-o` aimed at the LIVE settings file is data loss wearing an export's clothes, so refuse
  # it outright.
  #
  # A profile is deliberately NOT a snapshot: `export_document` omits every section sitting at
  # its factory default, and omits SECRET_SECTIONS entirely unless they were named. Writing
  # that back over settings.json therefore DELETES the sections it left out — `env` and its
  # token VALUES, the decoder chains — in place, prints "wrote <path>", and exits 0. Nothing
  # recovers it either: `write_export` is a plain truncate-and-write, not the atomic
  # temp+rename 3-way merge every other writer of this file goes through, so there is no
  # `.corrupt` copy and no concurrent-instance merge to put the section back.
  #
  # `-o "$GORI_CONFIG"` is an easy thing to type when the point of the export is to move a
  # config, and the failure is invisible until the next run comes up without the token.
  private def self.refuse_export_over_settings!(target : String) : Nil
    return unless same_file?(target, Settings.path)
    omitted = Settings::SECRET_SECTIONS.join(" and ")
    abort "gori settings export: -o #{target} is your live settings file (#{Settings.path}).\n" \
          "An export omits every section at its factory default — and #{omitted} unless " \
          "--sections names them — so writing it back would DELETE those sections, not " \
          "update them. Export to a different path."
  end

  # Whether two paths name the same file, with `..`, a relative path and a symlink all
  # resolved — `-o ./settings.json` from inside GORI_HOME, and an `-o` through a symlinked
  # config directory, are the same overwrite as spelling the path out in full.
  #
  # `File.realpath` raises on a path that does not exist yet, which is the ORDINARY case for
  # an export target — so fall back to resolving the parent directory (that does exist) and
  # keeping the basename. A path whose parent is missing too resolves to itself: it cannot
  # collide with a settings file that loaded, and the write is about to fail on its own terms.
  private def self.same_file?(a : String, b : String) : Bool
    canonical_path(a) == canonical_path(b)
  end

  private def self.canonical_path(p : String) : String
    abs = File.expand_path(p)
    begin
      File.realpath(abs)
    rescue
      dir = File.dirname(abs)
      resolved = begin
        File.realpath(dir)
      rescue
        dir
      end
      File.join(resolved, File.basename(abs))
    end
  end

  # Write the profile, 0600 the moment it actually carries a secret.
  #
  # Naming `env`/`decoder` in --sections IS the consent to export them (that is the whole
  # point of the SECRET_SECTIONS default), but consenting to export a credential is not
  # consenting to leave it world-readable in a shared checkout or on a multi-user box. The
  # mode is set at CREATE time, not by a chmod after `File.write`, so the bytes are never on
  # disk at 0644 even briefly. The explicit chmod additionally tightens a file that already
  # existed at a looser mode — `File.open`'s perm applies only to a file it creates.
  #
  # Best-effort on a filesystem that cannot represent the mode (a mounted share): an export
  # the operator asked for must not fail over it, but they ARE told, because the file is
  # then genuinely unprotected and that is not ours to hide.
  private def self.write_export(path : String, doc : String, secrets : Array(String)) : Nil
    perm = File::Permissions.new(secrets.empty? ? 0o644 : 0o600)
    begin
      File.open(path, "w", perm: perm) do |f|
        # Best-effort, exactly like Settings.write_private, and exactly what the paragraph
        # above promises: a raising chmod aborted the whole export — AFTER `File.open` had
        # already truncated the target — so the filesystem this was written to tolerate turned
        # a working export into a destroyed file. Swallowing it hides nothing: the mode is
        # read back below, and the WARNING branch there is what tells the operator the file is
        # unprotected.
        (File.chmod(path, perm) rescue nil) unless secrets.empty?
        f.print(doc)
      end
    rescue ex
      abort "gori settings export: cannot write #{path}: #{ex.message}"
    end
    return STDERR.puts "wrote #{path}" if secrets.empty?
    carried = secrets.join(", ")
    mode = begin
      File.info(path).permissions.value & 0o777
    rescue
      -1
    end
    if mode == 0o600
      STDERR.puts "wrote #{path} (0600 — it carries #{carried})"
    else
      STDERR.puts "wrote #{path} — WARNING: it carries #{carried} and this filesystem " \
                  "would not take 0600; protect it yourself"
    end
  end

  # `gori settings import` — apply a profile's sections to this config.
  private def self.run_settings_import(args : Array(String)) : Nil
    sections = nil.as(Array(String)?)
    dry = false
    diff = false
    allow_commands = false
    parser = option_parser("gori settings import") do |p|
      p.banner = "Usage: gori settings import FILE [--sections a,b] [--dry-run [--diff]] [--allow-commands]"
      p.on("--sections=LIST", "Comma-separated top-level sections to apply (default: every section in FILE)") { |v| sections = split_sections("import", v) }
      p.on("--dry-run", "Print which sections would be applied, then exit without writing") { dry = true }
      p.on("--diff", "With --dry-run, show changed fields and list counts without exposing private values") { diff = true }
      p.on("--allow-commands", "Apply rules that run an external command, serve a local file or send a stored value to a host it names (required when the profile carries one)") { allow_commands = true }
    end
    # Same leftovers as every other verb, read as FILENAMES instead of refused — `--` carries
    # its POSIX meaning here. See `stray_args` for both halves of what dropping its run cost.
    rest = stray_args(parser, args)

    abort "gori settings import: --diff requires --dry-run" if diff && !dry
    file = rest[0]?
    abort "gori settings import: needs a file\n#{parser}" unless file
    # One profile per run. Taking rest[0] and dropping the rest turned a typo — a missing
    # `--sections`, a glob that matched two files — into a half-done import reported as a
    # full success.
    abort "gori settings import: one file at a time (got #{rest.size}: #{rest.join(", ")})" if rest.size > 1
    raw = begin
      Settings.read_text(file)
    rescue ex
      abort "gori settings import: cannot read #{file}: #{ex.message}"
    end
    # Reject a non-object before touching anything: apply_sections is tolerant by design and
    # would silently no-op on a JSON array or scalar, which reads as "imported, nothing
    # happened" rather than "this is not a settings document".
    # Parsed ONCE and carried down to `command_entries` below — this is the same document the
    # shape check needs, and re-reading the file's JSON per consumer is a parse of every rule
    # table the profile holds, per consumer.
    root = begin
      JSON.parse(raw)
    rescue
      abort "gori settings import: #{file} is not valid JSON"
    end
    abort "gori settings import: #{file} is not a settings document (expected a JSON object)" unless root.as_h?

    return run_settings_diff(root, sections, allow_commands) if diff
    Settings.load(read_only: dry)
    # Settings gori could not load leave EVERY section at its factory default and the 3-way
    # merge without a base, so the `save` inside import_document writes those defaults over
    # the operator's real file — theme, env token values, hostname overrides, upstream rules,
    # the TLS pass-through list — while the summary names only the section they asked for.
    # `load_root` promises the fallback lasts "for this run"; an import is the surface that
    # would make it permanent. `--dry-run` writes nothing, so it may proceed — but the
    # comparison it prints is against defaults, and saying so is the whole point of the note.
    if dry
      STDERR.puts "note: the comparison below is against DEFAULTS, not your real settings" if Settings.load_degraded?
    else
      abort_on_degraded_settings!("import")
    end

    applicable, changed, unknown = Settings.import_preview(raw, sections)
    STDERR.puts "warning: unrecognised section(s) ignored: #{unknown.map { |k| printable(k) }.join(", ")}" unless unknown.empty?
    report_env_syntax_change(root, applicable)
    report_env_prefix_change(root, applicable)
    Settings.import_exposures(root, applicable).each { |what| STDERR.puts "note: this profile #{printable(what)}" }

    # Over the sections that would ACTUALLY be applied, not over the file: `--sections network`
    # against a profile whose `rewriter` block happens to carry a hook arms nothing, so it must
    # neither report a rule nor be refused over one. `applicable` is exactly that set — the
    # same list the summary below counts.
    commands = Settings.command_entries(root, applicable)

    if dry
      # The real run refuses this before writing; a plan that lists the section would be a lie.
      if err = Settings.upstream_import_error(root, applicable)
        abort "gori settings import: #{Settings.upstream_import_refusal(err)}"
      end
      if applicable.empty?
        puts "nothing to apply — #{file} carries none of the selected sections"
      elsif changed.empty?
        # Only say "already match" when something really was compared. With no applicable
        # section this line claimed a match that was never tested.
        puts "no changes — the #{applicable.size} selected section(s) already match #{Settings.path}"
      else
        # This list is EXACTLY what a real run reports as imported, so the two commands agree
        # on the count; the `(unchanged)` marks carry what printing only the differing subset
        # used to convey. "apply", not "replace": apply_sections merges the object-of-scalars
        # sections key by key, and `changed` is an over-approximation of what differs (see
        # Settings.import_preview) — a marked section may prove a no-op, an unmarked one is
        # guaranteed to be.
        puts "would apply #{applicable.size} section(s) to #{Settings.path}:"
        applicable.each { |k| puts changed.includes?(k) ? "  #{k}" : "  #{k}  (unchanged)" }
      end
      report_import_commands(commands, dry: true, allowed: allow_commands)
      return
    end

    # BEFORE the write, and before the refusal that may follow it — a summary the operator
    # reads after the rules are already on disk is not a summary, it is a receipt.
    report_import_commands(commands, dry: false, allowed: allow_commands)
    refuse_unacknowledged_commands!(commands, allowed: allow_commands)

    # import_document drops unrecognised keys itself and raises if the write fails, so what it
    # returns IS what was handed to the settings. Subtracting `unknown` from it here was the
    # second half of the miscount: with a valid section wrongly classed unknown, the summary
    # read "imported 0 section(s)" over a write that had just happened.
    applied = Settings.import_document(raw, sections)
    puts "imported #{applied.size} section(s) into #{Settings.path}#{applied.empty? ? "" : ": #{applied.join(", ")}"}"
  end

  # The regular dry run deliberately lists command lines and destinations. Keep the
  # warnings here, but never echo arbitrary profile text, including rejected values.
  private def self.run_settings_diff(root : JSON::Any, only : Array(String)?, allowed : Bool,
                                     output : IO = STDOUT, warnings : IO = STDERR) : Nil
    warning_io = Settings.warning_io
    begin
      Settings.warning_io = nil
      Settings.load(read_only: true)
      if Settings.load_degraded?
        warnings.puts "note: the comparison below is against DEFAULTS, not your real settings"
      elsif Settings.load_warning
        warnings.puts "warning: some local settings could not be read. Run --dry-run without --diff for details."
      end
      diff = Settings.import_diff(root, only, Tui::Theme::BUILTIN_THEMES.keys)
      changes = diff.changes
      warnings.puts "warning: some profile values were ignored or reset" if diff.warning
      report_diff_warnings(warnings, root, changes.keys, only, allowed)
      return output.puts "nothing to apply — no selected sections in the profile" if changes.empty?
      output.puts "would apply #{changes.size} section(s). Other fields keep their current values."
      changes.each do |section, lines|
        output.puts "  #{section}  (unchanged)" if lines.empty?
        lines.each { |line| output.puts "  #{line}" }
      end
    ensure
      Settings.warning_io = warning_io
    end
  rescue Error
    abort "gori settings import: cannot apply the profile. Run --dry-run without --diff for details."
  end

  private def self.report_diff_warnings(warnings, root, applicable, only, allowed) : Nil
    if only.nil? && root.as_h.size > applicable.size
      warnings.puts "warning: #{root.as_h.size - applicable.size} unrecognised section(s) ignored"
    end
    if applicable.includes?("env") && (env = root["env"].as_h?)
      if env.has_key?("syntax") || env.has_key?("prefix")
        warnings.puts "note: this install keeps its token grammar and prefix"
      end
    end
    unless Settings.import_exposures(root, applicable).empty?
      warnings.puts "warning: this profile changes network exposure or trust. Review --dry-run without --diff."
    end
    commands = Settings.command_entries(root, applicable)
    return if commands.empty?
    warnings.puts "#{run_a_command(commands)} with your privileges. Review --dry-run without --diff."
    warnings.puts command_report_footer(commands.size, dry: true, allowed: allowed)
  end

  # A profile carrying `env.syntax` is IGNORED on that one key (`Settings.import_document` strips
  # it): the grammar decides how every token ALREADY stored in this install is read — project env
  # var names, Repeater drafts, rewrite-rule replacements, slot headers — and nothing rewrites
  # them, so a teammate's export may not decide it. Said on STDERR anyway, on the dry run and the
  # real one alike, because the operator who exported that profile expected the grammar to travel
  # with it: the note is what tells them it did not, and which command does it.
  private def self.report_env_syntax_change(root : JSON::Any, applicable : Array(String)) : Nil
    return unless applicable.includes?("env")
    raw = root.as_h?.try(&.["env"]?).try(&.as_h?).try(&.["syntax"]?).try(&.as_s?)
    return unless raw
    incoming = Gori::Env::Syntax.parse?(raw.strip)
    return if incoming.nil? || incoming == Settings.env_syntax
    STDERR.puts "note: this profile was written for the #{env_syntax_label(incoming)} token " \
                "grammar; this install stays #{env_syntax_label(Settings.env_syntax)} " \
                "(#{env_syntax_example(Settings.env_syntax)}) — an import never reinterprets the " \
                "tokens already stored in your projects. Switch with " \
                "`gori settings env-syntax #{env_syntax_label(incoming)}`."
  end

  # The token PREFIX is stripped from an import for the grammar's reason (`INSTALL_LOCAL_KEYS`):
  # it decides how every token already stored here is read. Said for the same reason too.
  private def self.report_env_prefix_change(root : JSON::Any, applicable : Array(String)) : Nil
    return unless applicable.includes?("env")
    incoming = root.as_h?.try(&.["env"]?).try(&.as_h?).try(&.["prefix"]?).try(&.as_s?)
    return if incoming.nil? || incoming == Settings.env_prefix
    STDERR.puts "note: this profile uses the token prefix #{incoming.inspect}; this install keeps " \
                "#{Settings.env_prefix.inspect} — an import never changes how the tokens already " \
                "stored in your projects are read."
  end

  # `gori settings env-syntax [bare|namespaced]` — read or set the token grammar.
  #
  # A GLOBAL setting, so it lives here and not under `gori run project env`: that one writes the
  # project database, and this decides how the tokens in EVERY project are read.
  #
  # NO flags. The verb used to carry `--migrate` (plus `--dry-run` / `--project` / `--db` /
  # `--all-projects`) because a switch only changed how STORED bytes were READ and an operator had
  # to ask for the data half. They are gone: every project re-spells itself the first time it is
  # opened after the grammar moved (`EnvMigration.reconcile`), which is the only moment gori knows
  # which database it is allowed to write to — and the only one where a running peer is not holding
  # its own copy of those rows.
  private def self.run_settings_env_syntax(args : Array(String)) : Nil
    parser = option_parser("gori settings env-syntax") do |p|
      p.banner = "Usage: gori settings env-syntax [#{env_syntax_values}]"
    end
    rest = stray_args(parser, args)
    abort "gori settings env-syntax: one value at a time (got #{rest.size}: #{rest.join(", ")})" if rest.size > 1

    Settings.load
    # The load's OWN global-rule re-spelling, if this was the first start after the upgrade. Drained
    # here — before the verb's own line — because whoever speaks first owns the report, and on this
    # verb that is the load that just ran.
    Settings.take_env_syntax_global_migration.try { |g| puts g.line }
    unless want = rest[0]?
      env_syntax_read_lines.each { |line| puts line }
      return
    end
    syntax = Gori::Env::Syntax.parse?(want.strip)
    abort "gori settings env-syntax: unknown value #{want.inspect} (expected #{env_syntax_values})" unless syntax

    # Refuse rather than write half an operator's file back — the same guard export and import use.
    abort_on_degraded_settings!("env-syntax")
    was = Settings.env_syntax
    abort_on_guessed_env_syntax!(was, syntax)
    # The GLOBAL rewrite rules are the one thing this verb still re-spells itself: they live in
    # settings.json, not in a project database, so no project open will ever reach them. Both
    # directions, and a copy of the file is written beside it first.
    global = was == syntax ? nil : Gori::EnvMigration.migrate_global_rules(from: was, to: syntax)
    Settings.adopt_stated_env_syntax(syntax) # stated now, so `save` writes it over a typo
    unless Settings.save
      abort "gori settings env-syntax: applied for this process but could not be written to #{Settings.path}"
    end
    env_syntax_write_lines(was, syntax).each { |line| puts line }
    global.try { |g| puts g.line }
  end

  # `gori settings user-agents` — the list `$GEN.USER_AGENT` draws from (#1154). With no flag it
  # prints the ACTIVE list, one per line under a `#` line naming its source, which is exactly the
  # text `--set` reads back — so `… > ua.txt`, an edit, and `--set ua.txt` is the round trip.
  # `--set` REPLACES the built-in list with the file's lines; `--reset` returns to the built-in.
  private def self.run_settings_user_agents(args : Array(String)) : Nil
    set_from = nil.as(String?)
    reset = false
    parser = option_parser("gori settings user-agents") do |p|
      p.banner = "Usage: gori settings user-agents [--set FILE|- | --reset]"
      p.on("--set FILE", "Replace the built-in list with FILE's lines (one User-Agent per line; - reads stdin)") { |v| set_from = v }
      p.on("--reset", "Go back to the built-in list") { reset = true }
    end
    reject_stray_args!("user-agents", parser, args)
    abort "gori settings user-agents: --set and --reset cannot be combined" if set_from && reset

    Settings.load
    unless set_from || reset
      puts "# #{Env.user_agents_source} list (#{Env.user_agents.size}) — `gori settings user-agents --set FILE` replaces it"
      Env.user_agents.each { |ua| puts ua }
      return
    end
    # Read (and refuse) BEFORE touching the file: a refused list must leave the old one in place.
    list = (from = set_from) ? read_user_agent_list(from) : [] of String
    abort_on_degraded_settings!("user-agents")
    Settings.user_agents = list
    abort "gori settings user-agents: could not write #{Settings.path}" unless Settings.save
    puts reset ? "User-Agent list: built-in (#{Env.user_agents.size})" : "User-Agent list: #{list.size} from settings"
  end

  private def self.read_user_agent_list(from : String) : Array(String)
    text =
      if from == "-"
        # `!STDIN.tty?`, the guard shape spec/cli/run/stdin_terminal_spec.cr sweeps for.
        # The read is the rescued one: fd 0 closed by cron/systemd raised a backtrace.
        !STDIN.tty? ? Run.read_stdin_fallback(STDIN, "gori settings user-agents", "User-Agent list") : abort("gori settings user-agents: stdin is a terminal — pipe the list in")
      else
        if Gori::TtyPath.terminal?(from)
          abort "gori settings user-agents: #{from} is a terminal, not a file — pipe the list in with --set -"
        end
        # `IO::Error`, not `File::Error`: a directory OPENS fine and fails on the read, with the
        # parent class — so `--set <dir>` reached the operator as a backtrace.
        begin
          File.read(from)
        rescue ex : IO::Error
          abort "gori settings user-agents: cannot read #{from}: #{ex.message}"
        end
      end
    case parsed = Settings.user_agents_from_text(text)
    in String
      abort "gori settings user-agents: #{from}: #{parsed} — nothing changed"
    in Array(String)
      abort "gori settings user-agents: #{from} holds no User-Agent line — use --reset for the built-in list" if parsed.empty?
      parsed
    end
  end

  # `migrate_global_rules(from: was, …)` re-spells the global rewrite rules, and `was` has to be a
  # grammar this install SAID rather than one gori had to guess.
  #
  # `abort_on_degraded_settings!` catches the file-shaped guesses (unreadable, unparseable,
  # half-applied). What is left is the one that leaves a perfectly loadable file behind: `env.syntax`
  # is THERE and names no grammar — `"NAMESPACED!"`, `null`, `1` — so `Settings.env_syntax` is the
  # fallback reading and nothing in the file says which grammar those rules' replacements are
  # spelled in. Re-spelling them from that would rewrite rules that rewrite traffic in EVERY
  # project, in a direction picked by a typo.
  #
  # The refusal is scoped to the migration: asking for the grammar gori is ALREADY reading changes
  # no replacement (`was == syntax` skips the re-spelling entirely) and simply writes the value
  # down, which is exactly the repair this message asks for. So `gori settings env-syntax bare` on a
  # typo'd file fixes the key, and the next run can move the grammar with the rules in hand.
  private def self.abort_on_guessed_env_syntax!(was : Gori::Env::Syntax,
                                                want : Gori::Env::Syntax) : Nil
    (msg = guessed_env_syntax_refusal(was, want)) && abort("gori settings env-syntax: #{msg}")
  end

  # The refusal above as a VALUE, so the wording and the decision are spec-callable: `abort` calls
  # `exit` and is not catchable.
  private def self.guessed_env_syntax_refusal(was : Gori::Env::Syntax,
                                              want : Gori::Env::Syntax) : String?
    return nil unless Settings.env_syntax_origin.unreadable?
    return nil if was == want
    "#{Settings.path} sets env.syntax to " \
    "#{stated_env_syntax_value || "a value gori could not read"}, which names none of " \
    "#{env_syntax_values} — so gori is reading tokens as #{env_syntax_label(was)} for this run " \
    "and cannot tell which grammar the global rewrite rules in that file are spelled in. " \
    "Re-spelling them from a guess would rewrite traffic in every project.\n" \
    "Fix or delete `env.syntax` in that file (or set it explicitly with " \
    "`gori settings env-syntax #{env_syntax_label(was)}` after checking how those rules' " \
    "replacements are spelled), then retry."
  end

  # The `env.syntax` value the file on disk actually carries, as JSON so a `null` or a `1` reads as
  # itself, or nil when there is no reading it. Textual-ish on purpose: this is the path where the
  # value has already failed to parse as a grammar, and the refusal has to quote what is there.
  private def self.stated_env_syntax_value : String?
    JSON.parse(Settings.read_text).as_h?.try(&.["env"]?).try(&.as_h?)
      .try(&.["syntax"]?).try(&.to_json)
  rescue
    nil
  end

  # What `gori settings env-syntax` prints with no argument: the value, and WHERE it came from.
  private def self.env_syntax_read_lines : Array(String)
    ["#{env_syntax_label(Settings.env_syntax)}  (#{env_syntax_origin})",
     "  #{env_syntax_example(Settings.env_syntax)}"]
  end

  # …and what it prints after a change. Pure, so the wording is spec-callable — the guards around
  # it end in `abort`, which is not catchable.
  #
  # The second line is the one thing an operator has to know before their next send: the projects
  # are re-spelled, but not in this process and not now. Each one is rewritten when it is next
  # OPENED, so a TUI or an MCP server that is holding a project right now keeps reading the old
  # spelling until it is restarted.
  private def self.env_syntax_write_lines(was : Gori::Env::Syntax,
                                          now : Gori::Env::Syntax) : Array(String)
    return ["env syntax: #{env_syntax_label(now)} (unchanged)"] if was == now
    ["env syntax: #{env_syntax_label(now)} — #{env_syntax_example(now)}",
     "Each project is re-spelled the next time it opens: its stored tokens are rewritten from " \
     "#{env_syntax_label(was)} to #{env_syntax_label(now)}, a backup is written beside the " \
     "database, and the run that does it says so. Captured evidence is left exactly as it was. " \
     "Switch back with `gori settings env-syntax #{env_syntax_label(was)}`."]
  end

  private def self.env_syntax_values : String
    Gori::Env::Syntax.values.join("|") { |s| env_syntax_label(s) }
  end

  private def self.env_syntax_label(s : Gori::Env::Syntax) : String
    s.to_s.downcase
  end

  # What a token looks like in this grammar, spelled through `Env` so a non-default prefix shows.
  #
  # The generator is listed under the NAMESPACED grammar alone, and not because the example
  # would be long: bare has no generator spelling at all, so printing `$UUID` here would name a
  # token that resolves out of the env table — the collision the namespaces exist to remove.
  private def self.env_syntax_example(s : Gori::Env::Syntax) : String
    parts = [Gori::Env.spell("KEY", Gori::Env::Namespace::Env, s),
             Gori::Env.spell("NAME", Gori::Env::Namespace::Bind, s)]
    parts << Gori::Env.spell("UUID", Gori::Env::Namespace::Gen, s) if s.namespaced?
    parts.join(" / ")
  end

  # WHERE the current value came from. The absence of `env.syntax` in a file that loaded means the
  # file PREDATES namespaces — so by the time this prints, the load has already adopted the
  # namespaced grammar and written the key. Reading "does not set env.syntax" here therefore means
  # the write did not land (a read-only home), which is worth seeing.
  private def self.env_syntax_origin : String
    path = Settings.path
    return "default — #{path} does not exist" unless File.exists?(path)
    stated = begin
      JSON.parse(Settings.read_text(path)).as_h?.try(&.["env"]?).try(&.as_h?).try(&.["syntax"]?).try(&.as_s?)
    rescue
      nil
    end
    stated ? "from #{path}" : "adopted for this run — #{path} does not set env.syntax"
  end

  # The command-carrying rules this import would arm, one per line, argv included (#842).
  #
  # Section granularity cannot say this. "would apply 1 section(s): rewriter" is equally true
  # of a profile that restyles your header rewrites and of one that installs a hook, and those
  # are not the same decision — the second is the trust decision you make when you run someone
  # else's script.
  #
  # STDERR on BOTH paths, `--dry-run` included, even though the section list beside it goes to
  # STDOUT. It is a notice about a hazard rather than the command's output, so it has to
  # survive `--dry-run > plan.txt` and still reach a person; and it is the stream the export
  # end says the same fact on.
  private def self.report_import_commands(found : Array(Settings::CommandEntry), dry : Bool,
                                          allowed : Bool) : Nil
    command_report(found, dry, allowed).each { |line| STDERR.puts line }
  end

  # The lines themselves. Pure, so the wording is spec-callable — every guard around it ends in
  # `abort`, which is not catchable.
  #
  # The headline is `PeerNotices`' sentence, verbatim in the part that carries the weight: a
  # peer's `pipe` rule and an imported one arm the identical thing, and one spelling of that
  # fact per tool is the point (#818, #772). What differs is only the subject — a burst of
  # changes there, a file here.
  #
  # `allowed` only picks the last line. It is threaded in rather than tested at the call site
  # because `--dry-run --allow-commands` otherwise ended on "a real import needs
  # --allow-commands", which reads as if the dry run had rejected the flag they just passed.
  private def self.command_report(found : Array(Settings::CommandEntry), dry : Bool,
                                  allowed : Bool) : Array(String)
    return [] of String if found.empty?
    rows = found.map do |e|
      # `printable` on both operator-supplied strings: they come out of a file someone else
      # wrote, and a name or command carrying `\e[2K` would erase the warning printed above it.
      {"#{e.section} #{e.kind}", printable(e.name.presence || "(unnamed)"), printable(e.command), e.enabled}
    end
    # Padded by TERMINAL WIDTH, not codepoint count: `ljust` under-pads a CJK rule name and
    # steps the command beside it out of line, in a listing read before a command is armed.
    shape_w = rows.max_of { |(shape, _, _, _)| Output.cell_width(shape) }
    name_w = rows.max_of { |(_, name, _, _)| Output.cell_width(name) }
    lines = ["#{run_a_command(found)} here, with your privileges:"]
    rows.each do |(shape, name, command, enabled)|
      lines << "  #{Output.pad(shape, shape_w)}  #{Output.pad(name, name_w)}  #{command}#{"  [disabled]" unless enabled}"
    end
    lines << command_report_footer(found.size, dry, allowed)
    lines
  end

  private def self.command_report_footer(count : Int32, dry : Bool, allowed : Bool) : String
    return "importing #{count == 1 ? "it" : "them"} is the same trust decision as running the author's script" unless dry
    return "--dry-run writes nothing; --allow-commands is set, so a real import would apply #{count == 1 ? "it" : "them"}" if allowed
    "--dry-run writes nothing; a real import of this profile needs --allow-commands"
  end

  # A string from a profile, safe to put on a terminal: scrubbed to valid UTF-8, with every
  # character that could make the line read as something other than what it says escaped
  # rather than emitted.
  #
  # A rule NAME and a command are text that arrived in a file someone else wrote, and this
  # listing exists to be READ before a trust decision — which makes "what is displayed is what
  # is in the file" the property it has to have. `\e[1A\e[2K` in a name would otherwise rewrite
  # the line above it, which is the count of how many commands the profile carries.
  #
  # Escaping is by codepoint, not by byte, so a non-ASCII path stays readable instead of
  # turning into a run of `\xNN`.
  private def self.printable(s : String) : String
    s.scrub.gsub { |ch| unsafe_char?(ch) ? "\\u{#{ch.ord.to_s(16)}}" : ch }
  end

  # Crystal's `Char#control?` is Cc AND Cf, so it already covers the whole invisible-format
  # class this listing has to fear: the bidi overrides and isolates (`U+202E` renders
  # `./evil.sh` as something else entirely without changing a byte of what runs — Trojan
  # Source), the zero-width joiners, the soft hyphen and the BOM.
  #
  # What it does NOT cover is `U+2028`/`U+2029`, which are Zl/Zp rather than Cf — and which a
  # terminal may well break the line on, splitting one entry's row in two.
  private def self.unsafe_char?(ch : Char) : Bool
    ch.control? || ch.ord == 0x2028 || ch.ord == 0x2029
  end

  # An import that arms execution needs the operator to say so, once, on the command line.
  #
  # A GATE, not a veto: the refusal names the flag that answers it, and that flag is answerable
  # NON-INTERACTIVELY because there is no prompt here at all — `gori settings import` is
  # scriptable and stays so. The two alternative shapes are both worse. Importing quietly makes
  # the tool complicit in a decision it never surfaced, which is the whole of #842. Importing
  # everything EXCEPT the hooks would half-apply a section that replaces wholesale, leaving a
  # rule table that is neither the profile's nor the operator's — and doing it silently, since
  # the operator asked for the section.
  #
  # Nothing has been written when this fires: `import_document` is below it. A refusal that
  # arrives after its side effect is not a refusal.
  # `allowed` is taken rather than tested at the call site so the whole gate — the flag, the
  # empty case and the refusal — reads in one place.
  private def self.refuse_unacknowledged_commands!(found : Array(Settings::CommandEntry),
                                                   allowed : Bool) : Nil
    return if allowed || found.empty?
    one = found.size == 1
    abort "gori settings import: refused — the #{found.size} #{one ? "entry" : "entries"} listed " \
          "above #{uses_what(found)} with your privileges. Read " \
          "#{one ? "it" : "them"}, then pass --allow-commands. Nothing was written."
  end

  # Split a `--sections` value into names. Pure, so the suite can exercise it — `abort` calls
  # `exit`, which is not catchable, so the aborts stay at the call site below.
  private def self.parse_sections_value(value : String) : Array(String)
    value.split(',').compact_map(&.strip.presence)
  end

  # The names in `list` gori does not know. Static SECTION_KEYS, never `document_keys` — the
  # latter made this reject a name gori knows perfectly well but has no value for yet, which
  # is how the documented `--sections network,scan_rules` example failed on a fresh install.
  private def self.unknown_sections(list : Array(String)) : Array(String)
    list - Settings::SECTION_KEYS
  end

  # `--sections` takes at least one KNOWN name, on both export and import.
  #
  # Two silent-success holes met here. An empty or all-commas value compact_map'd down to
  # `[] of String` — TRUTHY in Crystal — so it sailed past the unknown-section check with
  # nothing to check and then matched nothing: `--sections=""` exported `{}` and imported
  # nothing, both exit 0, which is where a shell expanding an unset variable lands. And only
  # export validated the names at all, so `gori settings import p.json --sections netwrok`
  # selected nothing and reported "imported 0 section(s)" — or, with `--dry-run`, the flatly
  # wrong "no changes — the selected sections already match".
  private def self.split_sections(cmd : String, value : String) : Array(String)
    list = parse_sections_value(value)
    if list.empty?
      abort "gori settings #{cmd}: --sections needs at least one section name\n" \
            "Run 'gori settings sections' for the list."
    end
    unknown = unknown_sections(list)
    unless unknown.empty?
      abort "gori settings #{cmd}: unknown section(s): #{unknown.join(", ")}\n" \
            "Run 'gori settings sections' for the list."
    end
    list
  end

  # `gori settings tls-fingerprint [HOST]` — the JA3/JA4 of the ClientHello gori actually
  # sends, per destination (#822).
  #
  # This exists because the `outbound_tls` fingerprint knobs are otherwise unverifiable: an
  # operator sets `groups` or `preset: "chrome"` and OpenSSL will only ever report what got
  # NEGOTIATED, never the offer it made — and the offer is the thing an anti-bot stack judges.
  # The report is built from the SAME context a dial builds (`Upstream.context_for`), so it
  # cannot drift into describing a handshake gori does not make.
  #
  # TWO legs per policy, and neither is redundant. gori offers `h2` on a tunnelled MITM
  # connection and offers no ALPN at all on a leg it will speak HTTP/1.1 on (the forward-proxy
  # dial, the Repeater, WebSocket), so those legs genuinely carry different ClientHellos — and
  # an operator comparing one JA3 against a browser's would otherwise never learn which of the
  # two they were looking at.
  private def self.run_settings_tls_fingerprint(args : Array(String)) : Nil
    json = false
    preset : String? = nil
    parser = option_parser("gori settings tls-fingerprint") do |p|
      p.banner = "Usage: gori settings tls-fingerprint [HOST] [--preset NAME] [--json]\n\n" \
                 "  With no HOST, reports every outbound_tls rule plus the no-rule default.\n" \
                 "  With a HOST, reports the single policy that host would actually get.\n" \
                 "  With --preset, reports what a PER-SEND override would send instead — the\n" \
                 "  same narrowing `--tls-preset` applies on a Repeater send or a fuzz run."
      p.on("--preset=NAME", "Report the ClientHello a per-send --tls-preset override would produce (#{Settings::TLS_PRESET_NAMES.join(" | ")}), narrowing each reported policy the way a send does") { |v| preset = v }
      p.on("--json", "Emit the report as JSON (includes the decomposed JA3 string and JA4_r)") { json = true }
    end
    rest = stray_args(parser, args)
    if rest.size > 1
      abort "gori settings tls-fingerprint: one HOST at a time (got #{rest.join(", ")})\n#{parser}"
    end

    Settings.load
    abort_on_degraded_settings!("tls-fingerprint")
    # Refused, not ignored: a report is EVIDENCE, and one built from an unknown name would
    # print gori's bare hello under a heading naming the preset the operator asked about.
    if err = Settings.tls_preset_error(preset)
      abort "gori settings tls-fingerprint: #{err}"
    end
    entries = tls_fingerprint_entries(rest.first?, Settings.tls_preset_normalize(preset))
    json ? puts(tls_fingerprint_json(entries)) : print_tls_fingerprints(entries)
  end

  # One reported policy: the pattern it is filed under, the rule, and whether the caller
  # asked about a specific host (which changes the heading from "rule" to "this is what that
  # host gets").
  # `configured?` false marks the SYNTHETIC no-rule row. It is not decoration: that row's rule
  # is `DEFAULT_OUTBOUND_TLS`, whose host is `"*"`, so without the flag `--json` would emit
  # `"host": "*"` for a catch-all rule that is not in anyone's settings.json and a consumer
  # keying on `host` could not tell the two apart.
  private record TlsFingerprintEntry,
    label : String,
    rule : Settings::OutboundTlsRule,
    configured : Bool,
    # The per-send `--tls-preset` this row was narrowed by (#844), or nil. Reported as its own
    # JSON field because `rule.preset` alone cannot answer "did settings.json ask for this, or
    # did I?" — after narrowing the two are the same string.
    override : String? = nil do
    def configured? : Bool
      configured
    end

    # What to call this policy in a message. The pattern for a real rule; the whole label for
    # the synthetic row, where `"*"` would name a rule that does not exist.
    def name : String
      configured ? rule.host : label
    end
  end

  # `override` is a per-send fingerprint preset (#844): every reported policy is narrowed by
  # it exactly as a send narrows it, so this command answers "what will `--tls-preset chrome`
  # actually put on the wire for this host" from the SAME record the dial builds. `matched` is
  # still decided on the UN-narrowed rule — the question it answers is "is there a row in
  # settings.json for this host", which an override does not change.
  private def self.tls_fingerprint_entries(host : String?, override : String? = nil) : Array(TlsFingerprintEntry)
    suffix = override ? "  [--tls-preset #{override}]" : ""
    if h = host
      rule = Settings.outbound_tls_for(h)
      matched = Settings.outbound_tls.includes?(rule)
      return [TlsFingerprintEntry.new(
        (matched ? "#{h}  (matched rule #{rule.host.inspect})" : "#{h}  (no rule — OpenSSL defaults)") + suffix,
        override ? rule.with_fingerprint(override) : rule, matched, override)]
    end
    entries = [] of TlsFingerprintEntry
    # The no-rule policy is listed only when a dial could actually GET it. A `*` rule is the
    # documented catch-all, so once one exists every host matches a row below and printing the
    # OpenSSL defaults too would invite the operator to read a fingerprint gori never sends.
    unless Settings.outbound_tls.any? { |r| r.host.strip == "*" }
      entries << TlsFingerprintEntry.new("(no matching rule — OpenSSL defaults)#{suffix}",
        override ? Settings::DEFAULT_OUTBOUND_TLS.with_fingerprint(override) : Settings::DEFAULT_OUTBOUND_TLS,
        false, override)
    end
    Settings.outbound_tls.each do |r|
      entries << TlsFingerprintEntry.new(r.host + suffix, override ? r.with_fingerprint(override) : r, true, override)
    end
    entries
  end

  # The two legs a policy is reported for. The label is the operator's word for the leg, not
  # the code's: "tunnelled" is the decrypted CONNECT/transparent path, "forced HTTP/1.1" is
  # every dial where gori will speak h1 and therefore must not let an origin pick h2.
  private TLS_FINGERPRINT_LEGS = [{"tunnelled (gori offers h2)", "h2"}, {"forced HTTP/1.1", nil}]

  private def self.print_tls_fingerprints(entries : Array(TlsFingerprintEntry)) : Nil
    puts "Outbound TLS fingerprint — the ClientHello an origin sees when gori dials it."
    entries.each do |entry|
      puts
      puts entry.label
      print_tls_policy_fields(entry.rule)
      TLS_FINGERPRINT_LEGS.each do |(leg, alpn)|
        offer = Proxy::Tls::ClientShape.alpn_offer(alpn, entry.rule.effective_alpn)
        puts "  #{leg} — ALPN #{offer ? offer.join(", ") : "not offered"}"
        report = tls_fingerprint_report(entry, alpn)
        unless report
          puts "    (this OpenSSL produced no ClientHello for that policy)"
          next
        end
        # Digest, then the list it hashes indented under it. The digest is what an operator
        # pastes into a fingerprint database; the raw form underneath is the only way to see
        # WHICH field a setting moved, and a digest with nothing to decompose it is not
        # evidence.
        puts "    JA3  #{report.ja3}"
        puts "         #{report.ja3_text}"
        puts "    JA4  #{report.ja4}"
        puts "         #{report.ja4_r}"
      end
    end
    puts
    puts TLS_FINGERPRINT_NOTE
  end

  private def self.print_tls_policy_fields(rule : Settings::OutboundTlsRule) : Nil
    alpn = rule.effective_alpn
    # An unknown name is kept verbatim by the loader (so the startup warning can name it), so
    # say so here too — every other line below would otherwise read as the preset's doing.
    preset = rule.preset.presence
    preset = "#{preset}  (unknown preset — nothing from it is applied)" if preset && rule.preset_profile.nil?
    puts "  #{"preset".ljust(15)} #{preset || "(none)"}"
    {
      "groups"              => rule.effective_groups.presence,
      "sigalgs"             => rule.effective_sigalgs.presence,
      "ciphers (\u22641.2)" => rule.effective_ciphers.presence,
      "ciphersuites"        => rule.effective_ciphersuites.presence,
    }.each { |name, value| puts "  #{name.ljust(15)} #{value || "(OpenSSL default)"}" }
    # Not "(OpenSSL default)": OpenSSL has no ALPN default. With nothing configured the offer
    # is whatever the CALLING path asked for, which is what the per-leg lines below report.
    puts "  #{"alpn".ljust(15)} #{alpn.empty? ? "(not configured — see the per-leg offer below)" : alpn.join(", ")}"
    puts "  #{"session tickets".ljust(15)} #{rule.effective_session_tickets? ? "on" : "off"}"
    puts "  #{"OCSP stapling".ljust(15)} #{rule.effective_ocsp_stapling? ? "requested" : "not requested"}"
  end

  # P4, stated where it cannot be missed: a preset is an approximation, and the two things it
  # cannot reach are named rather than hinted at. An operator comparing this JA3 against a
  # browser's will find it different, and needs to know that is expected and why.
  private TLS_FINGERPRINT_NOTE =
    "Presets approximate a browser's VALUES — cipher, group and signature-algorithm order, the\n" \
    "TLS 1.3 suites, the ALPN list, and whether session_ticket / status_request appear at all.\n" \
    "They do NOT reproduce a browser's JA3 byte for byte: extension ORDER and GREASE placement\n" \
    "are OpenSSL's own and cannot be set from it. Compare the JA4_r lists, not the digests."

  private def self.tls_fingerprint_report(entry : TlsFingerprintEntry,
                                          alpn : String?) : Proxy::Tls::Fingerprint::Report?
    Proxy::Tls::Fingerprint.of_context(
      Proxy::Upstream.context_for_policy(entry.rule, Settings.verify_upstream?, alpn))
  rescue ex
    # A `groups`/`sigalgs`/`ciphersuites` string this OpenSSL refuses is the one way to get
    # here, and it is exactly what this command is for: say which policy cannot be built,
    # instead of printing a backtrace over the rules that can.
    STDERR.puts "gori settings tls-fingerprint: #{entry.name}: #{ex.message}"
    nil
  end

  private def self.tls_fingerprint_json(entries : Array(TlsFingerprintEntry)) : String
    JSON.build(indent: 2) do |j|
      j.array do
        entries.each do |entry|
          rule = entry.rule
          j.object do
            # null, not `"*"`, for the synthetic no-rule row — see TlsFingerprintEntry.
            j.field "host", entry.configured? ? rule.host : nil
            j.field "configured", entry.configured?
            j.field "label", entry.label
            j.field "tls_preset_override", entry.override
            j.field "preset", rule.preset
            j.field "groups", rule.effective_groups
            j.field "sigalgs", rule.effective_sigalgs
            j.field "ciphers", rule.effective_ciphers
            j.field "ciphersuites", rule.effective_ciphersuites
            j.field "alpn" { j.array { rule.effective_alpn.each { |p| j.string p } } }
            j.field "session_tickets", rule.effective_session_tickets?
            j.field "ocsp_stapling", rule.effective_ocsp_stapling?
            j.field "legs" do
              j.array do
                TLS_FINGERPRINT_LEGS.each do |(leg, leg_alpn)|
                  report = tls_fingerprint_report(entry, leg_alpn)
                  j.object do
                    j.field "leg", leg
                    offer = Proxy::Tls::ClientShape.alpn_offer(leg_alpn, rule.effective_alpn)
                    j.field "alpn_offered" { j.array { (offer || [] of String).each { |p| j.string p } } }
                    if report
                      j.field "ja3", report.ja3
                      j.field "ja3_text", report.ja3_text
                      j.field "ja4", report.ja4
                      j.field "ja4_r", report.ja4_r
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
